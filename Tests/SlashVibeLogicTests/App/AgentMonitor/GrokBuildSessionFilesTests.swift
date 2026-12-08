import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

/// How SlashVibe reads Grok Build's session files (design/agents/grok-build.md "Resources", "Record reading"): what it takes from
/// each, and that a shape it does not know is reported, never read as "no sessions" (design/read-layer.md "Drift Contract for
/// Private-Contract Resources").
@Suite struct GrokBuildSessionFilesTests {

    private static let openedAt = Date(timeIntervalSince1970: 1_794_992_400)

    // MARK: - Registry

    /// An entry left by a crash (its process exited) and an entry whose pid was reused are not held.
    @Test
    func aSessionIsHeldOnlyByALiveProcessThatStartedBeforeItOpened() {
        let entry = GrokBuildActiveSession(sessionID: "s", pid: 7, cwd: nil, openedAt: Self.openedAt)
        #expect(entry.holder { _ in .alive(Self.openedAt.addingTimeInterval(-60)) }
                == .held(launchTime: Self.openedAt.addingTimeInterval(-60)))
        #expect(entry.holder { _ in .alive(Self.openedAt.addingTimeInterval(600)) } == .notHeld)
        #expect(entry.holder { _ in .gone } == .notHeld)
        #expect(entry.holder { _ in .unknown } == .unknown)
    }

    /// The required fields are `session_id` and `pid`; without them, or with another structure, the registry is unreadable rather
    /// than empty.
    @Test
    func registryReadsNanosecondTimesAndRejectsUnknownShapes() throws {
        let parsed = try GrokBuildActiveSessionsReader.parse(Data(#"""
            [{"session_id":"a","pid":12,"opened_at":"2026-11-18T09:00:00.123456789Z"},{"session_id":"b","pid":13}]
            """#.utf8))
        #expect(parsed.map(\.sessionID) == ["a", "b"])
        let openedAt = try #require(parsed[0].openedAt)
        #expect(abs(openedAt.timeIntervalSince1970 - 1_794_992_400.123) < 0.001)
        #expect(parsed[1].openedAt == nil && parsed[1].cwd == nil)
        #expect(try GrokBuildActiveSessionsReader.parse(Data()).isEmpty)
        #expect(throws: GrokBuildFormatError.self) {
            try GrokBuildActiveSessionsReader.parse(Data(#"{"sessions":[]}"#.utf8))
        }
        #expect(throws: GrokBuildFormatError.self) {
            try GrokBuildActiveSessionsReader.parse(Data(#"[{"sessionId":"a","pid":1}]"#.utf8))
        }
    }

    // MARK: - Session files

    @Test
    func cardTitlePrefersTheGeneratedTitleAndSubagentSessionsStayHidden() throws {
        let summary = try GrokBuildSessionStore.parseSummary(Data(#"""
            {"info":{"id":"s","cwd":"/w"},"session_summary":"raw","generated_title":"Nice","last_active_at":"2026-11-18T09:00:00Z"}
            """#.utf8))
        #expect(summary.title == "Nice" && summary.cwd == "/w" && !summary.isHidden)
        let subagent = try GrokBuildSessionStore.parseSummary(Data(#"{"info":{"id":"s"},"session_kind":"subagent_fork"}"#.utf8))
        #expect(subagent.isHidden)
        let shown = try GrokBuildSessionStore.parseSummary(Data(#"{"info":{"id":"s"},"session_kind":"subagent","hidden":false}"#.utf8))
        #expect(!shown.isHidden)
        #expect(throws: GrokBuildFormatError.self) {
            try GrokBuildSessionStore.parseSummary(Data(#"{"id":"s"}"#.utf8))
        }
    }

    /// A torn line (a non-atomic append) is skipped; a JSON line without `update.sessionUpdate` is a format mismatch.
    @Test
    func updateLinesSkipTornLinesAndRejectUnknownEnvelopes() throws {
        #expect(try GrokBuildUpdatesParser.parse(#"{"timestamp":1,"method":"session/upd"#) == nil)
        #expect(throws: GrokBuildFormatError.self) {
            try GrokBuildUpdatesParser.parse(#"{"method":"session/update","params":{"sessionId":"s","update":{}}}"#)
        }
        let legacy = try #require(try GrokBuildUpdatesParser.parse(
            #"{"sessionId":"s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}}"#))
        #expect(legacy.kind == .agentMessage(text: "hi") && legacy.promptID == nil)
    }

    /// A cwd whose encoding is longer than 255 bytes lives in a hashed group directory, which is found by the session id.
    @Test
    func aSessionUnderALongCwdIsFoundInItsGroupDirectory() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("grok-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let session = "0199f0a1-7c2e-7000-8000-00000000a001"
        let group = home.appendingPathComponent("sessions/workspace-0123456789abcdef/\(session)")
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
        try Data(#"{"info":{"id":"x"}}"#.utf8).write(to: group.appendingPathComponent("summary.json"))
        let long = "/" + String(repeating: "\u{6DF1}", count: 40)
        #expect(GrokBuildSessionStore.sessionDirectory(home: home, sessionID: session, cwd: long)?.lastPathComponent == session)
    }
}
