import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain
@testable import SlashVibeInfrastructure

/// Claude's entry in `IngressWorlds`: `ClaudeReadLayerWorld` in registry-held CLI mode, where an agent program is a live `claude`
/// process or the desktop app (design/agents/claude.md "Discovery").
struct ClaudeIngressWorld: IngressWorld, LeftSessionWorld {
    let world: ClaudeReadLayerWorld
    let agentProgramRunning: MutableFlag
    /// The Claude desktop app, the writer of the session list a rewind changes. It is closed until a rewind opens it.
    private let appRunning: MutableAppRunning

    /// The processes that hold the two sessions; each has one registry entry.
    private static let firstSessionPID: Int32 = 6001
    private static let secondSessionPID: Int32 = 6002
    /// The desktop app's list entry of the conversation the two sessions belong to.
    private static let conversationID = "gate-conversation"

    static func make() async throws -> ClaudeIngressWorld {
        let agentProgramRunning = MutableFlag(false)
        let appRunning = MutableAppRunning(false)
        let world = try await ClaudeReadLayerWorld.make(
            livePIDs: { agentProgramRunning.isSet ? [ClaudeIngressWorld.firstSessionPID] : [] },
            appRunning: appRunning,
            registryLivePIDs: { [ClaudeIngressWorld.firstSessionPID, ClaudeIngressWorld.secondSessionPID] },
            clock: { IngressWorlds.now }
        ) { dirs in
            try writeSession(dirs: dirs, name: IngressWorlds.firstSessionID, pid: firstSessionPID)
        }
        return ClaudeIngressWorld(world: world, agentProgramRunning: agentProgramRunning, appRunning: appRunning)
    }

    func setAgentProgramRunning(_ running: Bool) async {
        agentProgramRunning.isSet = running
        world.nextProbeRound()
    }

    func addSecondSession() async throws {
        try Self.writeSession(dirs: world.dirs, name: IngressWorlds.secondSessionID, pid: Self.secondSessionPID)
    }

    /// A rewind in the running desktop app: the conversation continues in a new CLI session, the CLI process of the session it left
    /// has exited and taken its registry entry with it, and the conversation's list file names the new session and lists the old one
    /// in `priorCliSessionIds` (design/agents/claude.md "Discovery").
    func declareFirstSessionLeft() async throws {
        appRunning.running = true
        world.nextProbeRound()
        try FileManager.default.removeItem(
            at: world.dirs.sessionsDir.appendingPathComponent("\(Self.firstSessionPID).json"))
        try ClaudeReadLayerWorld.writeGuiEntry(
            dirs: world.dirs,
            cliSessionID: IngressWorlds.secondSessionID,
            guiSessionID: Self.conversationID,
            priorCliSessionIDs: [IngressWorlds.firstSessionID]
        )
    }

    func reconcile() async {
        await world.reconcileSources()
    }

    func drainBatches() async -> [[AgentObservation]] {
        await world.drainBatches()
    }

    func trackedSessionIDs() async -> Set<String> {
        Set(await world.ingress.mappedRolloutFiles().keys.map(\.productSessionID))
    }

    func teardown() async {
        await world.teardown()
    }

    /// A held CLI session: a transcript with one human turn an hour ago, and the registry entry of the process holding it.
    private static func writeSession(dirs: ClaudeReadLayerFixtureDirs, name: String, pid: Int32) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line = """
        {"type":"user","promptId":"turn-1","message":{"content":"hello"},"origin":{"kind":"human"},\
        "timestamp":"\(formatter.string(from: IngressWorlds.now.addingTimeInterval(-3_600)))","cwd":"/tmp/proj"}
        """
        _ = try ClaudeReadLayerWorld.writeTranscript(
            dirs: dirs,
            name: name,
            lines: [line],
            modifiedAt: IngressWorlds.now.addingTimeInterval(-3_600))
        try ClaudeReadLayerWorld.writeRegistryEntry(
            dirs: dirs,
            pid: pid,
            sessionID: name,
            startedAt: IngressWorlds.now.addingTimeInterval(-3_600),
            updatedAt: IngressWorlds.now.addingTimeInterval(-3_600))
    }
}
