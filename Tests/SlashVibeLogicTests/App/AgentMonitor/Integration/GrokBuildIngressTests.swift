import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

/// Grok Build's read layer as the reduction layer sees it (design/agents/grok-build.md "Discovery", "Record reading",
/// "Perception"): the reachability detector, the ingress, the tail pool and the liveness evidence in the production recipe, over a
/// copy of the synthetic `GROK_HOME` in `Tests/Fixtures/AgentMonitor/grok-build/home-1.0/`.
@Suite struct GrokBuildIngressTests {

    private typealias World = GrokBuildReadLayerWorld

    private static let sessionID = SessionID(product: .grokBuild, productSessionID: World.fixtureSession)
    private static let anchor = JumpAnchor.terminal(.appleTerminalTab(tty: "/dev/ttys009"))
    private static let alive = MergedLiveness.alive(
        AgentProcessIdentity(pid: World.fixturePID, launchTime: World.fixtureLaunch, kind: .cliWindow),
        reliability: .authoritative)

    /// A world whose fixture session is held by its TUI, with the session discovered and its current turn read.
    private static func discovered() async throws -> World {
        let world = try World.fixture(anchor: anchor)
        world.setProcess(World.fixturePID, .alive(World.fixtureLaunch))
        await world.activate()
        await world.tick()
        try #require(await eventuallyHolds { await world.recordedBatchCount() >= 1 })
        world.tickTails()
        try #require(await eventuallyHolds { await world.recordedBatchCount() >= 2 })
        _ = await world.takeBatches()
        return world
    }

    private static func agentLine(prompt: String, text: String) -> String {
        #"{"timestamp":1794992570,"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(text)"}},"_meta":{"promptId":"\#(prompt)"}}}"#
    }

    @Test
    func heldSessionShowsAsACardAndItsInterruptedTurnIsRecovered() async throws {
        let world = try World.fixture(anchor: Self.anchor)
        defer { Task { await world.teardown() } }
        world.setProcess(World.fixturePID, .alive(World.fixtureLaunch))
        await world.activate()
        await world.tick()

        try #require(await eventuallyHolds { await world.recordedBatchCount() >= 1 })
        let discovery = try #require(await world.takeBatches().first)
        #expect(discovery.allSatisfy { $0.sessionID == Self.sessionID && $0.evidence == .persistedRecord })
        #expect(discovery.map(\.payload) == [
            .session(.started),
            .session(.descriptor(SessionDescriptorObservation(title: "Fix the login test", workingDirectory: "/tmp/grok-demo"))),
            .session(.jumpAnchor(Self.anchor)),
            .session(.surface(.cli)),
        ])
        // The entry left behind by pid 4343, which has exited, shows nothing.
        #expect(await world.ingress.trackedActivities().map(\.sessionID) == [Self.sessionID])

        // Reading starts at the last user message. It carries no promptId, so its prompt waits for the next line with a new key.
        world.tickTails()
        try #require(await eventuallyHolds { await world.recordedBatchCount() >= 1 })
        #expect(await world.takeBatches().flatMap { $0 }.map(\.payload) == [
            .turn(turnKey: "p2", parentTurnKey: nil,
                  observation: .started(TurnStartObservation(taskPrompt: "Add one more edge case"))),
            .turn(turnKey: "p2", parentTurnKey: nil, observation: .progress(TurnProgressObservation(text: "Writing the test case"))),
        ])
    }

    /// `turn_completed` ends the turn (`cancelled` is aborted); a late line of an older turn does not open it again.
    @Test
    func turnCompletedEndsTheTurnAndALateLineOfAnOlderTurnShowsNothing() async throws {
        let world = try await Self.discovered()
        defer { Task { await world.teardown() } }

        try world.appendUpdates([
            Self.agentLine(prompt: "p1", text: "A late line of the first turn"),
            #"{"timestamp":1794992575,"method":"_x.ai/session/update","params":{"sessionId":"s","update":{"sessionUpdate":"turn_completed","prompt_id":"p2","stop_reason":"cancelled"},"_meta":{"promptId":"p2"}}}"#,
        ])
        world.tickTails()
        try #require(await eventuallyHolds { await world.recordedBatchCount() >= 1 })
        #expect(await world.takeBatches().flatMap { $0 }.map(\.payload) == [
            .turn(turnKey: "p2", parentTurnKey: nil, observation: .aborted(TurnCompletionObservation())),
        ])
    }

    /// A line of a shape SlashVibe does not know stops reading that session: nothing after it reaches the card.
    @Test
    func anUnknownUpdateShapeStopsReadingThatSession() async throws {
        let world = try await Self.discovered()
        defer { Task { await world.teardown() } }

        try world.appendUpdates([#"{"method":"session/update","params":{"sessionId":"s","update":{"kind":"v2"}}}"#])
        world.tickTails()
        try world.appendUpdates([Self.agentLine(prompt: "p9", text: "A new turn")])
        world.tickTails()
        #expect(await world.drainBatches().allSatisfy(\.isEmpty))
    }

    /// An unreadable registry leaves liveness undecided (unknown is not absence); a readable registry without the entry is absence.
    @Test
    func livenessIsUndecidedWhileTheRegistryIsUnreadableAndAbsentOnceTheEntryIsGone() async throws {
        let world = try await Self.discovered()
        defer { Task { await world.teardown() } }
        #expect(await world.evidence.makeBatch().map(\.liveness) == [Self.alive])

        try Data(#"{"format":"v9"}"#.utf8).write(to: world.registryURL)
        world.nextProbeRound()
        await world.tick()
        #expect(await world.evidence.makeBatch().map(\.liveness) == [.frozen])
        #expect(await world.ingress.trackedActivities().map(\.sessionID) == [Self.sessionID])

        try Data("[]".utf8).write(to: world.registryURL)
        world.nextProbeRound()
        await world.tick()
        #expect(await world.evidence.makeBatch().map(\.liveness) == [.absent(.authoritative)])
    }

    /// A process whose state cannot be read is unknown: reading goes on and liveness stays undecided. Once the state reads again,
    /// reading continues where it was, without the current turn being read again as if another TUI had taken the session.
    @Test(.bug(id: "grok-build-unknown-holder-treated-as-ended",
               "an unreadable process state stopped the reading and reported the session absent, so the card ended"))
    func anUnreadableProcessStateKeepsTheCardAndItsTurnGoing() async throws {
        let world = try await Self.discovered()
        defer { Task { await world.teardown() } }

        world.setProcess(World.fixturePID, .unknown)
        await world.tick()
        #expect(await world.evidence.makeBatch().map(\.liveness) == [.frozen])

        try world.appendUpdates([Self.agentLine(prompt: "p2", text: "Still writing")])
        world.tickTails()
        try #require(await eventuallyHolds { await world.recordedBatchCount() >= 1 })
        #expect(await world.takeBatches().flatMap { $0 }.map(\.payload) == [
            .turn(turnKey: "p2", parentTurnKey: nil, observation: .progress(TurnProgressObservation(text: "Still writing"))),
        ])

        world.setProcess(World.fixturePID, .alive(World.fixtureLaunch))
        await world.tick()
        world.tickTails()
        #expect(await world.drainBatches().allSatisfy(\.isEmpty))
        #expect(await world.evidence.makeBatch().map(\.liveness) == [Self.alive])
    }
}
