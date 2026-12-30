/// userAction (external-handling reminder) request content provided by a source.
///
/// `elicitationKey` has the same value as the outer `UserInputActivityObservation.requestKey`: the MCP elicitation
/// requestId stringified (the writeback type of the String|int two-state is held by the Infrastructure route as the
/// wire original), or `claude-reply-wait:<assistant line uuid>#<n>` for Claude's reply wait
/// (`UserActionRequest.replyWaitKeyPrefix`). requestedAt is provided by the
/// outer layer / Application. A source dates a reply wait when the reply came out, not when it asks: the reduction tells
/// by that date a reply the user has already seen from a later one (`UserInputResolution.seen`).
/// Domain does not carry the requestedSchema itself (a summary of form field names is redacted by the adapter and
/// put into prompt.detail).
public struct UserActionRequestObservation: Sendable, Equatable, Codable {
    /// An identity key with the same value as `UserInputID.requestKey` (the elicitation requestId, or the reply-wait key).
    public let elicitationKey: String

    /// Who asks the user to act: the MCP server that initiated the request (wire params `serverName`), or the agent
    /// itself for a reply wait.
    public let server: String

    /// Whether SlashVibe can currently submit a cancel response (decline / cancel),
    /// determined by IPC route availability; it is not the user's decision.
    public let responseCapability: UserInputResponseCapability

    public let prompt: UserActionPrompt

    public init(
        elicitationKey: String,
        server: String,
        responseCapability: UserInputResponseCapability,
        prompt: UserActionPrompt
    ) {
        precondition(!elicitationKey.isEmpty, "elicitationKey must not be empty")
        precondition(!server.isEmpty, "server must not be empty")
        precondition(
            responseCapability == .dismissOnly || responseCapability == .sourceOnly,
            "UserActionRequestObservation capability must be dismissOnly or sourceOnly"
        )
        self.elicitationKey = elicitationKey
        self.server = server
        self.responseCapability = responseCapability
        self.prompt = prompt
    }
}
