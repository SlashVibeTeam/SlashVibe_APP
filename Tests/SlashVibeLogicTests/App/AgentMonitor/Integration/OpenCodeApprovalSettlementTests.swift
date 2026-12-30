import Foundation
import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
import SlashVibeInfrastructure
import Testing

/// An OpenCode approval answered on Screen stays on the card until OpenCode confirms it is over
/// (design/agents/opencode.md "Write-back").
///
/// Entry: OpenCode events read by the `server.js` plugin, and a Screen answer. Exit: the card the device is given, and what
/// the plugin asks of OpenCode. The relay process is faked on both of its sides.
@Suite struct OpenCodeApprovalSettlementTests {

    @Test(.bug(id: "opencode-approved-card-still-waiting", "The card showed an approval OpenCode never received"))
    func anApprovalAllowedOnScreenIsHandedOffUntilOpenCodeConfirmsIt() async throws {
        var island = try await Island(loading: ["A", "B"])
        try await island.askInDirectoryB()

        try await island.allowOnScreen()
        try await island.expectHandOff()

        try island.passDecisionToPlugin()
        try island.relayPluginFrames()
        try await island.expectNothingToApprove()
        #expect(try island.service.acceptedReplies() == [
            OpenCodeAcceptedReply(directory: "B", sessionID: "ses_b", requestID: "per_1", decision: "once"),
        ])
        #expect(try island.service.reportsToSlashVibe().isEmpty)
    }

    @Test
    func anApprovalOpenCodeSettledUnheardLeavesTheCardOnceAScreenAnswerFindsIt() async throws {
        var island = try await Island(loading: ["A", "B"])
        try await island.askInDirectoryB()
        try island.service.answerInOpenCodeUnheard(requestID: "per_1")

        try await island.allowOnScreen()
        try await island.expectHandOff()
        try island.passDecisionToPlugin()
        try island.relayPluginFrames()

        try await island.expectNothingToApprove()
        #expect(try island.reportTypes() == ["slashvibe.request.settled"])
    }

    @Test
    func anApprovalOpenCodeRefusesToTakeStaysHandedOffToTheMac() async throws {
        var island = try await Island(loading: ["A", "B"])
        try await island.askInDirectoryB()
        try island.service.refuseEveryReply()

        try await island.allowOnScreen()
        try island.passDecisionToPlugin()

        try await island.expectHandOff()
        #expect(try island.service.attemptedDirectories() == ["A", "B"])
        #expect(try island.reportTypes() == ["slashvibe.reply.failed"])
    }

    enum Unknown: CaseIterable, Sendable {
        /// The one other instance lists nothing for the session, which says nothing about the request.
        case askingDirectoryNotLoaded
        case pendingListFails
    }

    @Test(arguments: Unknown.allCases)
    func anApprovalThatCannotBeCheckedStaysHandedOffToTheMac(_ unknown: Unknown) async throws {
        var island = try await Island(loading: unknown == .askingDirectoryNotLoaded ? ["A"] : ["A", "B"])
        try await island.askInDirectoryB()
        if unknown == .pendingListFails {
            try island.service.answerInOpenCodeUnheard(requestID: "per_1")
            try island.service.failEveryPendingList()
        }

        try await island.allowOnScreen()
        try island.passDecisionToPlugin()

        try await island.expectHandOff()
        #expect(try island.reportTypes() == ["slashvibe.reply.failed"])
    }

    /// The plugin's frames entering the hook lane as Composition assembles it for OpenCode, up to the device card.
    private struct Island {
        let service: OpenCodeService
        private let probe = HookTransportProbe()
        private let coordinator: AgentMonitorCoordinator
        private let ingress: AgentMonitorBridgeIngress
        private var relayed = 0
        private let askingConnection = HookTransportConnectionID()

        init(loading directories: [String]) async throws {
            service = try OpenCodeService(screenDecision: nil)
            for directory in directories { try service.loadPlugin(directory: directory) }
            let runtime = AgentWritebackCoordinator(transport: probe)
            coordinator = AgentMonitorCoordinator(
                drainPort: runtime, completionPort: CompletionJumpPortSpy(),
                writebackPort: runtime, jumpPort: CompletionJumpPortSpy())
            ingress = AgentMonitorBridgeIngress(
                routeRuntime: runtime,
                lanes: [.openCode: HookLaneConfiguration(adapter: OpenCodeObservationAdapter.self, pairingMechanisms: [])])
            await ingress.attach(coordinator)
            await ingress.attach(probe)
        }

        mutating func askInDirectoryB() async throws {
            try service.ask(requestID: "per_1", sessionID: "ses_b", directory: "B")
            try relayPluginFrames()
            let answerable = await eventuallyHolds("the approval can be answered on Screen") { [coordinator] in
                await Self.card(of: coordinator)?.interaction?.kind == .approval
            }
            try #require(answerable)
        }

        /// Everything the plugin has sent since the last call, each frame on a relay connection of its own.
        mutating func relayPluginFrames() throws {
            let frames = try service.relayedFrames()
            for frame in frames.dropFirst(relayed) {
                let asks = try Self.frameType(frame.text) == "permission.asked"
                let now = Date()
                probe.emit(
                    HookIngestFrame(
                        provider: .openCode, frameID: UUID().uuidString, payload: Data(frame.text.utf8),
                        context: HookInvocationContext(
                            bundleIdentifier: nil, capturedAt: now, cwd: nil, parentPid: nil,
                            termProgram: nil, termSessionId: nil, tmuxPane: nil, tty: nil),
                        deliveryMode: frame.blocking ? .blocking : .fireAndForget, observedAt: now),
                    on: asks ? askingConnection : HookTransportConnectionID())
            }
            relayed = frames.count
        }

        func allowOnScreen() async throws {
            let snapshot = try #require(await coordinator.latestSnapshot())
            let request = try #require(snapshot.presences.values.flatMap(\.inputInbox.requests).first)
            guard case .approval(let approval) = request else {
                Issue.record("the pending request is not an approval")
                return
            }
            try await coordinator.submit(ApprovalSubmission(request: approval, decision: .approve))
        }

        /// The relay turns the app's answer into the line the plugin reads, prints it and exits.
        func passDecisionToPlugin() throws {
            try service.answerOnScreen(requestID: "per_1", decision: "once")
            probe.disconnect(askingConnection)
        }

        func expectHandOff() async throws {
            let card = try #require(await Self.card(of: coordinator))
            #expect(card.boardState == .approve)
            #expect(card.interaction?.kind == .hostHandoff)
        }

        func expectNothingToApprove() async throws {
            let closed = await eventuallyHolds("the card stops asking for the approval") { [coordinator] in
                await Self.card(of: coordinator)?.boardState == .run
            }
            try #require(closed)
            #expect(await Self.card(of: coordinator)?.interaction == nil)
        }

        func reportTypes() throws -> [String] {
            try service.reportsToSlashVibe().map(Self.frameType)
        }

        private static func card(of coordinator: AgentMonitorCoordinator) async -> TaskCardSnapshot? {
            guard let snapshot = await coordinator.latestSnapshot() else { return nil }
            return AgentTaskBoardProjection().makeTaskBoard(from: snapshot, generatedAt: Date()).cards.first
        }

        private static func frameType(_ frame: String) throws -> String {
            struct Envelope: Decodable { let type: String }
            return try JSONDecoder().decode(Envelope.self, from: Data(frame.utf8)).type
        }
    }
}
