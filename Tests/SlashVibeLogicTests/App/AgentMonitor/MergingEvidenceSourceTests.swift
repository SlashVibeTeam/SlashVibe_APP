import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

/// `MergingEvidenceSource`, the evidence source of every agent (design/mechanisms.md "Liveness evidence source protocol"): one
/// batch per probe round with the channels merged at the outlet, the sessions of a round read on every round, and the lifecycle
/// of its stream.
@Suite struct MergingEvidenceSourceTests {

    private final class StubMapping: RolloutSessionLocationSource, @unchecked Sendable {
        var files: [SessionID: URL]
        init(files: [SessionID: URL]) { self.files = files }
        func mappedRolloutFiles() async -> [SessionID: URL] { files }
    }

    /// A probe whose channel results the test sets per session, in the order the channels are given.
    private final class StubProbe: ChannelProbe, @unchecked Sendable {
        var channels: [SessionID: [ProbeResult]] = [:]
        private(set) var probedSessionIDs: [String] = []

        func probe(_ targets: [LivenessProbeTarget], forceRefresh: Bool) async -> [SessionProbeResult] {
            probedSessionIDs = targets.map(\.sessionID.productSessionID)
            return targets.compactMap { target in
                channels[target.sessionID].map { SessionProbeResult(sessionID: target.sessionID, channels: $0) }
            }
        }
    }

    private func session(_ key: String) -> SessionID {
        SessionID(product: .codex, productSessionID: key)
    }

    private let held = ProbeResult.held(
        AgentProcessIdentity(pid: 9001, launchTime: nil, kind: .guiApp), reliability: .authoritative)

    /// The first external read stays blocked even if its parent task is cancelled.
    private actor BlockedProbe: ChannelProbe {
        private var waiting: CheckedContinuation<Void, Never>?
        private(set) var cancelled = false
        private var active = 0
        private(set) var peak = 0
        private(set) var calls = 0

        func probe(_ targets: [LivenessProbeTarget], forceRefresh: Bool) async -> [SessionProbeResult] {
            calls += 1
            let call = calls
            active += 1
            peak = max(peak, active)
            defer { active -= 1 }
            if call == 1 {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { waiting = $0 }
                } onCancel: {
                    Task { await self.noteCancellation() }
                }
            }
            let verdict: ProbeResult = call == 1 || !forceRefresh ? .silent : .absent(.authoritative)
            return targets.map { SessionProbeResult(sessionID: $0.sessionID, channels: [verdict]) }
        }

        private func noteCancellation() { cancelled = true }

        func release() {
            waiting?.resume()
            waiting = nil
        }
    }

    @Test(arguments: [true, false])
    func expiredReadIsDiscardedAndOnlyRefreshedAfterItReturns(timerWakesFirst: Bool) async throws {
        let target = LivenessProbeTarget(sessionID: session("hung"), recordURL: nil)
        let blocked = BlockedProbe()
        let clock = ClockBox()
        let origin = clock.now
        let start = ContinuousClock.now
        let (wakeups, wake) = AsyncStream.makeStream(of: Void.self)
        let source = MergingEvidenceSource(
            targets: { [target] }, probe: blocked, logLabel: "slow",
            clock: { clock.now }, now: { start + .seconds(clock.now.timeIntervalSince(origin)) },
            sleep: { deadline in
                if deadline == start + .seconds(6) {
                    var iterator = wakeups.makeAsyncIterator()
                    _ = await iterator.next()
                } else {
                    try await ContinuousClock().sleep(until: deadline)
                }
            })
        await source.activate()
        let recorder = record(source)
        await source.probeOnTick()
        try #require(await eventuallyHolds { await blocked.calls == 1 })
        clock.now = origin.addingTimeInterval(6)
        if timerWakesFirst {
            wake.yield()
            try #require(await eventuallyHolds { await blocked.cancelled })
            for _ in 0..<5 { await source.probeOnTick() }
            #expect(await blocked.calls == 1)
        }
        // The worker can get CPU before either its timeout or the next periodic wakeup.
        await blocked.release()
        try #require(await eventuallyHolds { await recorder.all().last?.first?.liveness == .absent(.authoritative) })
        #expect(await recorder.all().count == 1)
        #expect(await blocked.calls == 2)
        #expect(await blocked.peak == 1)
        await source.shutdown()
        wake.finish()
    }

    @Test
    func aSlowCheckKeepsItsStartTimeEvenWhenDeliveredLater() async throws {
        let target = LivenessProbeTarget(sessionID: session("slow"), recordURL: nil)
        let blocked = BlockedProbe()
        let clock = ClockBox()
        let start = clock.now
        let source = MergingEvidenceSource(
            targets: { [target] }, probe: blocked, logLabel: "slow", clock: { clock.now })
        await source.activate()
        var reader = source.evidence.makeAsyncIterator()
        await source.probeOnTick()
        try #require(await eventuallyHolds { await blocked.calls == 1 })
        clock.now = start.addingTimeInterval(2)
        await blocked.release()
        let sample = try #require(await reader.next())
        #expect(sample.checkedAt == start)
        await source.shutdown()
    }

    @Test
    func appActivationsDuringASlowTickCauseOnlyOneFreshReadAndOtherSourcesKeepRunning() async throws {
        let target = LivenessProbeTarget(sessionID: session("slow"), recordURL: nil)
        let blocked = BlockedProbe()
        let source = MergingEvidenceSource(targets: { [target] }, probe: blocked, logLabel: "slow")
        let other = MergingEvidenceSource(targets: { [] }, probe: StubProbe(), logLabel: "other")
        await source.activate()
        await other.activate()
        let slowBatches = record(source)
        let fastBatches = record(other)

        await source.probeOnTick()
        try #require(await eventuallyHolds { await blocked.calls == 1 })
        for _ in 0..<10 {
            await source.probeOnce()
            await source.probeOnTick()
        }
        await other.probeOnce()
        await eventuallyHolds { await fastBatches.all().count == 1 }
        #expect(await blocked.calls == 1)
        await blocked.release()
        await eventuallyHolds { await slowBatches.all().count == 2 }
        #expect(await blocked.peak == 1)
        #expect(await blocked.calls == 2)
        #expect(await slowBatches.all().flatMap { $0 }.map(\.liveness) == [.frozen, .absent(.authoritative)])
        await source.shutdown()
        await other.shutdown()
    }

    @Test
    func revokingDuringAReadDropsItsResultAndAllowsOnlyTheNewRefresh() async throws {
        let target = LivenessProbeTarget(sessionID: session("old"), recordURL: nil)
        let blocked = BlockedProbe()
        let source = MergingEvidenceSource(targets: { [target] }, probe: blocked, logLabel: "test")
        let recorder = record(source)
        await source.activate()
        await source.probeOnTick()
        try #require(await eventuallyHolds { await blocked.calls == 1 })
        await source.probeOnce()
        await source.deactivate()
        await source.activate()
        await source.probeOnce()
        await blocked.release()

        await eventuallyHolds { await recorder.all().last?.first?.liveness == .absent(.authoritative) }
        #expect(await recorder.all().count == 1)
        #expect(await blocked.peak == 1)
        await source.shutdown()
    }

    /// Starts the consumer of the source's stream; every batch that arrives is recorded.
    private func record(_ source: MergingEvidenceSource) -> EvidenceBatchRecorder {
        let recorder = EvidenceBatchRecorder()
        let stream = source.evidence
        Task { for await batch in stream { await recorder.record(batch.facts) } }
        return recorder
    }

    @Test
    func probeRoundDeliversOneBatchWithTheMergedVerdictOfEveryTarget() async {
        let mapping = StubMapping(files: [
            session("held"): URL(fileURLWithPath: "/tmp/held.jsonl"),
            session("unheld"): URL(fileURLWithPath: "/tmp/unheld.jsonl"),
        ])
        let probe = StubProbe()
        probe.channels = [session("held"): [held], session("unheld"): [.absent(.authoritative)]]
        let source = MergingEvidenceSource(
            targets: { await LivenessProbeTarget.tracked(by: mapping) }, probe: probe, logLabel: "test.liveness")
        await source.activate()
        let recorder = record(source)

        await source.probeOnce()
        await eventuallyHolds { await recorder.all().count == 1 }

        let batches = await recorder.all()
        #expect(batches.count == 1)
        #expect(batches.first?.map(\.sessionID.productSessionID).sorted() == ["held", "unheld"])
        #expect(batches.first?.first { $0.sessionID == session("held") }?.liveness
            == .alive(AgentProcessIdentity(pid: 9001, launchTime: nil, kind: .guiApp), reliability: .authoritative))
        #expect(batches.first?.first { $0.sessionID == session("unheld") }?.liveness == .absent(.authoritative))
        #expect(probe.probedSessionIDs.sorted() == ["held", "unheld"])
    }

    @Test
    func channelsMergeInTheirDeclaredOrderAtTheOutlet() async throws {
        // Two channels hold the session: the first one in the agent's order binds it.
        let cli = ProbeResult.held(
            AgentProcessIdentity(pid: 42, launchTime: nil, kind: .cliWindow), reliability: .bestEffort)
        let mapping = StubMapping(files: [session("both"): URL(fileURLWithPath: "/tmp/both.jsonl")])
        let probe = StubProbe()
        probe.channels = [session("both"): [cli, held]]
        let source = MergingEvidenceSource(
            targets: { await LivenessProbeTarget.tracked(by: mapping) }, probe: probe, logLabel: "test.liveness")
        await source.activate()

        var reader = source.evidence.makeAsyncIterator()
        await source.probeOnce()
        let batch = try #require(await reader.next()).facts

        #expect(batch.map(\.liveness) == [.alive(
            AgentProcessIdentity(pid: 42, launchTime: nil, kind: .cliWindow), reliability: .bestEffort)])
    }

    @Test
    func roundWithoutTargetsDeliversAnEmptyBatchAndAsksNoProbe() async {
        let mapping = StubMapping(files: [:])
        let probe = StubProbe()
        let source = MergingEvidenceSource(
            targets: { await LivenessProbeTarget.tracked(by: mapping) }, probe: probe, logLabel: "test.liveness")
        await source.activate()
        let recorder = record(source)

        await source.probeOnce()
        await eventuallyHolds { await recorder.all().count == 1 }

        #expect(await recorder.all() == [[]])
        #expect(probe.probedSessionIDs.isEmpty)
    }

    @Test
    func sessionsTrackedAfterOneRoundEnterTheNextBatch() async throws {
        let mapping = StubMapping(files: [session("first"): URL(fileURLWithPath: "/tmp/first.jsonl")])
        let probe = StubProbe()
        probe.channels = [session("first"): [held], session("second"): [held]]
        let source = MergingEvidenceSource(
            targets: { await LivenessProbeTarget.tracked(by: mapping) }, probe: probe, logLabel: "test.liveness")
        await source.activate()

        var reader = source.evidence.makeAsyncIterator()
        await source.probeOnce()
        let first = try #require(await reader.next())
        #expect(first.facts.map(\.sessionID.productSessionID) == ["first"])

        mapping.files[session("second")] = URL(fileURLWithPath: "/tmp/second.jsonl")
        await source.probeOnce()
        let next = try #require(await reader.next())
        #expect(next.facts.map(\.sessionID.productSessionID).sorted() == ["first", "second"])
    }

    @Test
    func deactivatedSourceDeliversNothingAndAsksNoProbe() async {
        let mapping = StubMapping(files: [session("held"): URL(fileURLWithPath: "/tmp/held.jsonl")])
        let probe = StubProbe()
        probe.channels = [session("held"): [held]]
        let source = MergingEvidenceSource(
            targets: { await LivenessProbeTarget.tracked(by: mapping) }, probe: probe, logLabel: "test.liveness")
        await source.activate()
        await source.deactivate()
        await source.probeOnce()
        await source.shutdown()

        var reader = source.evidence.makeAsyncIterator()
        #expect(await reader.next() == nil)
        #expect(probe.probedSessionIDs.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func shutdownEndsTheStreamAndLaterRoundsDeliverNothing() async {
        let mapping = StubMapping(files: [session("held"): URL(fileURLWithPath: "/tmp/held.jsonl")])
        let probe = StubProbe()
        probe.channels = [session("held"): [held]]
        let source = MergingEvidenceSource(
            targets: { await LivenessProbeTarget.tracked(by: mapping) }, probe: probe, logLabel: "test.liveness")
        await source.activate()
        let recorder = EvidenceBatchRecorder()
        let stream = source.evidence
        let consumer = Task { for await batch in stream { await recorder.record(batch.facts) } }

        await source.probeOnce()
        await eventuallyHolds { await recorder.all().count == 1 }
        await source.shutdown()
        await source.probeOnce()
        await consumer.value

        #expect(await recorder.all().count == 1)
    }
}

/// The evidence batches that reached a source's stream.
private actor EvidenceBatchRecorder {
    private(set) var batches: [[SessionLivenessEvidence]] = []

    func record(_ batch: [SessionLivenessEvidence]) {
        batches.append(batch)
    }

    func all() -> [[SessionLivenessEvidence]] {
        batches
    }

}
