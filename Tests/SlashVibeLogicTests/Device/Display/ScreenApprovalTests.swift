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
        let card = try #require(AgentMonitorDisplayProjection().makeTaskBoard(from: snapshot(presence)).cards.first)
        let interaction = try #require(card.interaction)
        #expect(interaction.kind == .approval)
        #expect(interaction.options.map(\.label) == ["Allow", "Deny"])
        #expect(interaction.waiting?.metadata?.canSkip == false)
        #expect(interaction.question == "git status --short")

        let taskID = TaskCardInteractionIdentifiers.taskID(for: card.id)
        // The label the user picks decides what is sent, whichever position the option is drawn in.
        let expected: [String: ApprovalDecision] = ["Allow": .approve, "Deny": .deny]
        for option in interaction.options {
            let submission = ScreenApproval.submission(
                taskID: taskID, selectedOptionID: option.id,
                rendered: interaction, snapshot: snapshot(presence))
            #expect(submission?.decision == expected[option.label])
            #expect(submission?.persistence == nil)
        }
        #expect(ScreenApproval.decision(forOptionID: 0, waitingID: interaction.waitingID) == nil)
        #expect(ScreenApproval.submission(
            taskID: taskID, selectedOptionID: interaction.options[0].id,
            rendered: interaction, snapshot: snapshot(makePresence(capability: .sourceOnly))) == nil)
    }

    @Test
    func aReadOnlyApprovalKeepsNativeReview() throws {
        let readOnlyInteraction = try #require(AgentMonitorDisplayProjection().makeTaskBoard(
            from: snapshot(makePresence(capability: .sourceOnly))).cards.first?.interaction)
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
