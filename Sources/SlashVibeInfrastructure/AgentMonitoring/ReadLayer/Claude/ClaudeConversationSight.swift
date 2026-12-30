/// Whether a Claude desktop conversation was what the user was looking at, at one moment (design/agents/claude.md
/// "Reply wait"). Anything that could not be read is `notSeen`, with the reason for the log.
public enum ClaudeConversationSight: Sendable, Equatable {
    case inFront
    case notSeen(reason: String)
}
