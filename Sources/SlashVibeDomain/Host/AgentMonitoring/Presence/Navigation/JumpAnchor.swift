/// A target reference that can take the user back to where the agent session lives.
///
/// JumpAnchor only describes "where to jump to" and does not contain:
/// - the method that performs the jump
/// - jump results or errors
/// - placeholder states for a missing/unknown anchor
///
/// When there is no reliable target, AgentPresence should hold nil rather than construct an unknown anchor.
public enum JumpAnchor: Sendable, Equatable, Codable {
    /// A session, tab or pane in a terminal.
    case terminal(TerminalJumpAnchor)

    /// A session, window or workspace in a Desktop App or IDE.
    case application(ApplicationJumpAnchor)
}

public extension JumpAnchor {
    /// The kind of target as a stable word for log lines. It leaves out the associated values: they carry session ids, ttys
    /// and working directories.
    var kindName: String {
        switch self {
        case .terminal(.application): "terminalApplication"
        case .terminal(.iTermSession): "iTermSession"
        case .terminal(.iTermSessionByTty): "iTermSessionByTty"
        case .terminal(.appleTerminalTab): "terminalTab"
        case .terminal(.tmuxPane): "tmuxPane"
        case .terminal(.openCodeSession): "openCodeSession"
        case .application(.application): "application"
        case .application(.codexThread): "codexThread"
        case .application(.visualStudioCodeWindow): "visualStudioCodeWindow"
        case .application(.claudeDesktopSession): "claudeDesktopSession"
        case .application(.grokBot): "grokBot"
        }
    }
}
