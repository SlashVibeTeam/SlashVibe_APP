import Foundation

enum FocusedAgentTaskStopPolicy: String, Sendable {
    case codex = "com.openai.codex"
    case claudeCode = "com.anthropic.claudefordesktop"

    func escapePressCount(
        isTextInput: Bool,
        contextURL: String? = nil,
        contextTitle: String? = nil
    ) -> Int? {
        guard isTextInput else { return nil }
        if self == .codex { return 2 }
        guard let contextURL, let url = URL(string: contextURL),
              url.scheme == "app", url.host == "localhost",
              url.path.hasPrefix("/epitaxy/"), url.path.count > "/epitaxy/".count,
              let contextTitle, contextTitle.hasSuffix(" - Claude Code") else { return nil }
        // Claude Desktop Code documents Escape as Stop: https://code.claude.com/docs/en/desktop#keyboard-shortcuts
        return 1
    }
}
