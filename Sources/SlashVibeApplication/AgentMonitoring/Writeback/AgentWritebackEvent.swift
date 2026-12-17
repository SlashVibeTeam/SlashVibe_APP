import SlashVibeDomain

/// Composition logs these events alongside transport writes to distinguish a missing route from failed delivery.
public struct AgentWritebackEvent: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        /// writebackPort returned normally: the wire has been handed to the transport layer for writing.
        case submitted
        /// No live route: the request is still pending, but can no longer be submitted from SlashVibe.
        case routeUnavailable
        /// Transport-layer write failed (connection missing / write failure).
        case transportFailed
    }

    public let kind: UserInputKind

    /// `UserInputID.requestKey` (the bound tool_use_id, or an identity with the `unbound:` prefix).
    public let requestKey: String

    public let stage: Stage

    public init(kind: UserInputKind, requestKey: String, stage: Stage) {
        self.kind = kind
        self.requestKey = requestKey
        self.stage = stage
    }
}
