import Foundation
import SlashVibeDeviceProtocols
import Testing
import SlashVibeDomain
import SlashVibeApplication
@testable import SlashVibeInfrastructure

/// Claude Code and the desktop app put their own context (reminders, side-session events, artifact markers, command
/// bookkeeping) into the user message. A device card names an untitled session after its prompt, so the context must not
/// reach the prompt. The message shapes follow transcript lines of Claude Code 2.1.x and Claude Desktop; the texts are made up.
@Suite struct ClaudeInjectedPromptContextTests {

    private let sessionID = SessionID(product: .claudeCode, productSessionID: "injected-context")
    private let now = Date(timeIntervalSince1970: 1_783_000_000)

    // MARK: - What the device card shows

    @Test
    func reminderBlockAheadOfTheTypedTextIsNotTheUntitledCardsTitle() throws {
        // Desktop shape: the injected context and the typed text are separate text blocks, context first.
        let line = """
        {"type":"user","promptId":"p1","origin":{"kind":"human"},"timestamp":"2026-12-21T08:00:00.000Z",\
        "message":{"content":[\
        {"type":"text","text":"<system-reminder>\\nThe session folder is /tmp/x.\\n</system-reminder>"},\
        {"type":"text","text":"Rename the export button\\nand keep its icon"}]}}
        """
        let card = try card(after: ClaudeTranscriptParser.parse(line: line, sessionID: sessionID, observedAt: now).observations)
        #expect(card.title == "Rename the export button\nand keep its icon")
        #expect(card.promptText == "Rename the export button\nand keep its icon")
    }

    @Test
    func artifactMarkerAheadOfAHookPromptIsNotTheUntitledCardsTitle() throws {
        let card = try card(after: hookObservations(prompt: "<artifact-content-authored-by-others/>\nPlease shorten the second paragraph."))
        #expect(card.title == "Please shorten the second paragraph.")
        #expect(card.promptText == "Please shorten the second paragraph.")
    }

    @Test
    func promptMadeOnlyOfHarnessContextShowsTheGenericTitleAndNoPrompt() throws {
        let line = """
        {"type":"user","promptId":"p1","timestamp":"2026-12-21T08:00:00.000Z","message":{"content":\
        "<system-reminder>\\nA note.\\n</system-reminder>\\n<side-sessions-event>\\nA session ended.\\n</side-sessions-event>"}}
        """
        let card = try card(after: ClaudeTranscriptParser.parse(line: line, sessionID: sessionID, observedAt: now).observations)
        #expect(card.title == "Claude task")
        #expect(card.promptText.isEmpty)
    }

    @Test
    func backgroundTaskNoticeInAHookPromptIsNotShownOnTheCard() throws {
        // Claude Code sends the prompt hook for the notice of a finished background task too.
        let card = try card(after: hookObservations(
            prompt: "<task-notification>\n<task-id>t1</task-id>\n<status>completed</status>\n</task-notification>"))
        #expect(card.title == "Claude task")
        #expect(card.promptText.isEmpty)
    }

    @Test
    func longInjectedContextDoesNotPushTheTypedTextPastThePromptCap() throws {
        let reminder = String(repeating: "context ", count: 400)
        let line = """
        {"type":"user","promptId":"p1","origin":{"kind":"human"},"timestamp":"2026-12-21T08:00:00.000Z",\
        "message":{"content":[{"type":"text","text":"<system-reminder>\(reminder)</system-reminder>"},\
        {"type":"text","text":"Ship the fix"}]}}
        """
        let card = try card(after: ClaudeTranscriptParser.parse(line: line, sessionID: sessionID, observedAt: now).observations)
        #expect(card.promptText == "Ship the fix")
    }

    // MARK: - The intake rule

    @Test(arguments: [
        ("<pasted_content id=\"a1\">\nline one\nline two\n</pasted_content id=\"a1\">\nWhat does this mean?",
         "line one\nline two\n\nWhat does this mean?"),
        ("<command-name>/review</command-name>\n<command-message>review</command-message>\n<command-args>the diff</command-args>",
         "/review\n\nthe diff"),
        ("<!-- reply to an earlier answer -->\nYes, go ahead.", "Yes, go ahead."),
        ("<artifact-view-context artifact=\"x\">\nviewing\n</artifact-view-context>\nFix the header", "Fix the header"),
        ("Compare <div> and <span> here", "Compare <div> and <span> here"),
        ("<system-reminder> left open\nKeep this", "left open\nKeep this"),
        ("Why does <system-reminder> show up?\n\n<system-reminder>\nctx\n</system-reminder>", "Why does <system-reminder> show up?"),
        ("Put it between <system-reminder> and </system-reminder>", "Put it between <system-reminder> and </system-reminder>"),
        ("<bash-input>ls</bash-input><bash-stdout>a</bash-stdout><bash-stderr></bash-stderr>", "ls"),
        ("<agent-message from=\"general-purpose\">\nThe build is green.\n</agent-message>", "The build is green."),
        ("Another Claude session sent a message:\n<cross-session-message>\nDone.\n</cross-session-message>\n\nA note.", "Done."),
        ("a\n\n\n\nb\n\n    code()", "a\n\n\n\nb\n\n    code()"),
    ])
    func userTypedTextSurvivesAndInjectedTagsDoNot(raw: String, expected: String) {
        #expect(ClaudeUserPromptText.userText(from: raw) == expected)
    }

    // MARK: - Helpers

    private func hookObservations(prompt: String) throws -> [AgentObservation] {
        try ClaudeObservationAdapter.observations(
            frameID: "frame",
            payload: JSONSerialization.data(withJSONObject: [
                "hook_event_name": "UserPromptSubmit", "session_id": sessionID.productSessionID,
                "prompt_id": "p1", "prompt": prompt,
            ]),
            context: JSONDecoder().decode(
                HookInvocationContext.self, from: Data("{\"captured_at\":\"2026-12-21T08:00:00Z\"}".utf8)),
            deliveryMode: .fireAndForget, observedAt: now
        ).get()
    }

    /// Reduce the observations, mark the session present, and project its device card.
    private func card(after observations: [AgentObservation]) throws -> TaskCardSnapshot {
        var registry = AgentPresenceIndex()
        for observation in observations {
            registry = AgentObservationReducer.reduce(observation, in: registry).registry
        }
        registry = LivenessReducer.reduce(
            SessionLivenessEvent(
                sessionID: sessionID,
                liveness: .alive(AgentProcessIdentity(pid: 4242, launchTime: nil, kind: .guiApp), reliability: .authoritative),
                checkedAt: now),
            in: registry).registry
        let board = AgentTaskBoardProjection()
            .makeTaskBoard(from: AgentMonitorSnapshot(presences: registry.allPresences), generatedAt: now)
        return try #require(board.cards.first)
    }
}
