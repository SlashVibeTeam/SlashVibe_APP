import Foundation
import SlashVibeDeviceProtocols
import Testing
import SlashVibeDomain
@testable import SlashVibeInfrastructure

/// ClaudeTranscriptParser single-line parsing: human turn / tool result distinction, sidechain skipping, meta collection.
/// Line structures come from real captures (`~/.claude/projects` transcript, fields trimmed).
@Suite struct ClaudeTranscriptParserTests {

    private let sessionID = SessionID(product: .claudeCode, productSessionID: "sess-1")
    private let observedAt = Date(timeIntervalSince1970: 1_783_000_000)

    @Test
    func humanUserLineStartsTurnWithPromptIDAsTurnKey() {
        let line = """
        {"parentUuid":"a1","isSidechain":false,"promptId":"c1fa70b0-89f0","type":"user",\
        "message":{"content":"fix the login flow"},"timestamp":"2026-07-31T08:28:54.487Z",\
        "origin":{"kind":"human"},"promptSource":"typed","cwd":"/tmp/proj"}
        """
        let output = ClaudeTranscriptParser.parse(line: line, sessionID: sessionID, observedAt: observedAt)
        #expect(output.observations.count == 1)
        guard case .turn(let turnKey, nil, .started(let start))? = output.observations.first?.payload else {
            Issue.record("expected turn started, got \(String(describing: output.observations.first?.payload))")
            return
        }
        #expect(turnKey == "c1fa70b0-89f0")
        #expect(start.taskPrompt == "fix the login flow")
        #expect(output.cwdUpdate == "/tmp/proj")
    }

    @Test
    func toolResultLineWithoutPromptIDIsIgnored() {
        // Tool-result lines go through type:user; the degraded form missing promptId likewise does not build a turn.
        let line = """
        {"type":"user","message":{"content":[{"tool_use_id":"t1","type":"tool_result","content":"ok"}]},\
        "timestamp":"2026-07-31T08:29:00.000Z","cwd":"/tmp/proj"}
        """
        let output = ClaudeTranscriptParser.parse(line: line, sessionID: sessionID, observedAt: observedAt)
        #expect(output.observations.isEmpty)
    }

    @Test
    func toolResultLineWithSharedPromptIDEndsToolWithoutStartingDuplicateTurn() {
        // Real capture shape: the tool-result line carries the same promptId as its human turn and has no origin.
        // It ends the corresponding tool but must not be misjudged as a duplicate turn started.
        let line = """
        {"parentUuid":"a1","isSidechain":false,"promptId":"c1fa70b0-89f0","type":"user",\
        "message":{"content":[{"tool_use_id":"t1","type":"tool_result","content":"ok"}]},\
        "timestamp":"2026-07-31T08:29:00.000Z","cwd":"/tmp/proj"}
        """
        let output = ClaudeTranscriptParser.parse(line: line, sessionID: sessionID, observedAt: observedAt)
        #expect(output.observations.count == 1)
        guard case .activity("c1fa70b0-89f0", .tool(let tool))? = output.observations.first?.payload else {
            Issue.record("expected tool terminal observation")
            return
        }
        #expect(tool.activityKey == "t1")
        #expect(tool.update == .ended)
    }

    @Test
    func sidechainTurnIsSkipped() {
        // Sub-agent lines are embedded in the same file; v1 does not expand them.
        let line = """
        {"type":"user","isSidechain":true,"promptId":"p2",\
        "message":{"content":"subagent prompt"},"origin":{"kind":"human"},\
        "timestamp":"2026-07-31T08:30:00.000Z","cwd":"/tmp/proj"}
        """
        let output = ClaudeTranscriptParser.parse(line: line, sessionID: sessionID, observedAt: observedAt)
        #expect(output.observations.isEmpty)
    }

    // MARK: - Turn terminal states (transcript self-sufficient: end_turn / interrupt line)

    @Test
    func endTurnAssistantLineCompletesTurnWithReplyText() {
        // Completion signal: `message.stop_reason == "end_turn"` → `.completed`, turnKey uses
        // currentTurnKey (assistant lines do not carry promptId). The text takes the first text block of that line.
        let line = """
        {"parentUuid":"a2","isSidechain":false,"type":"assistant","message":{"role":"assistant",\
        "content":[{"type":"text","text":"done - fixed the login flow"}],"stop_reason":"end_turn",\
        "stop_sequence":null},"timestamp":"2026-07-31T08:29:30.000Z","cwd":"/tmp/proj"}
        """
        let output = ClaudeTranscriptParser.parse(
            line: line, sessionID: sessionID, observedAt: observedAt,
            currentTurnKey: "c1fa70b0-89f0")
        #expect(output.observations.count == 1)
        guard case .turn("c1fa70b0-89f0", nil, .completed(let completion))? =
            output.observations.first?.payload else {
            Issue.record("expected turn completed, got \(String(describing: output.observations.first?.payload))")
            return
        }
        #expect(completion.text == "done - fixed the login flow")
    }

    @Test
    func interruptLineAbortsCurrentTurn() {
        // Esc interrupt: a fixed-text user line (promptId = the interrupted turn) → `.aborted(currentTurnKey)`,
        // does not build a new turn — isomorphic to Codex `turn_aborted`.
        let line = """
        {"parentUuid":"a3","isSidechain":false,"promptId":"c1fa70b0-89f0","type":"user",\
        "message":{"content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]},\
        "timestamp":"2026-07-31T08:29:40.000Z","cwd":"/tmp/proj"}
        """
        let output = ClaudeTranscriptParser.parse(
            line: line, sessionID: sessionID, observedAt: observedAt,
            currentTurnKey: "c1fa70b0-89f0")
        #expect(output.observations.count == 1)
        guard case .turn("c1fa70b0-89f0", nil, .aborted)? = output.observations.first?.payload else {
            Issue.record("expected turn aborted, got \(String(describing: output.observations.first?.payload))")
            return
        }
    }

    @Test
    func fractionalSecondTimestampParsesToLineTimestamp() {
        // Real transcript timestamps carry milliseconds (fixture evidence). ISO8601DateFormatter
        // does not parse fractional seconds by default — it once silently degraded occurredAt to observedAt
        // (the poll tick time), polluting the occurredAt baseline of ObservationPriority.
        let line = """
        {"type":"user","promptId":"turn-ts","message":{"content":"hi"},\
        "origin":{"kind":"human"},"timestamp":"2026-07-31T08:28:54.487Z","cwd":"/tmp/proj"}
        """
        let output = ClaudeTranscriptParser.parse(line: line, sessionID: sessionID, observedAt: observedAt)
        let expected = Date(timeIntervalSince1970: 1_785_486_534.487)
        guard let observation = output.observations.first else {
            Issue.record("expected turn started observation")
            return
        }
        #expect(abs(observation.occurredAt.timeIntervalSince(expected)) < 0.001)
    }
}
