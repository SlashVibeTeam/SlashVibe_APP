import Foundation
@testable import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
@testable import SlashVibeInfrastructure
import Testing

/// A Claude Desktop `AskUserQuestion` reaches the Screen as a question the user answers there (design/agents/claude.md
/// "User actions": a question is `writeBack`), also in a conversation the desktop app rewound into a new CLI session
/// (design/agents/claude.md "Follow").
///
/// Entry: the transcript as the desktop app writes it, read by the ingress, and the hook frames Claude sends, through the
/// adapter and the binder as the bridge ingress runs them. Exit: the card interaction the device is sent.
@Suite struct ClaudeDesktopQuestionOnScreenTests {

    private static let now = Date(timeIntervalSince1970: 1_783_000_000)
    private static let sessionKey = "bbbb2222-2222-2222-2222-222222222222"
    private static let sessionID = SessionID(product: .claudeCode, productSessionID: sessionKey)
    /// The prompt id of the turn that asks.
    private static let askingTurn = "prompt-new"
    /// The turn the copied history belonged to before the rewind.
    private static let copiedTurn = "prompt-old"

    enum Row: String, CaseIterable, Sendable {
        /// A conversation that was not rewound.
        case notRewound
        /// The desktop app rewound the conversation: the new transcript opens with the earlier turn copied in under the
        /// asking turn's prompt id, and the ingress reads it before the new prompt line is written.
        case rewoundTranscriptReadFirst
        /// The same, with the hook's turn start arriving before the ingress reads the copied history.
        case rewoundHookTurnStartFirst

        var isRewound: Bool { self != .notRewound }
    }

    @Test(.bug(id: "claude-rewind-copied-turn-completes-new-turn", "Questions after a desktop rewind never reached the Screen"),
          arguments: Row.allCases)
    func desktopQuestionIsAnsweredOnTheScreen(row: Row) async throws {
        let initialLines = row.isRewound
            ? Self.copiedHistory()
            : [Self.humanLine(promptID: Self.askingTurn, turnPromptID: Self.askingTurn, offset: -60)]
        let world = try await ClaudeReadLayerWorld.make(registryLivePIDs: { [6001] }, clock: { Self.now }) { dirs in
            _ = try ClaudeReadLayerWorld.writeTranscript(
                dirs: dirs, name: Self.sessionKey, lines: initialLines, modifiedAt: Self.now.addingTimeInterval(-60))
            try ClaudeReadLayerWorld.writeRegistryEntry(
                dirs: dirs, pid: 6001, sessionID: Self.sessionKey, entrypoint: "claude-desktop",
                startedAt: Self.now.addingTimeInterval(-70))
        }
        defer { Task { await world.teardown() } }

        var binder = HookToolPermissionBinder()
        var observations: [AgentObservation] = []
        let hookTurnStart = try Self.hook(&binder, Self.payload("UserPromptSubmit", extra: #""prompt":"go""#), offset: -59)
        if row == .rewoundHookTurnStartFirst { observations += hookTurnStart }

        observations += await world.flatBatches()   // discovery
        world.tickTails()                            // replay from the last turn start
        observations += await world.flatBatches()

        if row != .rewoundHookTurnStartFirst { observations += hookTurnStart }
        if row.isRewound {
            // The desktop app writes the new prompt line once the CLI takes the queued message.
            try Self.append(Self.humanLine(promptID: Self.askingTurn, turnPromptID: Self.askingTurn, offset: -58),
                            to: world)
            world.tickTails()
            observations += await world.flatBatches()
        }

        observations += try Self.hook(&binder, Self.payload(
            "PreToolUse", extra: #""tool_name":"AskUserQuestion","tool_use_id":"toolu_ask","tool_input":\#(Self.questionInput)"#),
            offset: -50)
        observations += try Self.hook(&binder, Self.payload(
            "PermissionRequest", extra: #""tool_name":"AskUserQuestion","tool_input":\#(Self.questionInput)"#),
            offset: -50, blocking: true)

        let presence = try #require(Self.reduce(observations).allPresences[Self.sessionID])
        let interaction = try #require(AgentTaskBoardProjection.interaction(for: presence, questionProgress: nil))
        #expect(interaction.kind == .waiting, "the Screen offers the question's options, not Open on Mac")
        #expect(interaction.options.filter { $0.kind == .normal }.count >= 2)
    }

    // MARK: - Reduction

    private static func reduce(_ observations: [AgentObservation]) -> AgentPresenceIndex {
        var registry = AgentPresenceIndex()
        for observation in observations {
            registry = AgentObservationReducer.reduce(observation, in: registry).registry
        }
        return LivenessReducer.reduce(
            SessionLivenessEvent(
                sessionID: sessionID,
                liveness: .alive(AgentProcessIdentity(pid: 6001, launchTime: nil, kind: .guiApp), reliability: .authoritative),
                checkedAt: now),
            in: registry).registry
    }

    // MARK: - Hook frames

    private static func hook(
        _ binder: inout HookToolPermissionBinder,
        _ payload: String,
        offset: TimeInterval,
        blocking: Bool = false
    ) throws -> [AgentObservation] {
        let capturedAt = now.addingTimeInterval(offset)
        let context = HookInvocationContext(
            bundleIdentifier: "com.anthropic.claudefordesktop", capturedAt: capturedAt, cwd: "/tmp/proj",
            parentPid: 6001, termProgram: nil, termSessionId: nil, tmuxPane: nil, tty: nil)
        let result = ClaudeObservationAdapter.observations(
            frameID: UUID().uuidString, payload: Data(payload.utf8), context: context,
            deliveryMode: blocking ? .blocking : .fireAndForget, observedAt: capturedAt)
        return binder.apply(try result.get())
    }

    private static func payload(_ event: String, extra: String) -> String {
        #"{"session_id":"\#(sessionKey)","cwd":"/tmp/proj","prompt_id":"\#(askingTurn)","permission_mode":"auto","hook_event_name":"\#(event)",\#(extra)}"#
    }

    private static let questionInput = #"{"questions":[{"question":"Which one?","header":"Pick","options":[{"label":"First"},{"label":"Second"}],"multiSelect":false}]}"#

    // MARK: - Transcript lines

    /// The earlier turn as a rewind copies it: every line keeps its own time, and the human line and the tool result carry
    /// the asking turn's prompt id; the human line keeps its own turn in `turnPromptId`.
    private static func copiedHistory() -> [String] {
        let answered = #"{"questions":[{"question":"Earlier?","options":[{"label":"A"},{"label":"B"}],"multiSelect":false}]}"#
        return [
            humanLine(promptID: askingTurn, turnPromptID: copiedTurn, offset: -300),
            #"{"type":"assistant","uuid":"copied-a1","isSidechain":false,"message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_earlier","name":"AskUserQuestion","input":\#(answered)}],"stop_reason":"tool_use"},"timestamp":"\#(timestamp(-290))","cwd":"/tmp/proj"}"#,
            #"{"type":"user","promptId":"\#(askingTurn)","isSidechain":false,"message":{"content":[{"type":"tool_result","tool_use_id":"toolu_earlier","content":"answered"}]},"toolUseResult":{"questions":[],"answers":{"Earlier?":"A"}},"timestamp":"\#(timestamp(-280))","cwd":"/tmp/proj"}"#,
            #"{"type":"assistant","uuid":"copied-a2","isSidechain":false,"message":{"role":"assistant","content":[{"type":"text","text":"Noted."}],"stop_reason":"end_turn"},"timestamp":"\#(timestamp(-270))","cwd":"/tmp/proj"}"#,
        ]
    }

    private static func humanLine(promptID: String, turnPromptID: String, offset: TimeInterval) -> String {
        #"{"type":"user","promptId":"\#(promptID)","turnPromptId":"\#(turnPromptID)","isSidechain":false,"origin":{"kind":"human"},"message":{"role":"user","content":[{"type":"text","text":"Ask me"}]},"timestamp":"\#(timestamp(offset))","cwd":"/tmp/proj"}"#
    }

    private static func append(_ line: String, to world: ClaudeReadLayerWorld) throws {
        let url = ClaudeReadLayerWorld.transcriptURL(dirs: world.dirs, name: sessionKey)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
    }

    private static func timestamp(_ offset: TimeInterval) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: now.addingTimeInterval(offset))
    }
}
