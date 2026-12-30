import Foundation

/// Identity anchor of a Question request within a turn.
///
/// Distinguishes two sources:
/// - Sync question (Claude `AskUserQuestion` / Codex `request_user_input` / OpenCode form): gates the Tool
///   call, `key` = that Tool's `activityKey` (`tool_use_id` / `call_id`); the tool is suspended waiting for the answer
///   and **blocks** the agent from continuing. `UserInputID.requestKey` is that same id unless the source names the
///   request separately, as an OpenCode form does. A form that no tool raised uses its own id as `key`.
/// - Async question (Codex `request_user_input_async`): the questions are delivered with the assistant message entry,
///   `key` = that message entry's id (i.e. the tool `call_id`), and equals
///   `UserInputID.requestKey`; the tool returns immediately and does **not block** the agent, and the answerable window is as long as the turn
///   is still in progress.
///
/// Once a logical request first enters Presence, its anchor must not change.
/// Blocking is derived from the anchor (`isBlocking`): when the inbox picks a question, blocking anchors take priority, and no extra
/// Domain field is added.
public enum QuestionAnchor: Sendable, Equatable, Hashable, Codable {
    case toolActivity(key: String)
    case assistantMessage(key: String)

    public var key: String {
        switch self {
        case .toolActivity(let key), .assistantMessage(let key):
            return key
        }
    }

    /// A tool-gated (sync) question suspends the agent; a message-anchored (async) question does not block.
    public var isBlocking: Bool {
        switch self {
        case .toolActivity:
            return true
        case .assistantMessage:
            return false
        }
    }
}
