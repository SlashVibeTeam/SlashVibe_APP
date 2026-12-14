import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// What a cross-ingress scenario needs from one agent's read-layer world. Each scenario runs against every agent through this
/// surface; an agent's own behavior beyond it stays in that agent's tests.
protocol IngressWorld: Sendable {
    /// Flips whether an agent program of this product is running: the fact `SessionAdmission.decide` gates on.
    func setAgentProgramRunning(_ running: Bool) async
    /// Adds a second discoverable session, `IngressWorlds.secondSessionID`, to the agent's index.
    func addSecondSession() async throws
    /// Drives one discovery round: the manifest TTL reconciliation, or the read tick for an agent without a manifest stream.
    func reconcile() async
    /// Waits for the pipeline to settle and takes every observation batch that arrived since the last call.
    func drainBatches() async -> [[AgentObservation]]
    /// Product session ids the ingress tracks right now.
    func trackedSessionIDs() async -> Set<String>
    func teardown() async
}

/// One world per agent, for the scenarios that run against every agent. Both switches are exhaustive: a new `AgentProduct` case
/// provides a world in `make(product:)` and a left-session declaration in `leftSessionDeclaration(_:)` before the scenarios compile
/// again.
enum IngressWorlds {
    static let now = Date(timeIntervalSince1970: 1_783_000_000)
    static let firstSessionID = "gate-first"
    static let secondSessionID = "gate-second"

    /// Whether an agent's own index can declare that a conversation left a session (design/perception.md "End and presence contact").
    enum LeftSessionDeclaration: Equatable {
        /// The index declares it: the agent's world conforms to `LeftSessionWorld`, and the left-session scenario runs for the agent.
        case declared
        /// One conversation keeps one native session id, so no field of the index names a session a conversation left. Where the agent
        /// can branch a conversation, the branch is a conversation of its own and the original stays listed. The agent's chapter states
        /// the evidence under Discovery.
        case stableIdentity
    }

    /// Each agent's left-session declaration. The switch is exhaustive: an agent added to `AgentProduct` reads its index and states
    /// here which holds for it; `IngressLeftSessionConformanceTests` checks that the agent's world answers the same.
    static func leftSessionDeclaration(_ product: AgentProduct) -> LeftSessionDeclaration {
        switch product {
        case .claudeCode:
            return .declared
        case .codex, .openCode, .grokBot:
            return .stableIdentity
        }
    }

    /// The agents whose index declares a left session; the left-session scenario runs for each.
    static let leftSessionAgents: [AgentProduct] = AgentProduct.allCases.filter {
        leftSessionDeclaration($0) == .declared
    }

    /// A world with no agent program running and one discoverable session, `firstSessionID`, already in the agent's index.
    static func make(product: AgentProduct) async throws -> any IngressWorld {
        switch product {
        case .claudeCode:
            return try await ClaudeIngressWorld.make()
        case .codex:
            return try await CodexIngressWorld.make()
        case .openCode:
            return try await OpenCodeReadLayerWorld.make(
                sessions: [(id: firstSessionID, idleMSAgo: 10_000, archived: false)])
        case .grokBot:
            let world = try GrokBotReadLayerWorld(running: false)
            try world.writeRoster([GrokBotReadLayerWorld.row(firstSessionID, name: "first")])
            await world.ingress.activate()
            return world
        }
    }
}
