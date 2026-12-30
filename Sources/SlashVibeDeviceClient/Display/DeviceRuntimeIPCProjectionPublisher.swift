import Foundation
import OSLog
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Consumes the device's snapshot results and hands them to the publisher; it cancels the consume task when released.
private final class SnapshotResultPump: @unchecked Sendable {
    private let task: Task<Void, Never>

    init(
        results: AsyncStream<DisplaySnapshotResult>,
        deliver: @escaping @Sendable (DisplaySnapshotResult) async -> Void
    ) {
        task = Task {
            for await delivery in results {
                await deliver(delivery)
            }
        }
    }

    deinit {
        task.cancel()
    }
}

struct DeviceRuntimeIPCProjectionMetricsSummary: Sendable, Equatable {
    var sampleCount: Int
    var fullCount: Int
    var deltaCount: Int
    var noChangeCount: Int
    var payloadBytesTotal: Int
    var payloadBytesMaximum: Int
    var frameCountTotal: Int
    var frameCountMaximum: Int
}

struct DeviceRuntimeIPCProjectionMetrics: Sendable {
    private static let sampleCapacity = 32
    private static let reportingIntervalNanoseconds: UInt64 = 60_000_000_000

    private var firstSampleUptimeNanoseconds: UInt64?
    private var summary = DeviceRuntimeIPCProjectionMetricsSummary(
        sampleCount: 0,
        fullCount: 0,
        deltaCount: 0,
        noChangeCount: 0,
        payloadBytesTotal: 0,
        payloadBytesMaximum: 0,
        frameCountTotal: 0,
        frameCountMaximum: 0
    )

    mutating func record(
        kind: USBSnapshotTransactionMode?,
        payloadByteCount: Int,
        frameCount: Int,
        nowUptimeNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> DeviceRuntimeIPCProjectionMetricsSummary? {
        if firstSampleUptimeNanoseconds == nil {
            firstSampleUptimeNanoseconds = nowUptimeNanoseconds
        }
        summary.sampleCount += 1
        switch kind {
        case .full: summary.fullCount += 1
        case .delta: summary.deltaCount += 1
        case nil: summary.noChangeCount += 1
        }
        summary.payloadBytesTotal += max(0, payloadByteCount)
        summary.payloadBytesMaximum = max(summary.payloadBytesMaximum, payloadByteCount)
        summary.frameCountTotal += max(0, frameCount)
        summary.frameCountMaximum = max(summary.frameCountMaximum, frameCount)

        let elapsed = nowUptimeNanoseconds &- (firstSampleUptimeNanoseconds ?? nowUptimeNanoseconds)
        guard summary.sampleCount >= Self.sampleCapacity
                || elapsed >= Self.reportingIntervalNanoseconds else {
            return nil
        }
        let completed = summary
        self = Self()
        return completed
    }
}

/// Publisher of dashboard snapshots: only one is in flight at a time, the latest pending content is saved, and the confirmed baseline advances by device result.
/// When new content is to be sent while the previous one is still unconfirmed, that one is resent once as is under the original snapshot number.
/// A snapshot with no result within `resultTimeout` is followed by a full snapshot of the latest content, and while results stay
/// missing the wait doubles up to `refusalRetryDelay`; a result, a new binding or connection, or changed content restores `resultTimeout`.
/// Refused content is sent again after `refusalRetryDelay`. Changed content does not sit that out: after the first refusal since
/// a commit, a new binding or a new connection it goes out at once, and after a later one it waits no longer than `resultTimeout`. For all of
/// these, running time alone is not a change. Recovery does not reconnect the link, and stops if its snapshot cannot be handed to it.
/// The Mac side of "Session state sync" in the firmware repo's USB communication refactoring doc (`docs/` folder of the firmware repo).
public actor DeviceRuntimeIPCProjectionPublisher: DisplayProjectionPort {
    private static let logger = Logger(
        subsystem: LogSubsystem.identifier,
        category: "screenProjection"
    )
    private static let primaryScreen = LogicalEndpointID(rawValue: "primary-screen")
    /// Far above a normal round trip, and short enough that a stale Screen recovers while the user is still looking at it.
    private static let resultTimeout: Duration = .seconds(5)
    /// Content the device can never accept is retried at this pace while it stays the same, so it has to cost little on the link
    /// and in the log. It is also the longest wait for a result from a device that has stopped answering.
    private static let refusalRetryDelay: Duration = .seconds(30)

    /// A snapshot handed to the link that has not yet received a device result.
    private struct InFlight {
        let generation: EndpointBindingGeneration
        let transaction: USBSnapshotTransaction
        let frames: [ScreenPacketFrame]
        let envelope: DisplayProjectionEnvelope
        let context: CDCProjectionContext
        var hasBeenResent = false
    }

    /// The registered outcome: either an in-flight snapshot waiting to be written out, or a receipt with nothing to write.
    private enum Registration {
        case flight(InFlight)
        case receipt(DisplayProjectionReceipt)
    }

    private let transport: any DisplayProjectionTransport
    private let sleepClock: any SleepClock
    private let diagnostic: @Sendable (String, [String: String]) -> Void
    /// Snapshot transaction chain: the baseline the device has confirmed, and the snapshot number incrementing from 1 within the current binding (resends reuse the original number).
    private var chain = USBSnapshotTransactionChain()
    /// Commit notification stream. It is read-only, and subscribing does not pass through the actor's isolation domain.
    public nonisolated let commits: AsyncStream<DisplayProjectionCommit>
    private let commitContinuation: AsyncStream<DisplayProjectionCommit>.Continuation
    private var resultPump: SnapshotResultPump?

    private var bindingGeneration: EndpointBindingGeneration?
    private var connectionID: UUID?
    private var inFlight: InFlight?
    /// The newest envelope still to be sent: queued behind the in-flight snapshot, or held for the retry of a refused one.
    private var pending: DisplayProjectionEnvelope?
    /// Refusals by the device since the last commit, new binding or new connection. A baseline mismatch says nothing against the content and is not one.
    private var refusalsInARow = 0
    /// Content given up on: publishing it again sends nothing. After a device refusal the recovery timer sends it again; after a
    /// local encoding failure there is no timer, and only changed content is attempted.
    private var givenUp: DisplayProjectionEnvelope?
    /// Waits either for the in-flight snapshot's result or for the time to send after a refusal.
    private var recoveryTimer: Task<Void, Never>?
    /// The recovery timer's wait: the armed one, or the one a write under way arms when it returns.
    private var recoveryWait = DeviceRuntimeIPCProjectionPublisher.resultTimeout
    /// Snapshots that got no result since the device last answered on this connection; only the first one is reported.
    private var unconfirmedCount = 0
    private var taskProjectionMetrics = DeviceRuntimeIPCProjectionMetrics()
    public init(
        transport: any DisplayProjectionTransport,
        sleepClock: any SleepClock = ContinuousSleepClock(),
        diagnostic: @escaping @Sendable (String, [String: String]) -> Void = { _, _ in }
    ) {
        self.transport = transport
        self.sleepClock = sleepClock
        self.diagnostic = diagnostic
        (commits, commitContinuation) = AsyncStream.makeStream(of: DisplayProjectionCommit.self)
    }

    public func publish(_ envelope: DisplayProjectionEnvelope) async -> DisplayProjectionReceipt {
        guard envelope.target == Self.primaryScreen else { return .rejected }
        if resultPump == nil {
            // Consumption of device results starts only on the first publish: before that there is no in-flight snapshot, so results have nothing to correspond to.
            resultPump = SnapshotResultPump(results: transport.snapshotResults) { [weak self] in
                await self?.settle($0)
            }
        }
        if bindingGeneration != envelope.bindingGeneration || connectionID != envelope.connectionID {
            // Within one wire generation an old ACK can still arrive. Give the
            // recovered board a fresh transaction number even for identical content.
            if bindingGeneration == envelope.bindingGeneration {
                chain.dropBaseline()
            } else {
                chain.restart()
            }
            bindingGeneration = envelope.bindingGeneration
            connectionID = envelope.connectionID
            endFlight()
            pending = nil
            refusalsInARow = 0
            givenUp = nil
            unconfirmedCount = 0
        }
        if let refused = givenUp {
            guard Self.differs(envelope, from: refused) else {
                // Kept so that a retry carries the current running time.
                pending = envelope
                return .unchanged
            }
            if refusalsInARow > 1, recoveryTimer != nil {
                pending = envelope
                shortenRecoveryWait()
                return .submitted
            }
            givenUp = nil
        }
        if let flight = inFlight {
            if Self.differs(envelope, from: pending ?? flight.envelope) {
                shortenRecoveryWait()
            }
            pending = envelope
            return await resendIfNeeded()
        }
        // With nothing in flight, this envelope supersedes whatever is still queued behind a failed write.
        pending = nil
        recoveryWait = Self.resultTimeout
        switch register(envelope) {
        case .flight(let flight): return await send(flight)
        case .receipt(let receipt): return receipt
        }
    }

    // MARK: - Sending

    /// Encode `envelope` and register it as in flight; the caller completes the write afterward. There is no in-flight snapshot at call time.
    private func register(_ envelope: DisplayProjectionEnvelope) -> Registration {
        precondition(inFlight == nil)
        cancelRecovery()
        guard let context = transport.currentProjectionContext(
            expectedGeneration: envelope.bindingGeneration
        ) else {
            return .receipt(transport.hasCurrentProjectionBinding ? .superseded : .unavailable)
        }
        let transaction: USBSnapshotTransaction
        do {
            guard case .transaction(let made) = try chain.makeTransaction(
                for: envelope.snapshot,
                taskCapacity: context.deviceInfo.taskCapacity
            ) else {
                recordTaskProjection(kind: nil, payloadByteCount: 0, frameCount: 0)
                recordQuotaReceipt(envelope, state: chain.acknowledged, receipt: "unchanged_previously_applied")
                return .receipt(.unchanged)
            }
            transaction = made
        } catch {
            givenUp = envelope
            Self.logger.error(
                "Display snapshot cannot be encoded sequence=\(envelope.snapshot.sequence) reason=\(String(describing: error), privacy: .public)")
            return .receipt(.rejected)
        }
        givenUp = nil
        let frames = USBSnapshotFragmenter.makeFrames(for: transaction)
        let flight = InFlight(
            generation: envelope.bindingGeneration,
            transaction: transaction,
            frames: frames,
            envelope: envelope,
            context: context)
        inFlight = flight
        recordTaskProjection(
            kind: transaction.mode,
            payloadByteCount: transaction.payload.count,
            frameCount: frames.count)
        recordQuotaReceipt(envelope, state: transaction.resultingState, receipt: "submitted")
        return .flight(flight)
    }

    /// Write out the registered in-flight snapshot. The actor is reentrant during the write, so this one may have already settled; only when it is still in flight is it handled by receipt.
    private func send(_ flight: InFlight) async -> DisplayProjectionReceipt {
        let receipt = await transport.publishProjection(flight.frames, context: flight.context)
        guard isCurrent(flight) else { return .submitted }
        switch receipt {
        case .submitted, .unchanged:
            armRecovery(after: recoveryWait)
            return .submitted
        case .superseded, .unavailable, .rejected, .screenUnavailable:
            endFlight()
            return receipt
        }
    }

    /// When an in-flight snapshot exists, new content is registered only as the latest pending; the same one is resent once as is, with the same snapshot number and the same fragment.
    /// When the device recognizes a retransmission, it only resends the acknowledgment.
    private func resendIfNeeded() async -> DisplayProjectionReceipt {
        guard let flight = inFlight, !flight.hasBeenResent else { return .submitted }
        let receipt = await transport.publishProjection(flight.frames, context: flight.context)
        if receipt == .submitted, isCurrent(flight) { inFlight?.hasBeenResent = true }
        return receipt
    }

    /// Replace the pending content with `envelope` and register it as in flight. There is no in-flight snapshot at call time.
    private func replacePending(with envelope: DisplayProjectionEnvelope) -> InFlight? {
        pending = nil
        switch register(envelope) {
        case .flight(let flight):
            return flight
        case .receipt(let receipt):
            reportUnsent(envelope, receipt: receipt)
            return nil
        }
    }

    /// Writes out a snapshot that no publication is waiting on, so a write the link does not take is reported here.
    private func sendUnattended(_ flight: InFlight) async {
        reportUnsent(flight.envelope, receipt: await send(flight))
    }

    private func reportUnsent(_ envelope: DisplayProjectionEnvelope, receipt: DisplayProjectionReceipt) {
        switch receipt {
        case .submitted, .unchanged:
            return
        case .superseded, .unavailable, .rejected, .screenUnavailable:
            let sequence = envelope.snapshot.sequence
            let receiptText = String(describing: receipt)
            diagnostic("snapshot.unsent", ["sequence": String(sequence), "receipt": receiptText])
            Self.logger.error(
                "Display snapshot not handed to the link sequence=\(sequence) receipt=\(receiptText, privacy: .public)")
        }
    }

    private func isCurrent(_ flight: InFlight) -> Bool {
        inFlight?.transaction.snapshotNumber == flight.transaction.snapshotNumber
            && inFlight?.generation == flight.generation
    }

    private func endFlight() {
        inFlight = nil
        cancelRecovery()
    }

    // MARK: - Recovery

    private func armRecovery(after delay: Duration) {
        cancelRecovery()
        recoveryTimer = Task { [weak self, sleepClock] in
            do {
                try await sleepClock.sleep(for: delay)
            } catch {
                return // Cancelled: what the timer was watching is over.
            }
            await self?.recoverProjection()
        }
    }

    private func cancelRecovery() {
        recoveryTimer?.cancel()
        recoveryTimer = nil
    }

    /// Changed content must not sit out a wait longer than `resultTimeout`, whether for a silent device's result or after a
    /// refusal. A wait already that short is left running, so content that keeps changing cannot postpone the recovery for ever.
    private func shortenRecoveryWait() {
        guard recoveryWait > Self.resultTimeout else { return }
        recoveryWait = Self.resultTimeout
        // No timer means the write is still under way, and it arms the timer when it returns.
        if recoveryTimer != nil { armRecovery(after: recoveryWait) }
    }

    /// Sends the latest content as a full snapshot, because the in-flight one got no result or a send after a refusal is due.
    /// The snapshot numbering carries on: the firmware drops a number lower than the newest it has seen in a session.
    private func recoverProjection() async {
        // A cancelled timer may already be past its sleep.
        guard !Task.isCancelled else { return }
        // This runs in the timer's own task: let go of it first, or registering would cancel the task that does the write below.
        recoveryTimer = nil
        guard let latest = pending ?? inFlight?.envelope ?? givenUp else {
            preconditionFailure("The recovery timer is armed only for an in-flight or a refused snapshot")
        }
        if let flight = inFlight {
            recoveryWait = min(recoveryWait * 2, Self.refusalRetryDelay)
            unconfirmedCount += 1
            if unconfirmedCount == 1 {
                let sequence = flight.envelope.snapshot.sequence
                diagnostic("snapshot.unconfirmed", [
                    "sequence": String(sequence),
                    "snapshot": String(flight.transaction.snapshotNumber),
                ])
                Self.logger.error(
                    "Display snapshot got no result from device, resending until it answers sequence=\(sequence) snapshot=\(flight.transaction.snapshotNumber)")
            }
        } else {
            recoveryWait = Self.resultTimeout
            Self.logger.notice("Sending display snapshot held after a refusal sequence=\(latest.snapshot.sequence)")
        }
        endFlight()
        givenUp = nil
        chain.dropBaseline()
        if let next = replacePending(with: latest) { await sendUnattended(next) }
    }

    // MARK: - Device results

    private func settle(_ delivery: DisplaySnapshotResult) async {
        guard let flight = inFlight,
              flight.generation == delivery.bindingGeneration,
              flight.transaction.snapshotNumber == delivery.result.snapshotNumber else { return }
        let sequence = flight.envelope.snapshot.sequence
        switch delivery.result.outcome {
        case .committed(let version, let digest, _):
            guard version == flight.transaction.targetVersion,
                  digest == flight.transaction.resultDigest else {
                // It does not correspond to the in-flight one: this one is still unconfirmed and stays in flight awaiting a real result.
                Self.logger.fault(
                    "Snapshot result does not match the in-flight transaction sequence=\(sequence) snapshot=\(flight.transaction.snapshotNumber) version=\(version) expected=\(flight.transaction.targetVersion)")
                return
            }
            endFlight()
            deviceAnswered()
            await committed(flight)
        case .rejected(let reason):
            endFlight()
            deviceAnswered()
            let reasonText = String(reason)
            recordQuotaReceipt(flight.envelope, state: chain.acknowledged, receipt: "rejected_\(reasonText)")
            diagnostic("snapshot.rejected", [
                "sequence": String(sequence),
                "snapshot": String(flight.transaction.snapshotNumber),
                "reason": reasonText,
            ])
            Self.logger.error(
                "Display snapshot rejected by device sequence=\(sequence) snapshot=\(flight.transaction.snapshotNumber) reason=\(reasonText, privacy: .public)")
            // Handle first, then notify: publishes arriving after the notification see the handled state, and are queued after the re-registered one.
            let followUp = recover(flight, reason: reason)
            commitContinuation.yield(.rejected(binding: flight.generation, sequence: sequence, reason: reason))
            if let next = followUp { await sendUnattended(next) }
        }
    }

    private func deviceAnswered() {
        if unconfirmedCount > 0 {
            Self.logger.notice("Device answers display snapshots again after \(self.unconfirmedCount) without a result")
        }
        recoveryWait = Self.resultTimeout
        unconfirmedCount = 0
    }

    private func committed(_ flight: InFlight) async {
        let hadTokenMetrics = chain.acknowledged?.tokenMetrics
        chain.acknowledge(flight.transaction)
        refusalsInARow = 0
        recordQuotaReceipt(flight.envelope, state: flight.transaction.resultingState, receipt: "applied")
        if hadTokenMetrics != flight.transaction.resultingState.tokenMetrics {
            let providers = (flight.envelope.snapshot.taskBoard?.tokenMetrics
                ?? flight.envelope.snapshot.tokenMetrics)?.providers ?? []
            for metric in providers.prefix(2) where metric.billingKind == .fixed {
                Self.logger.debug(
                    "HostLink account quota applied provider=\(String(describing: metric.provider), privacy: .public) seq=\(flight.envelope.snapshot.sequence) primary_remaining=\(metric.expandedPrimaryValue) secondary_remaining=\(metric.expandedSecondaryValue) health=\(String(describing: metric.health), privacy: .public) stale=\(metric.isStale)")
            }
        }
        // Register the pending one first, then notify: publishes arriving after the notification are queued behind it and do not jump ahead of it.
        let followUp = takePending()
        commitContinuation.yield(
            .applied(binding: flight.generation, snapshotNumber: flight.transaction.snapshotNumber, snapshot: flight.envelope.snapshot))
        if let next = followUp { await sendUnattended(next) }
    }

    /// Handling after rejection; returns the next one that needs to be written out. After any refusal the next one is a full
    /// snapshot: deltas built on a baseline that has diverged from the device would all be refused.
    private func recover(_ flight: InFlight, reason: UInt8) -> InFlight? {
        let latest = pending ?? flight.envelope
        chain.dropBaseline()
        guard reason != USBSnapshotRejectReason.baselineMismatch else { return replacePending(with: latest) }
        refusalsInARow += 1
        // The device's internal lock timeout also returns invalidPayload; it is a transient fault, so the first refusal
        // in a row gets one more attempt.
        if reason == USBSnapshotRejectReason.invalidPayload, refusalsInARow == 1 { return replacePending(with: latest) }
        let changed = Self.differs(latest, from: flight.envelope)
        if changed, refusalsInARow == 1 { return replacePending(with: latest) }
        // Given up on only here, where the timer is armed: without one, publishing the same content again would send nothing.
        givenUp = flight.envelope
        // No other send is certain to follow, so the timer makes one.
        recoveryWait = changed ? Self.resultTimeout : Self.refusalRetryDelay
        armRecovery(after: recoveryWait)
        return nil
    }

    /// Register the latest pending content as in flight. There is no in-flight snapshot at call time.
    private func takePending() -> InFlight? {
        guard let next = pending else { return nil }
        return replacePending(with: next)
    }

    // MARK: - Diagnostics

    private func recordQuotaReceipt(
        _ envelope: DisplayProjectionEnvelope,
        state: USBSnapshotState?,
        receipt: String
    ) {
        let providers = (envelope.snapshot.taskBoard?.tokenMetrics ?? envelope.snapshot.tokenMetrics)?.providers ?? []
        var fields = [
            "sequence": String(envelope.snapshot.sequence),
            "receipt": receipt,
            "same_binding": String(bindingGeneration == envelope.bindingGeneration),
            "encoded_slots": String(state == nil ? 0 : min(providers.count, 2)),
        ]
        for (index, metric) in providers.prefix(2).enumerated() {
            fields["slot_\(index)"] = "\(metric.provider.rawValue):\(metric.billingKind.rawValue)"
            fields["icon_\(index)"] = String(metric.showsProviderIcon)
            fields["primary_\(index)"] = String(metric.expandedPrimaryValue)
            fields["secondary_\(index)"] = String(metric.expandedSecondaryValue)
        }
        diagnostic("wire.receipt", fields)
    }

    private func recordTaskProjection(
        kind: USBSnapshotTransactionMode?,
        payloadByteCount: Int,
        frameCount: Int
    ) {
        guard let summary = taskProjectionMetrics.record(
            kind: kind,
            payloadByteCount: payloadByteCount,
            frameCount: frameCount
        ) else { return }
        Self.logger.notice(
            "HostLink task projection aggregate samples=\(summary.sampleCount) full=\(summary.fullCount) delta=\(summary.deltaCount) no_change=\(summary.noChangeCount) payload_bytes_total=\(summary.payloadBytesTotal) payload_bytes_max=\(summary.payloadBytesMaximum) frames_total=\(summary.frameCountTotal) frames_max=\(summary.frameCountMaximum)")
    }

    /// Whether the two differ in what the Screen shows, clocks apart: a working task's ticks every second, so on its
    /// own it must neither cut a wait short nor count as new content after a refusal.
    private static func differs(_ envelope: DisplayProjectionEnvelope, from other: DisplayProjectionEnvelope) -> Bool {
        contentComparable(envelope.snapshot) != contentComparable(other.snapshot)
    }

    /// Strips what `differs` ignores: the sequence number, timestamps, waveform samples and each card's running time.
    private static func contentComparable(_ snapshot: DisplaySnapshot) -> DisplaySnapshot {
        var comparable = snapshot
        comparable.sequence = 0
        comparable.generatedAt = .distantPast
        if var taskBoard = comparable.taskBoard {
            taskBoard.generatedAt = .distantPast
            for index in taskBoard.cards.indices {
                taskBoard.cards[index].elapsedSeconds = 0
            }
            if var boardMetrics = taskBoard.tokenMetrics {
                boardMetrics.providers = boardMetrics.providers.map { provider in
                    var provider = provider
                    provider.updatedAt = nil
                    return provider
                }
                taskBoard.tokenMetrics = boardMetrics
            }
            comparable.taskBoard = taskBoard
        }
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
}
