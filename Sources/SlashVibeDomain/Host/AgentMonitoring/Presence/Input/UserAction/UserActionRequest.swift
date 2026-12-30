import Foundation

/// A reminder request whose main action the user must complete outside SlashVibe.
///
/// Covers three requests: an MCP elicitation form that jumps to the main window, an MCP original-app identity
/// verification, and an agent that ended its turn waiting for the user's reply (Claude's reply wait,
/// design/agents/claude.md). Opening a link (urlAction) builds no card and only records an ignore reason
/// (codex-contracts.md "Monitoring point catalog", the MCP login link row). SlashVibe can at most cancel the request on
/// the user's behalf (decline / cancel); completing the main action must go to the location indicated by
/// destination.
public struct UserActionRequest: Sendable, Equatable {
    /// Requester contract: the requestKey of a reply wait carries this prefix (`ClaudeReplyWaitTracker` builds it) and no
    /// other user action's does. It tells the reply from a request of the agent's tools that reaches a completed turn.
    public static let replyWaitKeyPrefix = "claude-reply-wait:"

    public let id: UserInputID
    public let requestedAt: Date

    /// Who asks the user to act: the MCP server that initiated the request (wire params `serverName`), or the agent
    /// itself for a reply wait. The basis for the card face attribution; constant within the same request identity.
    public let server: String

    /// The current response capability confirmed by Application reconciliation;
    /// userAction allows only `.dismissOnly` (cancel writeback is possible) and `.sourceOnly` (display only),
    /// and is never `.writeBack` — by definition the main action is not completed in SlashVibe.
    public var responseCapability: UserInputResponseCapability

    public var prompt: UserActionPrompt

    /// The default cancel action for the single-button UI: decline and cancel are different signals to the MCP server
    /// (decline = explicit refusal, the server takes the refusal branch; cancel = interaction withdrawn, and a native close of desktop
    /// userVerification is a cancel). Derived by destination: main-window form →
    /// decline; original-app verification → cancel (aligned with the desktop native close).
    public var defaultDismissalAction: UserActionDismissal.Action {
        switch prompt.destination {
        case .mainWindow:
            return .decline
        case .nativeApp:
            return .cancel
        }
    }

    public init(
        id: UserInputID,
        requestedAt: Date,
        server: String,
        responseCapability: UserInputResponseCapability,
        prompt: UserActionPrompt
    ) {
        precondition(id.kind == .userAction, "UserActionRequest requires a userAction UserInputID")
        precondition(!server.isEmpty, "server must not be empty")
        precondition(
            responseCapability == .dismissOnly || responseCapability == .sourceOnly,
            "UserActionRequest capability must be dismissOnly or sourceOnly"
        )
        self.id = id
        self.requestedAt = requestedAt
        self.server = server
        self.responseCapability = responseCapability
        self.prompt = prompt
    }
}
