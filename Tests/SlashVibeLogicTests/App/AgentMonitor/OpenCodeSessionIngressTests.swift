import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

/// What is specific to `OpenCodeSessionIngress` (design/agents/opencode.md "Discovery" and "Eviction"): the discovery condition
/// below the gate, the anchor host, and the eviction gate. The discovery gate itself is `IngressGateConformanceTests`.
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

    /// A TUI parked on the home page.
    private static let parkedTUI: OpenCodeReadLayerWorld.ViewerFixture =
        (pid: 101, sessionID: nil, updatedAtMSAgo: 1_000, termProgram: "iTerm.app")

    @Test(arguments: AgentProgram.allCases)
    func agentProgramDiscoversTheRecentSessions(_ program: AgentProgram) async throws {
        // A TUI parked on the home page (sessionID nil) also counts as "present": all unarchived sessions within the display window pass the gate.
        let overAgeMS = (AgentMonitorConstants.recentSessionWindow + 3_600) * 1_000
        let world = try await OpenCodeReadLayerWorld.make(
            now: Self.now,
            sessions: [
                (id: "ses-a", idleMSAgo: 10_000, archived: false),
                (id: "ses-b", idleMSAgo: 50_000, archived: false),
                (id: "ses-arch", idleMSAgo: 10_000, archived: true),
                (id: "ses-old", idleMSAgo: overAgeMS, archived: false),
            ],
            viewers: program == .terminalUI ? [Self.parkedTUI] : [],
            desktopAppRunning: program == .desktopApp
        )
        defer { Task { await world.teardown() } }
        _ = await world.drainBatches()

        await world.refresh()
        let batches = await world.drainBatches()
        let observations = batches.flatMap { $0 }
        #expect(sessionStartedIDs(batches) == ["ses-a", "ses-b"])  // neither archived nor over-age rows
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
            ]
        )
        defer { Task { await world.teardown() } }
        _ = await world.drainBatches()

        await world.refresh()
        let batches = await world.drainBatches()
        #expect(anchorHost(batches, sessionID: "ses-a") == .iTerm)  // the TUI currently displaying it
        #expect(anchorHost(batches, sessionID: "ses-b") == .ghostty)  // the most recently switched TUI
    }

    @Test(arguments: AgentProgram.allCases)
    func overAgeSessionStopsBeingTrackedOnlyWhileAnAgentProgramRuns(_ program: AgentProgram) async throws {
        // A running agent program is the gate of over-age eviction (design/agents/opencode.md "Discovery"): with none a session past
        // the window stays tracked, with one it is dropped, and nothing reaches the reduction layer either way
        // (design/perception.md "Display formula").
        let world = try await OpenCodeReadLayerWorld.make(
            now: Self.now,
            sessions: [(id: "ses-a", idleMSAgo: 10_000, archived: false)],
            viewers: program == .terminalUI ? [Self.parkedTUI] : [],
            desktopAppRunning: program == .desktopApp
        )
        defer { Task { await world.teardown() } }
        _ = await world.drainBatches()
        await world.refresh()
        _ = await world.drainBatches()
        #expect(await world.ingress.trackedSessionIDs() == ["ses-a"])

        func setProgram(running: Bool) throws {
            switch program {
            case .terminalUI: try world.setViewer(running ? Self.parkedTUI : nil)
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
