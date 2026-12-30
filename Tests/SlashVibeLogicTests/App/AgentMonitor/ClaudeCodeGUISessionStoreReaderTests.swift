import Foundation
import Testing
import SlashVibeDomain
@testable import SlashVibeInfrastructure

/// `ClaudeCodeGUISessionStoreReader`: defensive reading of the Claude desktop app GUI Code list
/// (`claude-code-sessions/<account>/<org>/local_*.json`).
/// Real-shape field names: `cliSessionId` (transcript file name stem),
/// `sessionId` (local id), `title`, `cwd`, `isArchived`.
@Suite struct ClaudeCodeGUISessionStoreReaderTests {

    @Test
    func parsesRealShapedEntriesAcrossTwoLevels() throws {
        let root = try makeStoreDir()
        // Two levels of subdirectories (account/org) each hold one real-shape file + one non-local_ file.
        try writeEntry(
            root: root, account: "a8da4913", org: "00000000-0000-4000-8000-000000000001",
            name: "local_4634a63e.json",
            fields: [
                "sessionId": "local_4634a63e-4c1b-478a-8124-f01628748dad",
                "cliSessionId": "538a40a7-91a3-417a-9520-9c73070437b1",
                "title": "New code area",
                "titleSource": "auto",
                "cwd": "/Users/user/Projects/co-co-tool-master",
                "completedTurns": 1,
                "isArchived": false,
            ])
        try writeEntry(
            root: root, account: "a8da4913", org: "00000000-0000-4000-8000-000000000001",
            name: "local_c5751613.json",
            fields: [
                "sessionId": "local_c5751613-c392-4740-afcc-3bd220062f3b",
                "cliSessionId": "d4393289-c46a-43b2-80ca-2aeb2f75ae15",
                "title": "Session greeting",
                "cwd": "/p",
                "isArchived": false,
            ])

        let snapshot = ClaudeCodeGUISessionStoreReader(directoryURL: root).readSessions()

        #expect(snapshot.value?.count == 2)
        let first = snapshot.value?.first { $0.cliSessionID == "538a40a7-91a3-417a-9520-9c73070437b1" }
        #expect(first?.title == "New code area")
        #expect(first?.cwd == "/Users/user/Projects/co-co-tool-master")
        #expect(first?.sessionID == "local_4634a63e-4c1b-478a-8124-f01628748dad")
        #expect(first?.isArchived == false)
    }

    @Test
    func archivedSessionsAreExcluded() throws {
        let root = try makeStoreDir()
        try writeEntry(
            root: root, account: "a", org: "o",
            name: "local_active.json",
            fields: ["cliSessionId": "active-session", "title": "a", "isArchived": false])
        try writeEntry(
            root: root, account: "a", org: "o",
            name: "local_archived.json",
            fields: ["cliSessionId": "archived-session", "title": "b", "isArchived": true])

        let snapshot = ClaudeCodeGUISessionStoreReader(directoryURL: root).readSessions()

        #expect(snapshot.value?.map(\.cliSessionID) == ["active-session"])
    }

    @Test
    func missingDirectoryIsReportedMissing() {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("sv-no-such-gui-\(UUID().uuidString.prefix(6))", isDirectory: true)

        #expect(ClaudeCodeGUISessionStoreReader(directoryURL: root).readSessions() == .missing)
    }

    @Test
    func unreadableDirectoryIsReportedUnreadable() throws {
        let root = try makeStoreDir()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }

        guard case .unreadable(let reason) = ClaudeCodeGUISessionStoreReader(directoryURL: root).readSessions() else {
            Issue.record("a list directory that is there and cannot be listed is unreadable")
            return
        }
        #expect(reason.contains("directory not listed"))
    }

    @Test
    func malformedAndNonLocalFilesAreSkipped() throws {
        let root = try makeStoreDir()
        let orgDir = root.appendingPathComponent("a", isDirectory: true).appendingPathComponent("o", isDirectory: true)
        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        // Non-local_ prefix: ignored (CoWork list files also have the local_ prefix but live in the
        // local-agent-mode-sessions/ sandbox, and this reader's root is pinned not to cover it — path
        // isolation is the CoWork exclusion.
        try Data("{}".utf8).write(to: orgDir.appendingPathComponent("session_other.json"))
        // Garbage JSON: a single parse failure drops only that entry.
        try Data("not json".utf8).write(to: orgDir.appendingPathComponent("local_bad.json"))
        // Missing attribution key cliSessionId: a junk entry.
        try writeEntry(
            root: root, account: "a", org: "o",
            name: "local_nokey.json",
            fields: ["title": "no cliSessionId"])

        let snapshot = ClaudeCodeGUISessionStoreReader(directoryURL: root).readSessions()

        // Garbage JSON and a junk entry are dropped one by one; the read itself succeeded.
        #expect(snapshot == .read([]))
    }

    @Test
    func emptyStoreDirectoryIsRead() throws {
        let root = try makeStoreDir()
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("a", isDirectory: true).appendingPathComponent("o", isDirectory: true),
            withIntermediateDirectories: true)

        #expect(ClaudeCodeGUISessionStoreReader(directoryURL: root).readSessions() == .read([]))
    }

    /// Desktop's `postTurnSummary` against the entry's own turn fields: only a blocked summary of the latest assistant
    /// line, with no turn open, in a conversation not archived, is a reply wait; a summary the reader does not know, or
    /// a blocked one whose turn fields cannot be compared, is drift, never a wait. The conversation counts as opened on the Mac
    /// only when the user navigated into it after the turn ended.
    enum SummaryRow: String, CaseIterable, Sendable {
        case blockedCurrent
        case blockedSummaryOfAnEarlierLine
        case blockedWhileATurnIsOpen
        case blockedForAnotherCliSession
        case completed
        case reviewReady
        case unknownCategory
        case summaryNotAnObject
        case blockedWithoutAsk
        case blockedWithoutLastAssistantUuid
        case blockedWithNullTurnOpenAt
        case blockedWithTurnOpenAtOfAnotherType
        case blockedInAnArchivedConversation
        case blockedOpenedAfterTheTurnEnded
        case blockedOpenedBeforeTheTurnEnded
        case blockedOpenedWithoutATurnEdge
        case absent

        var fields: [String: Any] {
            var fields: [String: Any] = [
                "cliSessionId": "cli-1",
                "lastAssistantUuid": "line-2",
                "lastAssistantCliSessionId": "cli-1",
            ]
            func summary(_ category: String, ask: String = "", line: String = "line-2") -> [String: Any] {
                ["status_category": category, "needs_action": ask, "status_detail": "", "summarizes_uuid": line]
            }
            switch self {
            case .blockedCurrent:
                fields["postTurnSummary"] = summary("blocked", ask: "Choose a database to continue.")
            case .blockedSummaryOfAnEarlierLine:
                fields["postTurnSummary"] = summary("blocked", ask: "Choose a database to continue.", line: "line-1")
            case .blockedWhileATurnIsOpen:
                fields["postTurnSummary"] = summary("blocked", ask: "Choose a database to continue.")
                fields["turnOpenAt"] = 1_783_000_000_000.0
            case .blockedForAnotherCliSession:
                fields["postTurnSummary"] = summary("blocked", ask: "Choose a database to continue.")
                fields["lastAssistantCliSessionId"] = "cli-0"
            case .completed:
                fields["postTurnSummary"] = summary("completed")
            case .reviewReady:
                fields["postTurnSummary"] = summary("review_ready")
            case .unknownCategory:
                fields["postTurnSummary"] = summary("on_hold", ask: "Choose a database to continue.")
            case .summaryNotAnObject:
                fields["postTurnSummary"] = "blocked"
            case .blockedWithoutAsk:
                fields["postTurnSummary"] = summary("blocked")
            case .blockedWithoutLastAssistantUuid:
                fields["postTurnSummary"] = summary("blocked", ask: "Choose a database to continue.")
                fields["lastAssistantUuid"] = nil
            case .blockedWithNullTurnOpenAt:
                fields["postTurnSummary"] = summary("blocked", ask: "Choose a database to continue.")
                fields["turnOpenAt"] = NSNull()
            case .blockedWithTurnOpenAtOfAnotherType:
                fields["postTurnSummary"] = summary("blocked", ask: "Choose a database to continue.")
                fields["turnOpenAt"] = "1783000000000"
            case .blockedInAnArchivedConversation:
                fields["postTurnSummary"] = summary("blocked", ask: "Choose a database to continue.")
                fields["isArchived"] = true
            case .blockedOpenedAfterTheTurnEnded:
                fields["postTurnSummary"] = summary("blocked", ask: "Choose a database to continue.")
                fields["lastTurnEdgeAt"] = 1_783_000_000_000.0
                fields["lastFocusedAt"] = 1_783_000_060_000.0
            case .blockedOpenedBeforeTheTurnEnded:
                fields["postTurnSummary"] = summary("blocked", ask: "Choose a database to continue.")
                fields["lastTurnEdgeAt"] = 1_783_000_000_000.0
                fields["lastFocusedAt"] = 1_782_999_940_000.0
            case .blockedOpenedWithoutATurnEdge:
                fields["postTurnSummary"] = summary("blocked", ask: "Choose a database to continue.")
                fields["lastFocusedAt"] = 1_783_000_060_000.0
            case .absent:
                break
            }
            return fields
        }

        var opened: ClaudeGUIOpened {
            switch self {
            case .blockedOpenedAfterTheTurnEnded: .sinceTurnEnd(replyLineID: "line-2")
            case .blockedOpenedWithoutATurnEdge: .unreadable(reason: "no lastTurnEdgeAt number")
            default: .notSinceTurnEnd
            }
        }

        var expected: ClaudeGUIReplyWait {
            switch self {
            case .blockedCurrent, .blockedWithNullTurnOpenAt, .blockedOpenedBeforeTheTurnEnded,
                 .blockedOpenedWithoutATurnEdge, .blockedOpenedAfterTheTurnEnded:
                .waiting(ask: "Choose a database to continue.", summarizedLineID: "line-2")
            case .blockedWhileATurnIsOpen, .blockedForAnotherCliSession, .blockedInAnArchivedConversation:
                .ruledOut
            case .blockedSummaryOfAnEarlierLine, .completed, .reviewReady, .absent:
                .none
            case .unknownCategory:
                .unrecognized("postTurnSummary with an unknown status_category")
            case .summaryNotAnObject:
                .unrecognized("postTurnSummary without a status_category string")
            case .blockedWithoutAsk:
                .unrecognized("blocked postTurnSummary without needs_action or summarizes_uuid")
            case .blockedWithoutLastAssistantUuid:
                .unrecognized("blocked postTurnSummary without lastAssistantUuid")
            case .blockedWithTurnOpenAtOfAnotherType:
                .unrecognized("blocked postTurnSummary with a turnOpenAt that is neither a number nor null")
            }
        }
    }

    @Test(arguments: SummaryRow.allCases)
    func turnSummaryIsAReplyWaitOnlyWhenBlockedAndCurrent(row: SummaryRow) throws {
        let root = try makeStoreDir()
        try writeEntry(root: root, account: "a", org: "o", name: "local_cli-1.json", fields: row.fields)

        let entry = try #require(ClaudeCodeGUISessionStoreReader(directoryURL: root).readAllSessions().value?.first)

        #expect(entry.replyWait == row.expected)
        #expect(entry.opened == row.opened)
    }

    // MARK: - Helpers

    private func makeStoreDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sv-gui-reader-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeEntry(root: URL, account: String, org: String, name: String, fields: [String: Any]) throws {
        let orgDir = root
            .appendingPathComponent(account, isDirectory: true)
            .appendingPathComponent(org, isDirectory: true)
        try FileManager.default.createDirectory(at: orgDir, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: fields)
        try data.write(to: orgDir.appendingPathComponent(name))
    }
}
