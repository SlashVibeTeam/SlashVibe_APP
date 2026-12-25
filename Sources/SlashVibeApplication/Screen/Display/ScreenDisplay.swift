import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// One owner renders the device board, coalesces updates and serializes sends.
/// A submitted frame becomes the comparison baseline only when the device applies it.
actor ScreenDisplay {
    struct Request: Sendable {
        let sequence: UInt64
        let forceRevision: UInt64
        let reason: String
        let content: Content
    }

    struct Content: Sendable {
        let policy: DeviceEndpointPolicy
        let projection: AgentTaskBoardProjection
        let snapshot: AgentMonitorSnapshot
        let questions: [String: ScreenQuestionProgress]
        let tutorial: TaskBoardSnapshot?
        let metrics: TokenMetricsSnapshot
    }

    struct Output: Sendable {
        let binding: ScreenInputBinding
        let publisher: any DisplayProjectionPort
        let projector: any DisplayProjector
        let voice: any DisplayVoiceStateSource
        let diagnostic: @Sendable (String, [String: String]) -> Void
        let presentation: AsyncStream<DisplayState>.Continuation
    }

    typealias Send = @Sendable (_ force: Bool, _ reason: String) async -> Bool

    private var latest: Request?
    private var rendered: DisplaySnapshot?
    private var renderedPolicy: DeviceEndpointPolicy?
    private var applied: (EndpointBindingGeneration, DisplaySnapshot)?
    private var consecutiveTransportFailures = 0
    private let sleepClock: any SleepClock
    private let logHandler: (@Sendable (String, LogLevel) -> Void)?
    private let rebuildDebounceDuration: Duration
    private let rebuildMinimumInterval: TimeInterval
    private var pendingRebuildTask: Task<Void, Never>?
    private var pendingRebuildGeneration: UInt64 = 0
    private var pendingSendTask: Task<Void, Never>?
    private var pendingSendGeneration: UInt64 = 0
    private var pendingSendRequested = false
    private var pendingSendForce = false
    private var pendingSendReason = "update"
    private var pendingSendRequestedAt: UInt64?
    private var pendingSendCoalescedRequestCount = 0
    private var sendMetrics = DisplaySnapshotSchedulerMetrics()
    private var lastRebuiltUptime: TimeInterval = 0

    init(
        sleepClock: any SleepClock,
        rebuildDebounceDuration: Duration,
        rebuildMinimumInterval: TimeInterval,
        logHandler: (@Sendable (String, LogLevel) -> Void)? = nil
    ) {
        self.sleepClock = sleepClock
        self.logHandler = logHandler
        self.rebuildDebounceDuration = rebuildDebounceDuration
        self.rebuildMinimumInterval = max(0, rebuildMinimumInterval)
    }

    deinit {
        pendingRebuildTask?.cancel()
        pendingSendTask?.cancel()
    }

    func run(_ requests: AsyncStream<Request>, output: Output) async {
        defer { output.presentation.finish() }
        for await request in requests {
            guard !Task.isCancelled else { return }
            // A skipped request can carry a reconnect, a voice transition or a
            // question. The newest request inherits every unconsumed force.
            let forced = request.forceRevision != latest?.forceRevision
            latest = request
            if forced {
                pendingRebuildGeneration &+= 1
                pendingRebuildTask?.cancel()
                pendingRebuildTask = nil
                rebuild(output, force: true)
            } else {
                scheduleRebuild(output)
            }
        }
    }

    private func scheduleRebuild(_ output: Output) {
        guard pendingRebuildTask == nil else { return }
        pendingRebuildGeneration &+= 1
        let generation = pendingRebuildGeneration
        pendingRebuildTask = Task { [weak self] in
            await self?.waitToRebuild(output, generation: generation)
        }
    }

    private func waitToRebuild(_ output: Output, generation: UInt64) async {
        do {
            try await sleepClock.sleep(for: rebuildDebounceDuration)
            let remaining = rebuildMinimumInterval
                - (ProcessInfo.processInfo.systemUptime - lastRebuiltUptime)
            if remaining > 0 {
                try await sleepClock.sleep(
                    for: .milliseconds(Int64((remaining * 1_000).rounded(.up)))
                )
            }
        } catch {
            if pendingRebuildGeneration == generation {
                pendingRebuildTask = nil
            }
            return
        }
        guard pendingRebuildGeneration == generation else { return }
        pendingRebuildTask = nil
        rebuild(output, force: false)
    }

    private func rebuild(_ output: Output, force: Bool) {
        guard let request = latest else { return }
        let content = request.content
        let now = Date()
        var board = content.tutorial ?? content.projection.makeTaskBoard(
            from: content.snapshot,
            selectedCardID: rendered?.taskBoard?.selectedCardID,
            previousOrder: rendered?.taskBoard?.cards.map(\.id) ?? [],
            questionProgressByCardID: content.questions,
            generatedAt: now
        )
        if content.tutorial == nil { board.tokenMetrics = content.metrics }
        let state = output.projector.project(
            sequence: request.sequence,
            input: DisplayProjectionInput(
                endpointStatus: content.policy.status,
                taskBoard: board,
                voiceState: output.voice.voiceActivity,
                audioLevelWindow: output.voice.displayAudioLevels
            ),
            generatedAt: now
        )
        lastRebuiltUptime = ProcessInfo.processInfo.systemUptime
        rendered = state.snapshot
        renderedPolicy = content.policy
        output.presentation.yield(state)
        scheduleSend(force: force, reason: request.reason) { [weak self] force, reason in
            guard let self else { return false }
            return await self.sendCurrentSnapshot(output, force: force, reason: reason)
        }
    }

    func scheduleSend(force: Bool, reason: String, perform: @escaping Send) {
        let now = DispatchTime.now().uptimeNanoseconds
        if pendingSendRequested {
            pendingSendCoalescedRequestCount += 1
        } else {
            pendingSendRequestedAt = now
        }
        pendingSendRequested = true
        pendingSendForce = pendingSendForce || force
        pendingSendReason = reason
        guard pendingSendTask == nil else { return }
        pendingSendGeneration &+= 1
        let generation = pendingSendGeneration
        pendingSendTask = Task { [weak self] in
            await self?.drainSends(perform, generation: generation)
        }
    }

    private func drainSends(_ perform: Send, generation: UInt64) async {
        do {
            try await sleepClock.sleep(for: .milliseconds(80))
        } catch {
            if pendingSendGeneration == generation {
                pendingSendTask = nil
            }
            return
        }
        guard !Task.isCancelled, pendingSendGeneration == generation else { return }
        while !Task.isCancelled, pendingSendGeneration == generation {
            let force = pendingSendForce
            let reason = pendingSendReason
            let requestedAt = pendingSendRequestedAt
            let coalescedRequestCount = pendingSendCoalescedRequestCount
            let startedAt = DispatchTime.now().uptimeNanoseconds
            let pendingMilliseconds = requestedAt.map {
                (startedAt &- $0) / 1_000_000
            } ?? 0
            pendingSendRequested = false
            pendingSendForce = false
            pendingSendRequestedAt = nil
            pendingSendCoalescedRequestCount = 0
            if let summary = sendMetrics.record(
                pendingMilliseconds: pendingMilliseconds,
                coalescedRequestCount: coalescedRequestCount,
                nowUptimeNanoseconds: startedAt
            ) {
                logHandler?(
                    "Screen snapshot scheduler aggregate samples=\(summary.sampleCount) coalesced=\(summary.coalescedRequestCount) coalesced_max=\(summary.maximumCoalescedRequestCount) pending_ms_max=\(summary.maximumPendingMilliseconds)",
                    .info
                )
            }
            let contentChanged = await perform(force, reason)
            guard pendingSendGeneration == generation, !Task.isCancelled else { return }
            guard contentChanged || pendingSendRequested else { break }
            await Task.yield()
        }
        if pendingSendGeneration == generation {
            pendingSendTask = nil
        }
    }

    @discardableResult
    func cancel() -> [Task<Void, Never>] {
        latest = nil
        rendered = nil
        renderedPolicy = nil
        applied = nil
        let tasks = [pendingRebuildTask, pendingSendTask].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        pendingRebuildTask = nil
        pendingRebuildGeneration &+= 1
        pendingSendGeneration &+= 1
        pendingSendTask = nil
        pendingSendRequested = false
        pendingSendForce = false
        pendingSendRequestedAt = nil
        pendingSendCoalescedRequestCount = 0
        return tasks
    }

    private static func contentComparableSnapshot(_ snapshot: DisplaySnapshot) -> DisplaySnapshot {
        var comparable = snapshot
        comparable.sequence = 0
        comparable.generatedAt = .distantPast
        if var metrics = comparable.tokenMetrics {
            metrics.providers = metrics.providers.map { provider in
                var provider = provider
                provider.updatedAt = nil
                return provider
            }
            comparable.tokenMetrics = metrics
        }
        if var waveform = comparable.waveform {
            waveform.levelBars = []
            waveform.peak = 0
            waveform.capturedAt = .distantPast
            comparable.waveform = waveform
        }
        return comparable
    }

    private func sendCurrentSnapshot(_ output: Output, force: Bool, reason: String) async -> Bool {
        guard let snapshot = rendered, snapshot.taskBoard != nil else { return false }
        guard let policy = renderedPolicy, policy.isReady,
              let generation = policy.expectedBindingGeneration,
              output.binding.grant?.permitsDisplay(generation, sequence: snapshot.sequence) == true else {
            output.diagnostic("screen.gate", ["status": "blocked", "reason": "endpoint_not_ready"])
            return false
        }
        output.diagnostic("screen.gate", ["status": "ready", "sequence": String(snapshot.sequence)])
        if !force, applied?.0 == generation, applied?.1 == Self.contentComparableSnapshot(snapshot) { return false }
        await publishSnapshot(snapshot, reason: reason, generation: generation, output: output)
        return rendered?.sequence != snapshot.sequence
    }

    private func publishSnapshot(
        _ snapshot: DisplaySnapshot,
        reason: String,
        generation: EndpointBindingGeneration,
        output: Output
    ) async {
        var diagnosticFields = ["sequence": String(snapshot.sequence),
                                "generation": String(describing: generation)]
        for (index, metric) in ((snapshot.taskBoard?.tokenMetrics ?? snapshot.tokenMetrics)?.providers ?? []).prefix(2).enumerated() {
            diagnosticFields["slot_\(index)"] = "\(metric.provider.rawValue):\(metric.billingKind.rawValue)"
            diagnosticFields["primary_\(index)"] = String(metric.expandedPrimaryValue)
            diagnosticFields["secondary_\(index)"] = String(metric.expandedSecondaryValue)
        }
        output.diagnostic("screen.send", diagnosticFields)
        guard !Task.isCancelled, let grant = output.binding.grant,
              grant.permitsDisplay(generation, sequence: snapshot.sequence) else { return }
        let receipt = await output.publisher.publish(DisplayProjectionEnvelope(
            target: DeviceEndpointStore.primaryScreenEndpointID,
            bindingGeneration: generation,
            connectionID: grant.connectionID,
            snapshot: snapshot
        ))
        guard !Task.isCancelled, output.binding.grant?.permitsDisplay(generation, sequence: snapshot.sequence) == true else { return }
        diagnosticFields["receipt"] = String(describing: receipt)
        output.diagnostic("screen.receipt", diagnosticFields)
        switch receipt {
        case .submitted:
            logHandler?(
                "submitted display snapshot reason=\(reason) sequence=\(snapshot.sequence)",
                .debug
            )
        case .unchanged, .superseded:
            break
        // The endpoint has no screen to refresh (a simulated device whose build lacks the firmware rendering library): the link is fine and is not counted as a send failure.
        case .screenUnavailable:
            break
        case .rejected, .unavailable:
            consecutiveTransportFailures += 1
            logHandler?(
                "failed to send display snapshot reason=\(reason) receipt=\(String(describing: receipt)) failureCount=\(consecutiveTransportFailures)",
                .error
            )
        }
    }

    func record(_ commit: DisplayProjectionCommit, binding: ScreenInputBinding) {
        switch commit {
        case .applied(let generation, _, let snapshot):
            guard binding.grant?.permitsDisplay(generation, sequence: snapshot.sequence) == true, snapshot.taskBoard != nil else { return }
            applied = (generation, Self.contentComparableSnapshot(snapshot))
            consecutiveTransportFailures = 0
        case .rejected(let generation, let sequence, let reason):
            guard binding.grant?.permitsDisplay(generation, sequence: sequence) == true else { return }
            consecutiveTransportFailures += 1
            logHandler?(
                "device rejected display snapshot sequence=\(sequence) reason=\(reason) failureCount=\(consecutiveTransportFailures)",
                .error
            )
        }
    }
}
