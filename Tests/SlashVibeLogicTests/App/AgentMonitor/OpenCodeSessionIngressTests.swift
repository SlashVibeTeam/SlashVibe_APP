import Foundation
import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

/// What is specific to `OpenCodeSessionIngress` (design/agents/opencode.md "Discovery" and "Eviction"): the discovery condition
/// below the gate, the replayed last turn, the anchor host, and the eviction gate. The discovery gate itself is
/// `IngressGateConformanceTests`.
@Suite struct OpenCodeSessionIngressTests {

    /// Session activity times are relative to this clock (the display window is 7 days in Debug builds).
    private static let now = Date(timeIntervalSince1970: 1_783_001_000)

    private func sessionStartedIDs(_ batches: [[AgentObservation]]) -> Set<String> {
        var ids = Set<String>()
        for observation in batches.flatMap({ $0 }) {
            if case .session(.started) = observation.payload {
                ids.insert(observation.sessionID.productSessionID)
            }
        }
        return ids
    }

    /// The host of the most recent anchor observation of a session (for duplicate anchors in the same beat, take any one).
    private func anchorHost(_ batches: [[AgentObservation]], sessionID: String) -> TerminalHost? {
        for observation in batches.flatMap({ $0 }).reversed() {
            if observation.sessionID.productSessionID == sessionID,
               case .session(.jumpAnchor(.terminal(.openCodeSession(let host, _)))) = observation.payload {
                return host
            }
        }
        return nil
    }

    /// The two programs a user reaches OpenCode's sessions with.
    enum AgentProgram: Sendable, CaseIterable {
        case terminalUI, desktopApp
    }

    /// A TUI showing a session, or on its home page with nil.
    private static func tui(showing sessionID: String?) -> OpenCodeReadLayerWorld.ViewerFixture {
        (pid: 101, sessionID: sessionID, updatedAtMSAgo: 1_000, termProgram: "iTerm.app")
    }

    @Test(arguments: AgentProgram.allCases)
    func discoveryBringsInTheSessionsTheOpenProgramShows(_ program: AgentProgram) async throws {
        let overAgeMS = (AgentMonitorConstants.recentSessionWindow + 3_600) * 1_000
        let world = try await OpenCodeReadLayerWorld.make(
            now: Self.now,
            sessions: [
                (id: "ses-a", idleMSAgo: 10_000, archived: false),
                (id: "ses-b", idleMSAgo: 50_000, archived: false),
                (id: "ses-arch", idleMSAgo: 10_000, archived: true),
                (id: "ses-old", idleMSAgo: overAgeMS, archived: false),
            ],
            viewers: program == .terminalUI ? [Self.tui(showing: nil)] : [],
            desktopAppRunning: program == .desktopApp
        )
        defer { Task { await world.teardown() } }
        _ = await world.drainBatches()

        // The desktop app lists every recent session. A TUI brings in the one it shows, and none from its home page.
        if program == .terminalUI {
            await world.refresh()
            #expect(sessionStartedIDs(await world.drainBatches()).isEmpty)
            try world.setViewer(Self.tui(showing: "ses-a"))
        }
        await world.refresh()
        let batches = await world.drainBatches()
        let observations = batches.flatMap { $0 }
        let listed: Set<String> = program == .terminalUI ? ["ses-a"] : ["ses-a", "ses-b"]
        #expect(sessionStartedIDs(batches) == listed)  // neither archived nor over-age rows
        // Only a TUI is a jump target; the desktop app offers none.
        let jumpHost: TerminalHost? = program == .terminalUI ? .iTerm : nil
        #expect(anchorHost(batches, sessionID: "ses-a") == jumpHost)
        // Discovered ⇒ described: besides started, a descriptor (title + working directory) is carried.
        let hasDescriptor = observations.contains {
            if case .session(.descriptor(let descriptor)) = $0.payload,
               $0.sessionID.productSessionID == "ses-a" {
                return descriptor.title == "Title ses-a" && descriptor.workingDirectory == "/tmp/ses-a"
            }
            return false
        }
        #expect(hasDescriptor)

        guard program == .terminalUI else { return }
        try world.setViewer(Self.tui(showing: "ses-b"))
        await world.refresh()
        #expect(sessionStartedIDs(await world.drainBatches()) == ["ses-b"])
    }

    /// What a session row records of its last turn, and what the card shows of it after a restart.
    enum RecordedTurn: Sendable, CaseIterable {
        case succeeded, failed, interrupted, running, firstTurnRunning, succeededBeforeConnection
        case unknownOutcome, noOutcome, noStartTime, noEndColumn

        var outcome: String? {
            switch self {
            // A running turn keeps the outcome of the turn before it.
            case .succeeded, .succeededBeforeConnection, .running, .noStartTime, .noEndColumn: "succeeded"
            case .failed: "failed"
            case .interrupted: "interrupted"
            case .unknownOutcome: "paused"
            case .firstTurnRunning, .noOutcome: nil
            }
        }

        /// How long before now the row's end time is; a running turn still has the end of the turn before it, if there was one.
        var endedMSAgo: Double? {
            switch self {
            case .running: 240_000
            case .firstTurnRunning: nil
            default: 60_000
            }
        }

        var isRunning: Bool { self == .running || self == .firstTurnRunning }

        /// Nil is no card. A running turn and one finished before the app connected show IDLE, as a replayed Codex turn does.
        var card: BoardState? {
            switch self {
            case .succeeded: .check
            case .failed: .error
            case .interrupted, .running, .firstTurnRunning, .succeededBeforeConnection: .idle
            case .unknownOutcome, .noOutcome, .noStartTime, .noEndColumn: nil
            }
        }
    }

    @Test(arguments: RecordedTurn.allCases)
    func restartShowsTheLastTurnOfAnOpenDesktopAppsSession(_ recorded: RecordedTurn) async throws {
        let world = try await OpenCodeReadLayerWorld.make(
            now: Self.now,
            sessions: [(id: "ses-a", idleMSAgo: 60_000, archived: false)],
            desktopAppRunning: true
        )
        defer { Task { await world.teardown() } }
        _ = await world.drainBatches()
        // Started three minutes ago and, unless still running, ended a minute ago.
        try world.setTurn(
            "ses-a",
            startedMSAgo: recorded == .noStartTime ? nil : 180_000,
            endedMSAgo: recorded.endedMSAgo,
            outcome: recorded.outcome
        )
        if recorded == .noEndColumn { try world.dropColumn("time_idle") }
        await world.reconcile()

        var registry = AgentPresenceIndex()
        let discovered = await world.drainBatches().flatMap { $0 }
        var effects = reduce(discovered, into: &registry)
        effects += await probe(world, into: &registry)

        let connectedAt = recorded == .succeededBeforeConnection ? Self.now : .distantPast
        let card = AgentTaskBoardProjection(readyCompletionAfter: connectedAt)
            .makeTaskBoard(from: AgentMonitorSnapshot(presences: registry.shownPresences), generatedAt: Self.now)
            .cards.first
        #expect(card?.boardState == recorded.card)
        let elapsed: Int? = recorded.card == nil ? nil : recorded.isRunning ? 180 : 120
        #expect(card?.elapsedSeconds == elapsed)
        let noticed = effects.contains(where: Self.isCompletionNotice)
        #expect(!noticed, "restored history is not news")
    }

    @Test(.bug(id: "opencode-unknown-outcome-in-public-log"))
    func skippedTurnsReportMissingAndUnrecognizedOutcomesWithoutDatabaseText() async throws {
        let logs = LogCapture()
        let ids = ["private-one", "private-two", "private-three"]
        let world = try await OpenCodeReadLayerWorld.make(
            now: Self.now,
            sessions: ids.map { (id: $0, idleMSAgo: 60_000, archived: false) },
            desktopAppRunning: true,
            logOutcome: logs.handler
        )
        defer { Task { await world.teardown() } }
        for (i, id) in ids.enumerated() {
            try world.setTurn(id, startedMSAgo: 180_000, endedMSAgo: 60_000, outcome: i == 0 ? nil : "private-outcome-\(i)")
        }

        await world.reconcile()

        let warnings = logs.all().filter { $0.level == .warning }.map(\.message)
        #expect(warnings.count == 2)
        #expect(warnings.contains { $0.contains("missing") })
        #expect(warnings.contains { $0.contains("unrecognized") })
        #expect(!warnings.contains { $0.contains("private-") })
    }

    /// Where the turn SlashVibe hears live stands when its session is discovered.
    enum DiscoveredTurn: Sendable, CaseIterable {
        case running, finished, endedInTheRowBeforeItsFrame, runningSinceBeforeMonitoring

        var rowHasEnded: Bool { self == .finished || self == .endedInTheRowBeforeItsFrame }

        /// How many of the turn's two live observations, its start and its end, arrive before discovery.
        var heardBeforeDiscovery: Int {
            switch self {
            case .running, .endedInTheRowBeforeItsFrame: 1
            case .finished: 2
            case .runningSinceBeforeMonitoring: 0
            }
        }
    }

    /// The list the ingress holds can be a tick behind, and the row ahead of the live frames: discovery must neither bring back the
    /// turn before the live one nor end the live one without its reply.
    @Test(arguments: DiscoveredTurn.allCases)
    func discoveryAfterLiveFramesKeepsTheLiveTurn(_ turn: DiscoveredTurn) async throws {
        let heardFromStart = turn != .runningSinceBeforeMonitoring
        let world = try await OpenCodeReadLayerWorld.make(
            now: Self.now,
            sessions: [(id: "ses-a", idleMSAgo: 200_000, archived: false)],
            desktopAppRunning: true,
            monitoringStartedMSAgo: heardFromStart ? 60_000 : 0
        )
        defer { Task { await world.teardown() } }
        _ = await world.drainBatches()
        try world.setTurn("ses-a", startedMSAgo: 300_000, endedMSAgo: 200_000, outcome: "succeeded")
        await world.index.reconcile()

        // The next turn reaches the row before the index is read again.
        try world.setTurn(
            "ses-a", startedMSAgo: 30_000, endedMSAgo: turn.rowHasEnded ? 5_000 : 200_000, outcome: "succeeded"
        )
        let live = try liveTurn(startedMSAgo: 30_000, finished: turn != .running)
        var registry = AgentPresenceIndex()
        _ = reduce(Array(live.prefix(turn.heardBeforeDiscovery)), into: &registry)

        await world.refresh()
        let discovered = await world.drainBatches().flatMap { $0 }
        var effects = reduce(discovered, into: &registry)
        effects += await probe(world, into: &registry)
        // The rest arrives afterwards; a start from before monitoring was never heard.
        _ = reduce(Array(live.dropFirst(max(turn.heardBeforeDiscovery, 1))), into: &registry)

        let card = try #require(
            AgentTaskBoardProjection()
                .makeTaskBoard(from: AgentMonitorSnapshot(presences: registry.shownPresences), generatedAt: Self.now)
                .cards.first
        )
        let isRunning = turn == .running
        #expect(card.boardState == (isRunning ? .run : .check))
        #expect(card.promptText == (heardFromStart ? "live prompt" : ""))
        #expect(card.replyText == (isRunning ? "" : "live reply"))
        #expect(card.elapsedSeconds == (isRunning ? 30 : 25))
        let noticed = effects.contains(where: Self.isCompletionNotice)
        #expect(!noticed)
    }

    /// The observations of a live turn of `ses-a`, as the plugin frames it.
    private func liveTurn(startedMSAgo: Double, finished: Bool) throws -> [AgentObservation] {
        let startedMS = Self.now.timeIntervalSince1970 * 1_000 - startedMSAgo
        var events: [(type: String, created: Double, data: [String: Any])] = [
            ("session.inbox.enqueued", startedMS - 1,
             ["sessionID": "ses-a", "item": ["type": "user", "payload": ["text": "live prompt"]]]),
            ("session.execution.started", startedMS, ["sessionID": "ses-a"]),
        ]
        if finished {
            events.append(("session.text.ended", startedMS + 1, ["sessionID": "ses-a", "text": "live reply"]))
            events.append(("session.execution.succeeded", startedMS + 25_000, ["sessionID": "ses-a"]))
        }
        var plugin = OpenCodePluginSimulator()
        let context = HookInvocationContext(
            bundleIdentifier: nil, capturedAt: Self.now, cwd: "/tmp/ses-a",
            parentPid: 6001, termProgram: nil, termSessionId: nil, tmuxPane: nil, tty: nil)
        return try events
            .compactMap { event in
                plugin.handle([
                    "id": "evt_\(Int(event.created))", "type": event.type, "created": event.created, "data": event.data,
                ])
            }
            .flatMap { frame in
                try OpenCodeObservationAdapter.observations(
                    frameID: UUID().uuidString, payload: frame.payload, context: context,
                    deliveryMode: .fireAndForget, observedAt: Self.now).get()
            }
    }

    private func reduce(_ observations: [AgentObservation], into registry: inout AgentPresenceIndex) -> [AgentMonitorEffect] {
        var effects: [AgentMonitorEffect] = []
        for observation in observations {
            let reduction = AgentObservationReducer.reduce(observation, in: registry)
            registry = reduction.registry
            effects += reduction.effects
        }
        return effects
    }

    /// One liveness round of the real probe over the tracked sessions.
    private func probe(
        _ world: OpenCodeReadLayerWorld, into registry: inout AgentPresenceIndex
    ) async -> [AgentMonitorEffect] {
        let targets = await LivenessProbeTarget.tracked(by: world.ingress)
        var effects: [AgentMonitorEffect] = []
        for result in await world.reachability.probe(targets) {
            let reduction = LivenessReducer.reduce(
                SessionLivenessEvent(sessionID: result.sessionID, liveness: result.liveness, checkedAt: Self.now),
                in: registry)
            registry = reduction.registry
            effects += reduction.effects
        }
        return effects
    }

    private static func isCompletionNotice(_ effect: AgentMonitorEffect) -> Bool {
        if case .upsertCompletion = effect { true } else { false }
    }

    @Test
    func anchorHostPrefersViewingTuiThenMostRecent() async throws {
        // The TUI currently displaying that session (iTerm) first; a session not being displayed takes the most recently switched TUI
        // (ghostty, newer updatedAt) — same rule as jumpTarget(sessionID:).
        let world = try await OpenCodeReadLayerWorld.make(
            now: Self.now,
            sessions: [
                (id: "ses-a", idleMSAgo: 10_000, archived: false),
                (id: "ses-b", idleMSAgo: 20_000, archived: false),
            ],
            viewers: [
                (pid: 201, sessionID: nil, updatedAtMSAgo: 1_000, termProgram: "ghostty"),
                (pid: 202, sessionID: "ses-a", updatedAtMSAgo: 60_000, termProgram: "iTerm.app"),
            ],
            desktopAppRunning: true
        )
        defer { Task { await world.teardown() } }
        _ = await world.drainBatches()

        await world.refresh()
        let batches = await world.drainBatches()
        #expect(anchorHost(batches, sessionID: "ses-a") == .iTerm)  // the TUI currently displaying it
        #expect(anchorHost(batches, sessionID: "ses-b") == .ghostty)  // the most recently switched TUI
    }

    @Test
    func deletedSessionEndsAndIsNoLongerHeldWhileTheDesktopAppIsOpen() async throws {
        let world = try await OpenCodeReadLayerWorld.make(
            now: Self.now,
            sessions: [(id: "ses-a", idleMSAgo: 10_000, archived: false)],
            desktopAppRunning: true
        )
        defer { Task { await world.teardown() } }
        _ = await world.drainBatches()
        await world.refresh()
        _ = await world.drainBatches()
        #expect(await world.ingress.trackedSessionIDs() == ["ses-a"])

        try world.deleteSession("ses-a")
        await world.reconcile()

        let ended = await world.drainBatches().flatMap { $0 }
        #expect(ended.map(\.payload) == [.session(.ended)])
        // Untracked, so no later probe round holds it again.
        #expect(await world.ingress.trackedSessionIDs().isEmpty)
    }

    @Test(.bug(id: "opencode-deleted-session-past-discovery-limit"), arguments: [false, true])
    func aTrackedSessionPastTheRowLimitEndsOnlyWhenDeletedOrArchived(archived: Bool) async throws {
        let world = try await OpenCodeReadLayerWorld.make(
            now: Self.now,
            sessions: [(id: "ses-a", idleMSAgo: 10_000, archived: false)],
            desktopAppRunning: true
        )
        defer { Task { await world.teardown() } }
        await world.reconcile()
        _ = await world.drainBatches()
        try #require(await world.ingress.trackedSessionIDs() == ["ses-a"])

        for i in 0..<OpenCodeSessionIndexOwner.deliveredRowsLimit {
            try world.insertSession((id: "newer-\(i)", idleMSAgo: 1_000, archived: true))
        }
        await world.reconcile()
        #expect(await world.drainBatches().isEmpty)
        #expect(await world.ingress.trackedSessionIDs() == ["ses-a"])

        try world.deleteSession("ses-a")
        if archived { try world.insertSession((id: "ses-a", idleMSAgo: 10_000, archived: true)) }
        await world.reconcile()

        let ended = await world.drainBatches().flatMap { $0 }
        #expect(ended.map(\.payload) == [.session(.ended)])
        #expect(await world.ingress.trackedSessionIDs().isEmpty)
    }

    @Test(arguments: AgentProgram.allCases)
    func overAgeSessionStopsBeingTrackedOnlyWhileAnAgentProgramRuns(_ program: AgentProgram) async throws {
        // A running agent program is the gate of over-age eviction (design/agents/opencode.md "Discovery"): with none a session past
        // the window stays tracked, with one it is dropped, and nothing reaches the reduction layer either way
        // (design/perception.md "Display formula").
        let world = try await OpenCodeReadLayerWorld.make(
            now: Self.now,
            sessions: [(id: "ses-a", idleMSAgo: 10_000, archived: false)],
            viewers: program == .terminalUI ? [Self.tui(showing: "ses-a")] : [],
            desktopAppRunning: program == .desktopApp
        )
        defer { Task { await world.teardown() } }
        _ = await world.drainBatches()
        await world.refresh()
        _ = await world.drainBatches()
        #expect(await world.ingress.trackedSessionIDs() == ["ses-a"])

        func setProgram(running: Bool) throws {
            switch program {
            // The gate asks only for a live TUI, so one on its home page opens it.
            case .terminalUI: try world.setViewer(running ? Self.tui(showing: nil) : nil)
            case .desktopApp: world.setDesktopApp(running: running)
            }
        }
        let later = Self.now.addingTimeInterval(AgentMonitorConstants.recentSessionWindow + 3_600)
        try setProgram(running: false)
        await world.evictStale(at: later)
        #expect(await world.ingress.trackedSessionIDs() == ["ses-a"])

        try setProgram(running: true)
        await world.evictStale(at: later)
        #expect(await world.ingress.trackedSessionIDs().isEmpty)
        #expect(await world.drainBatches().allSatisfy(\.isEmpty))
    }
}
