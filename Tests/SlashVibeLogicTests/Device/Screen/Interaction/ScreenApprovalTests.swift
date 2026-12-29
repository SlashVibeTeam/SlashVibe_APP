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
        let card = try #require(AgentTaskBoardProjection().makeTaskBoard(from: snapshot(presence)).cards.first)
        let interaction = try #require(card.interaction)
        #expect(interaction.kind == .approval)
        #expect(interaction.options.map(\.label) == ["Allow", "Deny"])
        #expect(interaction.waiting?.metadata?.canSkip == false)
        #expect(interaction.question == "git status --short")

        let taskID = TaskCardInteractionIdentifiers.taskID(for: card.id)
        func select(_ optionID: UInt64) -> ScreenSemanticInteractionAction {
            .init(kind: .submitWaitingOption, taskID: taskID, snapshotSequence: 1,
                  waitingID: interaction.waitingID, optionID: optionID)
        }
        // The label the user picks decides what is sent, whichever position the option is drawn in.
        let expected: [String: ApprovalDecision] = ["Allow": .approve, "Deny": .deny]
        for option in interaction.options {
            let submission = ScreenApproval.submission(
                for: select(option.id), rendered: interaction, snapshot: snapshot(presence))
            #expect(submission?.decision == expected[option.label])
            #expect(submission?.persistence == nil)
        }
        #expect(ScreenApproval.decision(forOptionID: 0, waitingID: interaction.waitingID) == nil)
        #expect(ScreenApproval.submission(
            for: select(interaction.options[0].id),
            rendered: interaction, snapshot: snapshot(makePresence(capability: .sourceOnly))) == nil)
    }

    @Test
    func aReadOnlyApprovalKeepsNativeReview() throws {
        let readOnlyInteraction = try #require(AgentTaskBoardProjection().makeTaskBoard(
            from: snapshot(makePresence(capability: .sourceOnly))).cards.first?.interaction)
        #expect(readOnlyInteraction.kind == .hostHandoff)
        #expect(readOnlyInteraction.waiting?.metadata?.canSkip == false)
    }

    @Test
    func aReplayedBoardCannotAuthorizeAReplacementApprovalOrUndoItsRetry() throws {
        let workflow = ScreenQuestionWorkflow()
        let original = snapshot(makePresence(capability: .writeBack))
        let replacement = snapshot(makePresence(capability: .writeBack, key: "replacement"))
        let projector = AgentTaskBoardProjection()
        let first = projector.makeTaskBoard(from: original)
        let second = projector.makeTaskBoard(from: replacement)
        let card = try #require(first.cards.first)
        let old = try #require(card.interaction)
        let current = try #require(second.cards.first?.interaction)
        func allow(_ interaction: TaskCardInteractionSnapshot, viewed: UInt64) -> ScreenSemanticInteractionAction {
            .init(kind: .submitWaitingOption, taskID: TaskCardInteractionIdentifiers.taskID(for: card.id),
                  snapshotSequence: viewed, waitingID: interaction.waitingID, choices: 1, operationNumber: 5)
        }

        workflow.bindings.record(first, sequence: 7)
        guard case .submit(let obsolete) = workflow.handle(
            allow(old, viewed: 7), snapshot: original, canSubmit: true) else {
            Issue.record("Expected an approval for the original request"); return
        }
        #expect(!workflow.canDispatch(obsolete, snapshot: snapshot(makePresence(capability: .sourceOnly))))
        #expect(!workflow.canDispatch(obsolete, snapshot: replacement))
        workflow.reconcile(with: replacement)
        workflow.bindings.record(second, sequence: 8)
        guard case .rejected = workflow.handle(
            allow(current, viewed: 7), snapshot: replacement, canSubmit: true) else {
            Issue.record("A bitmap from the old board authorized the replacement"); return
        }
        let action = allow(current, viewed: 8)
        guard case .submit(let failed) = workflow.handle(action, snapshot: replacement, canSubmit: true) else {
            Issue.record("Expected a decision for the replacement request"); return
        }
        #expect(workflow.releaseSubmission(failed))
        guard case .submit(let retry) = workflow.handle(action, snapshot: replacement, canSubmit: true) else {
            Issue.record("Expected a retry after the write failed"); return
        }
        #expect(!workflow.releaseSubmission(failed))
        #expect(workflow.canDispatch(retry, snapshot: replacement))
        workflow.reset()
        #expect(!workflow.canDispatch(retry, snapshot: replacement))
        workflow.bindings.record(second, sequence: 8)
        guard case .rejected = workflow.handle(action, snapshot: replacement, canSubmit: true) else {
            Issue.record("Reconnecting repeated a decision awaiting a receipt"); return
        }
    }

    private func snapshot(_ presence: AgentPresence) -> AgentMonitorSnapshot {
        AgentMonitorSnapshot(presences: [presence.id: presence])
    }

    private func makePresence(capability: UserInputResponseCapability, key: String = "approval") -> AgentPresence {
        let now = Date(timeIntervalSince1970: 1_785_000_000)
        let sessionID = SessionID(product: .codex, productSessionID: "screen-approval")
        let turnID = TurnID(sessionID: sessionID, turnKey: "turn")
        let request = ApprovalRequest(
            id: UserInputID(turnID: turnID, kind: .approval, requestKey: key),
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
