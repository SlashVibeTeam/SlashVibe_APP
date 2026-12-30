import Foundation

/// The text the user typed in a Claude prompt, with the context that Claude Code and the desktop app inject into the same
/// user message removed. Both intake channels of a turn's prompt go through it: the `UserPromptSubmit` hook and the
/// transcript `user` line (design/agents/claude.md "Record reading").
///
/// The harness puts reminders, side-session events, the artifact on screen, slash-command bookkeeping and local command
/// output into the user message, often ahead of what the user typed. Read raw, such a prompt starts with a tag, and a card
/// that falls back to the prompt for its title shows the tag. The context can also run past the prompt length cap and
/// push the user's words out, so it is removed at intake, before the cap.
///
/// Only elements that Claude Code 2.1.x and Claude Desktop write are recognized, and context only where they write it: at the
/// start of a line or right after another element. An unknown tag, or a context tag inside a typed line, stays as text.
enum ClaudeUserPromptText {
    /// Removed with their content: context the harness adds, not the user's words.
    static let contextElements: Set<String> = [
        "system-reminder",
        "side-sessions-event",
        "task-notification",
        "artifact-view-context",
        "comment-anchor-context",
        "launch-selected-element",
        "local-command-caveat",
        "local-command-stdout",
        "local-command-stderr",
        "bash-stdout",
        "bash-stderr",
        "command-message",
        "skill-format",
    ]

    /// Tags removed, content kept: what the user typed, pasted or ran, or what another session sent.
    static let wrapperElements: Set<String> = [
        "pasted_content",
        "command-name",
        "command-args",
        "bash-input",
        "cross-session-message",
        "agent-message",
    ]

    /// Self-closing markers, removed.
    static let markers: Set<String> = ["artifact-content-authored-by-others"]

    /// HTML comments the desktop app puts before a reply to a quoted message, removed with their content.
    static let commentPrefixes = ["<!-- reply"]

    /// The sentence a transcript puts before a message from another Claude session; instructions to the model follow the
    /// message. The hook carries the message element alone.
    static let peerMessageLead = "Another Claude session sent a message:"

    /// Nil when nothing the user typed is left.
    static func userText(from raw: String?) -> String? {
        guard let raw = raw.map(withoutPeerFraming) else { return nil }
        var text = removingInjectedContext(from: raw)
        if text != raw {
            // Removed elements leave runs of blank lines behind.
            text = text.replacingOccurrences(
                of: "\\n[ \\t]*(?:\\n[ \\t]*)+", with: "\n\n", options: .regularExpression)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Only the message element of a framed peer prompt; any other text unchanged.
    private static func withoutPeerFraming(_ raw: String) -> String {
        guard raw.hasPrefix(peerMessageLead) else { return raw }
        let start = raw.index(raw.startIndex, offsetBy: peerMessageLead.count)
        guard let open = raw[start...].firstIndex(where: { !$0.isWhitespace }), raw[open] == "<",
              let tag = tag(in: raw, at: open), ["agent-message", "cross-session-message"].contains(tag.name),
              let end = closingTagEnd(of: tag.name, in: raw, from: tag.end) else { return raw }
        return String(raw[open..<end])
    }

    private static func removingInjectedContext(from raw: String) -> String {
        var output = ""
        var cursor = raw.startIndex
        var isElementPosition = true
        while let open = raw[cursor...].firstIndex(of: "<") {
            let text = raw[cursor..<open]
            output += text
            if let last = text.last(where: { $0 != " " && $0 != "\t" }) { isElementPosition = last.isNewline }
            if isElementPosition, let commentEnd = injectedCommentEnd(in: raw, at: open) {
                cursor = commentEnd
                continue
            }
            guard let tag = tag(in: raw, at: open),
                  isElementPosition || wrapperElements.contains(tag.name) else {
                output.append("<")
                cursor = raw.index(after: open)
                isElementPosition = false
                continue
            }
            isElementPosition = true
            if tag.isClosing || tag.isSelfClosing || markers.contains(tag.name) || wrapperElements.contains(tag.name) {
                cursor = tag.end
            } else {
                // A context element with no closing tag anywhere after it loses only the opening tag.
                cursor = closingTagEnd(of: tag.name, in: raw, from: tag.end) ?? tag.end
            }
        }
        output += raw[cursor...]
        return output
    }

    private struct Tag {
        let name: String
        let isClosing: Bool
        let isSelfClosing: Bool
        let end: String.Index
    }

    /// A recognized tag starting at `open`, or nil for any other text.
    private static func tag(in text: String, at open: String.Index) -> Tag? {
        var index = text.index(after: open)
        let isClosing = index < text.endIndex && text[index] == "/"
        if isClosing { index = text.index(after: index) }
        let nameStart = index
        while index < text.endIndex, isNameCharacter(text[index]) {
            index = text.index(after: index)
        }
        let name = String(text[nameStart..<index])
        guard contextElements.contains(name) || wrapperElements.contains(name) || markers.contains(name),
              index < text.endIndex, text[index] == ">" || text[index] == "/" || text[index].isWhitespace,
              let close = text[index...].firstIndex(where: { $0 == ">" || $0 == "<" }),
              text[close] == ">"
        else { return nil }
        let isSelfClosing = close > index && text[text.index(before: close)] == "/"
        return Tag(name: name, isClosing: isClosing, isSelfClosing: isSelfClosing, end: text.index(after: close))
    }

    private static func closingTagEnd(of name: String, in text: String, from start: String.Index) -> String.Index? {
        var searchStart = start
        while let range = text.range(of: "</" + name, range: searchStart..<text.endIndex) {
            if let tag = tag(in: text, at: range.lowerBound), tag.isClosing, tag.name == name {
                return tag.end
            }
            searchStart = range.upperBound
        }
        return nil
    }

    private static func injectedCommentEnd(in text: String, at open: String.Index) -> String.Index? {
        let rest = text[open...]
        guard commentPrefixes.contains(where: { rest.hasPrefix($0) }),
              let end = rest.range(of: "-->") else { return nil }
        return end.upperBound
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
    }
}
