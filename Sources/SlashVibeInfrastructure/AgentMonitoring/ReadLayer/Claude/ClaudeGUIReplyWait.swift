import Foundation

/// What a Claude desktop app GUI list entry says about the conversation waiting for the user's reply
/// (design/agents/claude.md "Reply wait").
///
/// Claude Desktop writes `postTurnSummary` a few seconds after a turn ends. A `blocked` summary carries `needs_action`,
/// the ask the agent left in its reply. The summary describes the turn whose last assistant line is `summarizes_uuid`;
/// it is current only while that line is still the conversation's `lastAssistantUuid` (of the same CLI session when
/// `lastAssistantCliSessionId` is present), no turn is open (`turnOpenAt` is absent or null) and the conversation is not archived.
///
/// An archived conversation, an open turn and a latest assistant line of another CLI session rule out every wait, one that
/// needs no summary included (`ClaudeReplyWaitTracker`, a turn that offered choices), so they are told apart from a mere
/// lack of a blocked summary.
///
/// The list file is internal to the desktop app and carries no compatibility promise: a summary whose shape or
/// `status_category` this reader does not know, or a blocked summary whose turn fields cannot be compared, is
/// `unrecognized`, which by itself is never a wait; the GUI store owner reports each reason once.
public enum ClaudeGUIReplyWait: Sendable, Equatable {
    /// The conversation can hold no wait now: the user archived it, a turn is open, or its latest assistant line belongs
    /// to another CLI session.
    case ruledOut
    /// No current blocked summary: none was written, the turn finished or is ready for review, or a later turn
    /// superseded it.
    case none
    /// The turn ended waiting for the user: `ask` is Desktop's `needs_action`, `summarizedLineID` the transcript
    /// assistant line the summary describes.
    case waiting(ask: String, summarizedLineID: String)
    /// A summary this reader does not recognize (format drift). The value is the reason, one per kind of drift.
    case unrecognized(String)

    /// The `status_category` values observed on Claude Desktop that mean the turn does not wait for a reply.
    static let settledCategories: Set<String> = ["completed", "review_ready"]
    static let blockedCategory = "blocked"

    /// Decides from one parsed list file. `cliSessionID` is the entry's `cliSessionId`.
    static func decide(from object: [String: Any], cliSessionID: String) -> ClaudeGUIReplyWait {
        // An archived conversation is one the user put away: it waits for nobody, and its jump has no target.
        guard object["isArchived"] as? Bool != true else { return .ruledOut }
        // `turnOpenAt` is a number while a turn is open; the desktop app drops the key when the turn closes (an older
        // shape writes null). Another type is read as neither.
        let turnOpenAt = object["turnOpenAt"]
        guard !(turnOpenAt is NSNumber) else { return .ruledOut }
        if let assistantSession = nonEmpty(object["lastAssistantCliSessionId"]),
           assistantSession != cliSessionID {
            return .ruledOut
        }
        guard let rawSummary = object["postTurnSummary"], !(rawSummary is NSNull) else { return .none }
        guard let summary = rawSummary as? [String: Any],
              let category = summary["status_category"] as? String else {
            return .unrecognized("postTurnSummary without a status_category string")
        }
        if settledCategories.contains(category) { return .none }
        guard category == blockedCategory else {
            // The value is the desktop app's text and the reason is logged, so it is not named.
            return .unrecognized("postTurnSummary with an unknown status_category")
        }
        guard let ask = nonEmpty(summary["needs_action"]),
              let summarizedLineID = nonEmpty(summary["summarizes_uuid"]) else {
            return .unrecognized("blocked postTurnSummary without needs_action or summarizes_uuid")
        }
        guard let lastAssistantLineID = nonEmpty(object["lastAssistantUuid"]) else {
            return .unrecognized("blocked postTurnSummary without lastAssistantUuid")
        }
        if let turnOpenAt, !(turnOpenAt is NSNull) {
            return .unrecognized("blocked postTurnSummary with a turnOpenAt that is neither a number nor null")
        }
        guard lastAssistantLineID == summarizedLineID else { return .none }
        return .waiting(ask: ask, summarizedLineID: summarizedLineID)
    }

    fileprivate static func nonEmpty(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }
}

/// Whether the user has opened the conversation on the Mac since its latest turn ended, read from any list entry: a wait
/// from choices has no summary to carry it.
///
/// The desktop app writes `lastFocusedAt` when the user navigates into a conversation and when its page goes from hidden
/// to visible (the window was covered, hidden or minimized), not when the window only gets focus, and `lastTurnEdgeAt` at
/// the turn's end. So a user who stays in it while the turn ends, or returns to a partly visible window, has not opened it
/// since by this reading (`ClaudeConversationSight` covers that). The stamps speak for the reply `lastAssistantUuid`
/// names: a list not yet rewritten for a later reply says nothing about it.
public enum ClaudeGUIOpened: Sendable, Equatable {
    case sinceTurnEnd(replyLineID: String)
    case notSinceTurnEnd
    case unreadable(reason: String)

    static func decide(from object: [String: Any]) -> ClaudeGUIOpened {
        // A conversation the user never navigated into has no focus stamp.
        guard let rawFocus = object["lastFocusedAt"], !(rawFocus is NSNull) else { return .notSinceTurnEnd }
        guard let focusedAt = rawFocus as? Double else {
            return .unreadable(reason: "lastFocusedAt is not a number")
        }
        guard let turnEdgeAt = object["lastTurnEdgeAt"] as? Double else {
            return .unreadable(reason: "no lastTurnEdgeAt number")
        }
        guard focusedAt > turnEdgeAt else { return .notSinceTurnEnd }
        guard let replyLineID = ClaudeGUIReplyWait.nonEmpty(object["lastAssistantUuid"]) else {
            return .unreadable(reason: "no lastAssistantUuid")
        }
        return .sinceTurnEnd(replyLineID: replyLineID)
    }
}
