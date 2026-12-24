import Foundation
import SlashVibeDomain

/// One provider, one external read at a time. The worker owns the slot through every suspension,
/// including cancellation, until the underlying read returns. App activation and timeout share one pending refresh.
public actor MergingEvidenceSource: SessionLivenessEvidenceSource, LivenessEvidenceOwner {
    public nonisolated let evidence: AsyncStream<SessionLivenessBatch>
    public nonisolated let logLabel: String
    private let continuation: AsyncStream<SessionLivenessBatch>.Continuation

    private let targets: @Sendable () async -> [LivenessProbeTarget]
    private let probe: any ChannelProbe
    private let clock: @Sendable () -> Date
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (ContinuousClock.Instant) async throws -> Void
    private var activation: AgentMonitoringActivation?
    private var isStopped = false
    private var worker: Task<Void, Never>?
    private var refreshPending = false
    private var needsFreshSample = false
    private var round: UInt64 = 0
    private var lastStart: ContinuousClock.Instant?

    public init(
        targets: @escaping @Sendable () async -> [LivenessProbeTarget],
        probe: any ChannelProbe,
        logLabel: String,
        clock: @escaping @Sendable () -> Date = { Date() },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await ContinuousClock().sleep(until: $0)
        }
    ) {
        self.targets = targets
        self.probe = probe
        self.logLabel = logLabel
        self.clock = clock
        self.now = now
        self.sleep = sleep
        (evidence, continuation) = AsyncStream.makeStream(
            of: SessionLivenessBatch.self, bufferingPolicy: .bufferingNewest(4))
    }

    public func activate(_ activation: AgentMonitoringActivation) {
        precondition(!isStopped, "Cannot reactivate a terminated evidence source")
        guard self.activation?.isValid != true, activation.isValid else { return }
        self.activation = activation
    }

    public func deactivate() {
        activation?.invalidate()
        activation = nil
        needsFreshSample = true
        refreshPending = false
        worker?.cancel()
    }

    public func shutdown() {
        guard !isStopped else { return }
        deactivate()
        isStopped = true
        continuation.finish()
    }

    public func probeOnTick(deadline: ContinuousClock.Instant = .now) {
        request(deadline: deadline)
    }

    public func probeOnce() {
        request(deadline: nil)
    }

    private func request(deadline: ContinuousClock.Instant?) {
        guard let activation, activation.isValid else { return }
        if worker != nil {
            if deadline == nil { refreshPending = true }
            let outcome = deadline == nil ? "coalesced" : "skipped"
            SlashVibeLog.log("\(logLabel).probe round=\(round) \(outcome)=1", category: .agent, level: .debug)
            return
        }
        round &+= 1
        let id = "\(logLabel)#\(round)"
        let started = now()
        let gap = lastStart.map { String($0.duration(to: started) / .milliseconds(1)) } ?? "initial"
        lastStart = started
        let trigger = deadline.map { "lateMS=\($0.duration(to: started) / .milliseconds(1))" } ?? "immediate"
        SlashVibeLog.log("liveness.start probe=\(id) \(trigger) gapMS=\(gap)", category: .agent, level: .debug)
        // This task is owned by the source, so an uncooperative probe cannot stall tick shutdown or a different agent.
        let checkedAt = clock()
        worker = Task(priority: .utility) {
            let expires = started + Self.readBudget
            let timer = Task {
                do {
                    try await sleep(expires)
                } catch is CancellationError {
                    return
                } catch {
                    SlashVibeLog.log("liveness.timerFailed probe=\(id)", category: .agent, level: .error)
                }
                guard !Task.isCancelled else { return }
                expire(id)
            }
            defer {
                timer.cancel()
                worker = nil
                if refreshPending {
                    refreshPending = false
                    request(deadline: nil)
                }
            }
            if now() >= expires { expire(id) }
            guard activation.isValid, !Task.isCancelled else { return }
            let sessions = await targets()
            if now() >= expires { expire(id) }
            guard activation.isValid, !Task.isCancelled else {
                logDiscard(id)
                return
            }
            let results = sessions.isEmpty ? [] : await probe.probe(
                sessions, forceRefresh: deadline == nil || needsFreshSample)
            let collected = now()
            let elapsed = started.duration(to: collected)
            // If the scheduler is late, the read itself can resume before its deadline task.
            if collected >= expires { expire(id) }
            guard activation.isValid, !Task.isCancelled else {
                logDiscard(id)
                return
            }
            if !sessions.isEmpty { needsFreshSample = false }
            let facts = results.map { SessionLivenessEvidence(sessionID: $0.sessionID, liveness: $0.liveness) }
            SlashVibeLog.log(
                "liveness.collected probe=\(id) count=\(facts.count) durationMS=\(elapsed / .milliseconds(1))",
                category: .agent, level: .debug)
            let batch = SessionLivenessBatch(
                facts: facts, checkedAt: checkedAt, activation: activation, probeID: id, collectedAt: collected)
            switch continuation.yield(batch) {
            case .enqueued: break
            case .dropped(let dropped):
                SlashVibeLog.log("liveness.overflow probe=\(dropped.probeID)", category: .agent, level: .warning)
            case .terminated:
                SlashVibeLog.log("liveness.consumerStopped probe=\(id)", category: .agent, level: .warning)
            @unknown default:
                SlashVibeLog.log("liveness.deliveryFailed probe=\(id)", category: .agent, level: .error)
            }
        }
    }

    /// An old check cannot stand in for a new sample once the shortest hold has already elapsed.
    private static let readBudget = Duration.seconds(PresenceWindowPolicy().holdWindow(for: .authoritative))

    private func expire(_ id: String) {
        guard let worker, !worker.isCancelled else { return }
        SlashVibeLog.log("liveness.timeout probe=\(id)", category: .agent, level: .warning)
        refreshPending = true
        worker.cancel()
    }

    private func logDiscard(_ id: String) {
        SlashVibeLog.log("liveness.discard probe=\(id) stage=collection", category: .agent, level: .debug)
    }
}
