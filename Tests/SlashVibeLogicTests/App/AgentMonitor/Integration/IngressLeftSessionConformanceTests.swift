import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

/// A session that the agent's own index names as left ends at once, through the real ingress of every agent whose index can name
/// one (design/perception.md "End and presence contact"). The record of the left session stays on disk and is not archived, so
/// without that end its card stays beside the one the conversation moved to until its activity validity runs out.
///
/// `IngressWorlds.leftSessionDeclaration(_:)` is an exhaustive switch over `AgentProduct`: an agent added states there whether its
/// index declares a left session, and `leftSessionDeclarationMatchesTheWorld` checks that the agent's world answers the same.
@Suite struct IngressLeftSessionConformanceTests {

    @Test(
        .bug(id: "claude-desktop-rewind-leaves-prior-session-card",
             "A rewind in Claude Desktop leaves the old CLI session on the board, so the device shows the conversation twice at different rounds"),
        arguments: IngressWorlds.leftSessionAgents
    )
    func sessionTheIndexNamesAsLeftEndsAtOnce(product: AgentProduct) async throws {
        let world = try await IngressWorlds.make(product: product)
        defer { Task { await world.teardown() } }
        let leftSession = try #require(
            world as? any LeftSessionWorld,
            "\(product) declares a left session, and its world has no step that writes the declaration")
        let first = SessionID(product: product, productSessionID: IngressWorlds.firstSessionID)
        let second = SessionID(product: product, productSessionID: IngressWorlds.secondSessionID)

        // Both sessions are tracked before the conversation leaves the first. Each drain lets the deliveries of its round land,
        // as the engine's cadence leaves time between two rounds.
        await world.setAgentProgramRunning(true)
        await world.reconcile()
        _ = await world.drainBatches()
        try await world.addSecondSession()
        await world.reconcile()
        _ = await world.drainBatches()
        #expect(await world.trackedSessionIDs() == [IngressWorlds.firstSessionID, IngressWorlds.secondSessionID])

        try await leftSession.declareFirstSessionLeft()
        await world.reconcile()

        let observations = await world.drainBatches().flatMap { $0 }
        #expect(observations.contains { $0.sessionID == first && $0.payload == .session(.ended) },
                "the session the conversation left is not ended")
        #expect(!observations.contains { $0.sessionID == second && $0.payload == .session(.ended) },
                "the session the conversation moved to is ended")
        #expect(await world.trackedSessionIDs() == [IngressWorlds.secondSessionID])
    }

    @Test(arguments: AgentProduct.allCases)
    func leftSessionDeclarationMatchesTheWorld(product: AgentProduct) async throws {
        let world = try await IngressWorlds.make(product: product)
        defer { Task { await world.teardown() } }
        let declares = IngressWorlds.leftSessionDeclaration(product) == .declared
        #expect(
            (world is any LeftSessionWorld) == declares,
            "\(product): the declaration in IngressWorlds.leftSessionDeclaration and the world's conformance to LeftSessionWorld disagree")
    }
}
