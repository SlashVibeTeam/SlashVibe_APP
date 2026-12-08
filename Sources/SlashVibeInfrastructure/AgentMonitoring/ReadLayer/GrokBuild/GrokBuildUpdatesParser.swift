import Foundation

/// What SlashVibe takes from one line of `updates.jsonl`.
///
/// The line format (`SessionUpdateEnvelope` in `crates/codegen/xai-grok-shell/src/session/storage/mod.rs` of the open-source
/// `xai-org/grok-build`) is `{"timestamp": <seconds>, "method": "session/update" | "_x.ai/session/update", "params": {"sessionId",
/// "update": {"sessionUpdate": <kind>, …}, "_meta": {"promptId", "agentTimestampMs", …}}}`; earlier versions have no envelope, and
/// the whole line is `params`. `_meta.promptId` is the turn key of the line, the same value as the hook's `promptId`
/// (`acp_session_impl/updates.rs`). The persisted outcome of a turn is the xAI extension
/// `turn_completed { prompt_id, stop_reason, agent_result, error_kind }` (`extensions/notification.rs`).
public struct GrokBuildUpdateLine: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case userMessage(text: String?)
        case agentMessage(text: String?)
        case turnCompleted(promptID: String, stopReason: String, result: String?)
        /// Any other update of a known structure (tool calls, plans, status): used only to claim the turn key.
        case other
    }

    public let kind: Kind
    public let promptID: String?
    public let occurredAt: Date?
}

public enum GrokBuildUpdatesParser {
    /// How a line is judged:
    /// - not a JSON object → nil: the torn tail of a non-atomic append, which Grok itself skips;
    /// - JSON without `update.sessionUpdate`, which recognizes the update → `formatMismatch`; the caller stops reading the session's
    ///   file and logs it (design/read-layer.md "Drift Contract for Private-Contract Resources": stop only when the required set is
    ///   missing).
    public static func parse(_ line: String) throws -> GrokBuildUpdateLine? {
        guard let data = line.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let params: [String: Any]
        if root["method"] != nil {
            guard let enveloped = root["params"] as? [String: Any] else {
                throw GrokBuildFormatError.formatMismatch("updates.jsonl envelope missing params")
            }
            params = enveloped
        } else {
            params = root
        }
        guard let update = params["update"] as? [String: Any],
              let type = update["sessionUpdate"] as? String, !type.isEmpty else {
            throw GrokBuildFormatError.formatMismatch("updates.jsonl line missing update.sessionUpdate")
        }
        let meta = params["_meta"] as? [String: Any]
        let promptID = visible(meta?["promptId"] as? String)
        let occurredAt = timestamp(root: root, meta: meta)

        let kind: GrokBuildUpdateLine.Kind
        switch type {
        case "user_message_chunk":
            kind = .userMessage(text: text(update["content"]))
        case "agent_message_chunk":
            kind = .agentMessage(text: text(update["content"]))
        case "turn_completed":
            guard let completed = visible(update["prompt_id"] as? String),
                  let reason = visible(update["stop_reason"] as? String) else {
                throw GrokBuildFormatError.formatMismatch("turn_completed missing prompt_id or stop_reason")
            }
            kind = .turnCompleted(promptID: completed, stopReason: reason, result: visible(update["agent_result"] as? String))
        default:
            kind = .other
        }
        return GrokBuildUpdateLine(kind: kind, promptID: promptID, occurredAt: occurredAt)
    }

    /// Where reading a session starts: the start of its last user message line (the current turn), else the start of the file.
    public static func isUserMessageLine(_ line: String) -> Bool {
        line.contains(#""sessionUpdate":"user_message_chunk""#)
    }

    /// `_meta.agentTimestampMs` (milliseconds) first, else the envelope's `timestamp` (seconds, the time of the write).
    private static func timestamp(root: [String: Any], meta: [String: Any]?) -> Date? {
        if let ms = (meta?["agentTimestampMs"] as? NSNumber)?.doubleValue, ms > 0 {
            return Date(timeIntervalSince1970: ms / 1_000)
        }
        if let seconds = (root["timestamp"] as? NSNumber)?.doubleValue, seconds > 0 {
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }

    /// An ACP `ContentBlock`: only a text block's `text`.
    private static func text(_ content: Any?) -> String? {
        guard let block = content as? [String: Any], block["type"] as? String == "text" else { return nil }
        return visible(block["text"] as? String)
    }

    private static func visible(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
