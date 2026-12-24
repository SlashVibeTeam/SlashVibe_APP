import Foundation
import SlashVibeDeviceProtocols
import SlashVibeApplication
import SlashVibeDomain
import Testing

/// Publishing invariant of the Coordinator probe batch entry (docs/architecture/state-and-data-flow.md, "One mutation, one
/// publish"): one probe round yields one batch of events (sharing the beat time within the batch), reduced one by one with
/// one consolidated publish — snapshot subscribers receive a new snapshot only once per beat.
@Suite struct AgentMonitorCoordinatorLivenessIngestTests {

    private let sessionID = SessionID(product: .codex, productSessionID: "beat")
    private let startedAt = Date(timeIntervalSince1970: 1_783_000_000)

    @Test
    func revocationAfterHandoffCannotRestoreACardOrAdvanceTheNewActivationsClock() async throws {
        let coordinator = makeAgentMonitorCoordinatorForTest()
        await coordinator.ingest(startupClaim())
        let stale = AgentMonitoringActivation()
        let holder = SessionLivenessEvidence(
            sessionID: sessionID,
            liveness: .alive(AgentProcessIdentity(pid: 7001, launchTime: nil, kind: .guiApp),
                             reliability: .authoritative))
        let delayed = SessionLivenessBatch(
            facts: [holder], checkedAt: startedAt.addingTimeInterval(30), activation: stale)
        stale.invalidate()
        await coordinator.ingest(delayed)
        #expect(await coordinator.latestSnapshot()?.presences[sessionID] == nil)

        // The resumed source's wall clock may be behind the old one. Its own first contact still counts.
        let current = AgentMonitoringActivation()
        await coordinator.ingest(SessionLivenessBatch(
            facts: [holder], checkedAt: startedAt.addingTimeInterval(3), activation: current))
        #expect(await coordinator.latestSnapshot()?.presences[sessionID] != nil)
        await coordinator.ingest(SessionLivenessBatch(
            facts: [SessionLivenessEvidence(sessionID: sessionID, liveness: .absent(.authoritative))],
            checkedAt: startedAt.addingTimeInterval(30), activation: stale))
        #expect(await coordinator.latestSnapshot()?.presences[sessionID] != nil)
        await coordinator.shutdown()
    }

    @Test
    func missingAndUnreadableChecksDoNotInventAbsenceAndAnEarlierHolderCannotUndoAnEnd() async {
        let coordinator = makeAgentMonitorCoordinatorForTest()
        await coordinator.ingest(startupClaim())
        let activation = AgentMonitoringActivation()
        let held = MergedLiveness.alive(
            AgentProcessIdentity(pid: 7001, launchTime: nil, kind: .guiApp), reliability: .authoritative)
        func batch(_ verdict: MergedLiveness?, at offset: TimeInterval) -> SessionLivenessBatch {
            SessionLivenessBatch(
                facts: verdict.map { [SessionLivenessEvidence(sessionID: sessionID, liveness: $0)] } ?? [],
                checkedAt: startedAt.addingTimeInterval(offset), activation: activation)
        }
        await coordinator.ingest(batch(held, at: 3))
        await coordinator.ingest(batch(nil, at: 15))
        #expect(await coordinator.latestSnapshot()?.presences[sessionID] != nil)
        await coordinator.ingest(batch(.frozen, at: 6))
        await coordinator.ingest(batch(.frozen, at: 18))
        #expect(await coordinator.latestSnapshot()?.presences[sessionID] != nil)
        await coordinator.ingest(batch(.absent(.authoritative), at: 21))
        #expect(await coordinator.latestSnapshot()?.presences[sessionID] == nil)

        await coordinator.ingest(batch(held, at: 24))
        // A late CLI result must not bind the sealed session to the old terminal. Otherwise its
        // PID would exclude the new terminal even though the old result never lit the card.
        func terminal(_ pid: Int32) -> MergedLiveness {
            .alive(AgentProcessIdentity(pid: pid, launchTime: nil, kind: .cliWindow), reliability: .bestEffort)
        }
        let earlier = batch(terminal(42), at: 25)
        let end = startedAt.addingTimeInterval(26)
        await coordinator.ingest([AgentObservation(
            sessionID: sessionID, occurredAt: end, observedAt: end,
            evidence: .directEvent, payload: .session(.ended))])
        await coordinator.ingest(earlier)
        #expect(await coordinator.latestSnapshot()?.presences[sessionID] == nil)
        await coordinator.ingest(batch(terminal(43), at: 27))
        #expect(await coordinator.latestSnapshot()?.presences[sessionID] != nil)
        await coordinator.shutdown()
    }

    @Test
    func livenessBatchIngestPublishesSingleSnapshot() async throws {
        let coordinator = makeAgentMonitorCoordinatorForTest()
        let source = BufferedObservationSource()
        await coordinator.attach(source)
        source.emit(startupClaim())
        let claimed = await eventuallyHolds("the startup claim reaches the snapshot") {
            await coordinator.latestSnapshot() != nil
        }
        try #require(claimed)

        // A new subscription first receives the current state, then a batch of three alive events (same beat) adds one publish.
        let stream = await coordinator.makeSnapshotStream()
        let counter = SnapshotCountBox()
        let consumer = Task { for await _ in stream { counter.add() } }
        defer { consumer.cancel() }
        // The stream keeps one element: a publish that comes before the subscriber has read the current state replaces it, and the
        // subscriber then sees one snapshot where this test counts two.
        let replayed = await eventuallyHolds("a new subscriber first receives the current state") { counter.value == 1 }
        try #require(replayed)

        let beat = startedAt.addingTimeInterval(10)
        let alive = SessionLivenessEvidence(
            sessionID: sessionID,
            liveness: .alive(
                AgentProcessIdentity(pid: 7001, launchTime: nil, kind: .guiApp),
                reliability: .authoritative))
        await coordinator.ingest(SessionLivenessBatch(
            facts: [alive, alive, alive], checkedAt: beat, activation: AgentMonitoringActivation()))

        let published = await eventuallyHolds("the batch reaches a subscriber as one publish") { counter.value >= 2 }
        try #require(published)
        // Nothing more may come for the batch. The stream is ended once the count has stood still for a moment, and the count
        // is final when the consumer has seen the stream end.
        await waitUntilTheCountStandsStill(counter)
        source.finish()
        await coordinator.shutdown()
        await consumer.value
        #expect(counter.value == 2, "One batch of probe events = one publish (initial state + this beat)")
    }

    private func startupClaim() -> [AgentObservation] {
        AgentPresenceClaim(
            sessionID: sessionID,
            operability: .anchorable(.application(.codexThread(id: "beat"))),
            descriptor: SessionDescriptorObservation(
                title: "Beat publish",
                workingDirectory: "/Users/user"
            ),
            occurredAt: startedAt
        ).persistedObservations(observedAt: startedAt.addingTimeInterval(1))
    }

    /// Waits until a quarter of a second passed without a new snapshot.
    private func waitUntilTheCountStandsStill(_ counter: SnapshotCountBox) async {
        var last = counter.value
        var lastChange = Date()
        // wait-exempt: a quiet period: the count has stood still for a quarter of a second.
        while Date().timeIntervalSince(lastChange) < 0.25 {
            try? await Task.sleep(for: .milliseconds(10))
            let count = counter.value
            if count != last {
                last = count
                lastChange = Date()
            }
        }
    }
}

private final class SnapshotCountBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func add() {
        lock.lock(); defer { lock.unlock() }
        count += 1
    }

    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }
}
