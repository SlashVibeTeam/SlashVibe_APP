import Foundation

/// The world of an agent whose own index can declare that a conversation left a session (design/perception.md "End and presence
/// contact"). An agent's world conforms to it exactly when `IngressWorlds.leftSessionDeclaration(_:)` answers `.declared` for the
/// agent; `IngressLeftSessionConformanceTests` checks that the two agree.
protocol LeftSessionWorld: IngressWorld {
    /// Makes the agent's own index declare that `IngressWorlds.firstSessionID` was left by its conversation, which continues in
    /// `IngressWorlds.secondSessionID`, written the way this agent's index writes it. One `reconcile()` afterwards delivers the
    /// declaration, and the ingress has then ended the left session.
    func declareFirstSessionLeft() async throws
}
