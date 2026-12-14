import Foundation
import Testing
import SlashVibeDomain
import SlashVibeDeviceProtocols
@testable import SlashVibeApplication

@Suite
struct ScreenApprovalTests {
    @Test
    func writableApprovalOffersOnlyAllowOnceAndDeny() throws {
        let presence = makePresence(capability: .writeBack)
        let card = try #require(AgentMonitorDisplayProjection(
            canRespondToApprovals: true
        ).makeTaskBoard(from: snapshot(presence)).cards.first)
        let interaction = try #require(card.interaction)
        #expect(interaction.kind == .approval)
        #expect(interaction.options.map(\.label) == ["Allow", "Deny"])
        #expect(interaction.waiting?.metadata?.canSkip == false)
        #expect(interaction.question == "git status --short")

        let taskID = TaskCardInteractionIdentifiers.taskID(for: card.id)
        let allowed = ScreenApproval.submission(
            taskID: taskID, selectedOptionID: interaction.options[0].id,
            rendered: interaction, snapshot: snapshot(presence))
        let denied = ScreenApproval.submission(
            taskID: taskID, selectedOptionID: interaction.options[1].id,
            rendered: interaction, snapshot: snapshot(presence))
        #expect(allowed?.decision == .approve && allowed?.persistence == nil)
        #expect(denied?.decision == .deny)
        #expect(ScreenApproval.submission(
            taskID: taskID, selectedOptionID: interaction.options[0].id,
            rendered: interaction, snapshot: snapshot(makePresence(capability: .sourceOnly))) == nil)
    }

    @Test
    func missingWritebackPortAndSourceOnlyRequestsKeepNativeReview() throws {
        let writable = makePresence(capability: .writeBack)
        let current = AgentMonitorDisplayProjection(canRespondToApprovals: true)
        let withoutPort = AgentMonitorDisplayProjection()
        let noPortInteraction = try #require(withoutPort.makeTaskBoard(from: snapshot(writable)).cards.first?.interaction)
        let readOnlyInteraction = try #require(current.makeTaskBoard(
            from: snapshot(makePresence(capability: .sourceOnly))).cards.first?.interaction)
        #expect(noPortInteraction.kind == .hostHandoff && noPortInteraction.waiting?.metadata?.canSkip == false)
        #expect(readOnlyInteraction.kind == .hostHandoff)
        #expect(readOnlyInteraction.waiting?.metadata?.canSkip == false)
    }

    private func snapshot(_ presence: AgentPresence) -> AgentMonitorSnapshot {
        AgentMonitorSnapshot(presences: [presence.id: presence])
    }

    private func makePresence(capability: UserInputResponseCapability) -> AgentPresence {
        let now = Date(timeIntervalSince1970: 1_785_000_000)
        let sessionID = SessionID(product: .codex, productSessionID: "screen-approval")
        let turnID = TurnID(sessionID: sessionID, turnKey: "turn")
        let request = ApprovalRequest(
            id: UserInputID(turnID: turnID, kind: .approval, requestKey: "approval"),
            requestedAt: now, toolActivityKey: "shell", responseCapability: capability,
            prompt: ApprovalPrompt(operation: .shell(command: "git status --short")),
            availablePersistence: [.session])
        return AgentPresence(
            session: SessionDescriptor(id: sessionID, title: "Approval"),
            turns: [turnID: Turn(
                id: turnID, startedAt: now,
                activityLog: TurnActivityLog(turnID: turnID, activities: [.userInput(.init(request: .approval(request)))]),
                state: .working(lastActivityAt: now))])
    }
}
