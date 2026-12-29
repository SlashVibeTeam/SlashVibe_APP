import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeApplication
@testable import SlashVibeDeviceProtocols

@Suite
struct ScreenQuestionWorkflowTests {
    private func snapshot(
        blocking: Bool = false,
        answered: [Int] = [],
        multipleChoice: Bool = false
    ) -> AgentMonitorSnapshot {
        let now = Date(timeIntervalSince1970: 1_785_000_000)
        let session = SessionID(product: .codex, productSessionID: "waiting-regression")
        let turn = TurnID(sessionID: session, turnKey: "turn")
        let requestID = UserInputID(turnID: turn, kind: .question, requestKey: "request")
        let questions = (0..<2).map { index in
            let id = QuestionID(requestID: requestID, questionKey: "q\(index)")
            let options = [
                QuestionOption(id: QuestionOptionID(questionID: id, optionKey: "yes"), label: "Yes"),
                QuestionOption(id: QuestionOptionID(questionID: id, optionKey: "no"), label: "No"),
                QuestionOption(id: QuestionOptionID(questionID: id, optionKey: "custom"),
                               label: "Other", allowsFreeform: true),
            ]
            return QuestionItem(
                id: id, text: "Question \(index)",
                answerMode: multipleChoice ? .multipleChoice(options: options) : .singleChoice(options: options))
        }
        let request = QuestionRequest(
            id: requestID, requestedAt: now,
            anchor: blocking ? .toolActivity(key: requestID.requestKey) : .assistantMessage(key: requestID.requestKey),
            responseCapability: .writeBack, prompt: QuestionPrompt(questions: questions)
        )
        var activity = UserInputActivity(request: .question(request))
        for index in answered { activity.recordQuestionAnswers([questions[index].id: "Already answered on Mac"], at: now) }
        let presence = AgentPresence(
            session: SessionDescriptor(id: session, title: "Waiting regression"),
            turns: [turn: Turn(id: turn, startedAt: now,
                                   activityLog: TurnActivityLog(turnID: turn, activities: [.userInput(activity)]),
                                   state: .working(lastActivityAt: now))]
        )
        return AgentMonitorSnapshot(presences: [session: presence])
    }

    @Test
    func reusingAProviderQuestionKeyCannotReuseTheBitmapAfterReordering() throws {
        let request = try #require(snapshot(blocking: true).presences.values.first?.inputInbox.nextQuestion)
        let question = try #require(request.prompt.questions.first)
        let options = try #require(AgentTaskBoardProjection.answerOptions(for: question))
        let reordered = QuestionItem(id: question.id, text: question.text,
                                     answerMode: .singleChoice(options: Array(options.reversed())))
        let originalID = AgentTaskBoardProjection.waitingID(for: question, cardID: "card")
        #expect(AgentTaskBoardProjection.waitingID(for: reordered, cardID: "card") != originalID)
    }

    private func card(
        _ snapshot: AgentMonitorSnapshot,
        workflow: ScreenQuestionWorkflow,
        snapshotNumber: UInt64 = 1
    ) throws -> TaskCardSnapshot {
        let board = AgentTaskBoardProjection().makeTaskBoard(
            from: snapshot, questionProgressByCardID: workflow.questionProgressByCardID)
        workflow.bindings.record(board, sequence: snapshotNumber)
        return try #require(board.cards.first)
    }

    private func select(
        _ option: TaskCardInteractionOptionSnapshot,
        on card: TaskCardSnapshot,
        workflow: ScreenQuestionWorkflow,
        snapshot: AgentMonitorSnapshot,
        round: UInt32? = nil
    ) throws -> ScreenQuestionWorkflow.Result {
        let interaction = try #require(card.interaction)
        let taskID = TaskCardInteractionIdentifiers.taskID(for: card.id)
        return workflow.handle(.init(
            kind: .submitWaitingOption, optionKind: option.kind, taskID: taskID,
            snapshotSequence: 1, waitingID: interaction.waitingID, optionID: option.id,
            dictationRound: round), snapshot: snapshot, canSubmit: true)
    }

    @Test
    func blockingGroupStagesAnswersRestoresDraftAndSubmitsOnce() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot(blocking: true)
        var current = try card(source, workflow: workflow)
        let firstInteraction = try #require(current.interaction)
        #expect(firstInteraction.waiting?.rightAction == .nextQuestion)
        #expect(firstInteraction.waiting?.allowsPreviousQuestion == false)
        #expect(firstInteraction.waiting?.draft == nil)

        guard case .changed = try select(
            firstInteraction.options[0], on: current, workflow: workflow, snapshot: source) else {
            Issue.record("Expected a staged answer without submission"); return
        }
        current = try card(source, workflow: workflow)
        #expect(current.interaction?.question == "Question 1")
        #expect(current.interaction?.waiting?.rightAction == .submitGroup)
        #expect(current.interaction?.waiting?.allowsPreviousQuestion == true)
        #expect(current.interaction?.waiting?.draft == nil)

        // Back to the previous question: the answer is kept as a draft and sent down with field 8.
        let back = try #require(current.interaction?.options.last)
        #expect(back.kind == .navigationBack)
        guard case .changed = try select(back, on: current, workflow: workflow, snapshot: source) else {
            Issue.record("Expected a return to the previous question"); return
        }
        current = try card(source, workflow: workflow)
        #expect(current.interaction?.question == "Question 0")
        let draft = try #require(current.interaction?.waiting?.draft)
        #expect(draft.selectedOptionIDs == [firstInteraction.options[0].id])
        #expect(draft.other == nil)

        // Advance as-is; the draft is not lost.
        guard case .changed = try select(
            try #require(current.interaction?.options[0]),
            on: current, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the staged answer to advance again"); return
        }
        current = try card(source, workflow: workflow)
        guard case .submit(let submission) = try select(
            try #require(current.interaction?.options[1]),
            on: current, workflow: workflow, snapshot: source),
              case .question(_, let answer) = submission.value else {
            Issue.record("Expected the whole group to submit"); return
        }
        #expect(answer.answers.map(\.questionID.questionKey) == ["q0", "q1"])

        // Retry after an upstream failure: the whole group of drafts and the cursor are kept.
        #expect(workflow.releaseSubmission(submission))
        guard case .submit(let retried) = try select(
            try #require(current.interaction?.options[1]),
            on: current, workflow: workflow, snapshot: source),
              case .question(_, let retry) = retried.value else {
            Issue.record("Expected the retry to submit again"); return
        }
        #expect(retry.answers.map(\.questionID.questionKey) == ["q0", "q1"])
    }

    @Test
    func multipleChoiceSubmitsEverySelectedOptionInOneAnswer() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot(multipleChoice: true)
        let current = try card(source, workflow: workflow)
        let interaction = try #require(current.interaction)
        #expect(interaction.waiting?.questionType == .multipleChoice)
        #expect(interaction.waiting?.rightAction == .submitQuestion)

        guard case .submit(let attempt) = workflow.handle(.init(
            kind: .submitWaitingOption, taskID: TaskCardInteractionIdentifiers.taskID(for: current.id),
            snapshotSequence: 1, waitingID: interaction.waitingID, choices: 3, operationNumber: 1
        ), snapshot: source, canSubmit: true),
              case .question(_, let submission) = attempt.value else {
            Issue.record("Expected a multiple-choice submission"); return
        }
        #expect(workflow.canDispatch(attempt, snapshot: source))
        #expect(submission.answers.count == 1)
        #expect(submission.answers[0].value == .multipleChoice(
            optionIDs: [
                QuestionOptionID(
                    questionID: QuestionID(
                        requestID: submission.requestID,
                        questionKey: "q0"),
                    optionKey: "yes"),
                QuestionOptionID(
                    questionID: QuestionID(
                        requestID: submission.requestID,
                        questionKey: "q0"),
                    optionKey: "no"),
            ],
            freeformText: nil))
        // Block duplicate submissions until the snapshot observes the answer.
        guard case .rejected = try select(
            interaction.options[0], on: current, workflow: workflow, snapshot: source) else {
            Issue.record("A submission awaiting observation must reject duplicates"); return
        }
    }

    @Test
    func otherWithoutAStagedDictationRoundIsRejected() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot()
        let current = try card(source, workflow: workflow)
        let interaction = try #require(current.interaction)
        let other = try #require(interaction.options.first { $0.kind == .other })

        guard case .rejected = try select(other, on: current, workflow: workflow, snapshot: source) else {
            Issue.record("Other without a dictation round must be rejected"); return
        }
        // There is a round but the host has no matching dictation result: reply "round unavailable", and the device stays on this question to dictate again.
        guard case .staleDictationRound = try select(
            other, on: current, workflow: workflow, snapshot: source, round: 19) else {
            Issue.record("An unknown dictation round must be reported as stale"); return
        }
    }

    @Test
    func answeringTheFirstGapSubmitsTheGroupInOriginalOrder() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot(blocking: true)
        let first = try card(source, workflow: workflow)
        guard case .changed = try skip(first, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the first question to be skipped")
            return
        }
        let second = try card(source, workflow: workflow)
        let interaction = try #require(second.interaction)
        #expect(interaction.waiting?.metadata?.index == 2)
        #expect(interaction.waiting?.metadata?.total == 2)

        guard case .changed = try select(
            interaction.options[1], on: second, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the missing question to return to Screen")
            return
        }
        let resumed = try card(source, workflow: workflow)
        let gap = try #require(resumed.interaction)
        #expect(gap.question == "Question 0")
        #expect(gap.waiting?.metadata?.completingOnMac == false)
        #expect(gap.waiting?.metadata?.canSkip == false)
        #expect(gap.waiting?.rightAction == .submitGroup)
        guard case .submit(let final) = try select(
            gap.options[0], on: resumed, workflow: workflow, snapshot: source),
              case .question(_, let submission) = final.value else {
            Issue.record("Expected the completed group to submit")
            return
        }
        let answers = submission.answers
        #expect(answers.map(\.questionID.questionKey) == ["q0", "q1"])
        let choices = answers.compactMap { answer -> String? in
            guard case .singleChoice(let id, _) = answer.value else { return nil }
            return id.optionKey
        }
        #expect(choices == ["yes", "no"])
    }

    @Test
    func skippedAsyncQuestionReturnsToScreenAfterTheNextAnswerIsObserved() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot()
        let first = try card(source, workflow: workflow)
        guard case .changed = try skip(first, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the first question to be skipped")
            return
        }
        let second = try card(source, workflow: workflow)
        let option = try #require(second.interaction?.options.first)
        guard case .submit(let edited) = try select(
            option, on: second, workflow: workflow, snapshot: source),
              case .question(_, let submission) = edited.value else {
            Issue.record("Expected the second question to submit separately")
            return
        }
        #expect(submission.answers.map(\.questionID.questionKey) == ["q1"])
        workflow.reconcile(with: source)
        let pending = try card(source, workflow: workflow)
        #expect(pending.interaction?.question == "Question 1")
        let observed = snapshot(answered: [1])
        workflow.reconcile(with: observed)
        let resumed = try card(observed, workflow: workflow)
        let resumedInteraction = try #require(resumed.interaction)
        #expect(resumedInteraction.question == "Question 0")
        #expect(resumedInteraction.waiting?.metadata?.completingOnMac == false)
        guard case .submit(let answered) = try select(
            resumedInteraction.options[0], on: resumed, workflow: workflow, snapshot: observed),
              case .question(_, let final) = answered.value else {
            Issue.record("Expected Screen to answer the skipped question")
            return
        }
        #expect(final.answers.map(\.questionID.questionKey) == ["q0"])
    }

    @Test
    func unconfirmedOtherDictationDoesNotAnswerASkippedQuestion() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot(blocking: true)
        let first = try card(source, workflow: workflow)
        let firstInteraction = try #require(first.interaction)
        let other = try #require(firstInteraction.options.first(where: { $0.kind == .other }))
        let candidate = USBInputReport.OtherCandidate(waitingID: firstInteraction.waitingID, optionID: other.id, round: 5)
        let target = try #require(workflow.otherTarget(for: candidate, snapshot: source))
        #expect(workflow.stageOtherDictation(candidate, for: target, text: "Unconfirmed speech", snapshot: source))
        guard case .changed = try skip(first, workflow: workflow, snapshot: source) else {
            Issue.record("Expected an unconfirmed dictation to leave the question skippable")
            return
        }
        #expect(workflow.otherTarget(for: candidate, snapshot: source) == nil)
        let second = try card(source, workflow: workflow, snapshotNumber: 2)
        guard case .changed = try skip(second, workflow: workflow, snapshot: source) else {
            Issue.record("Expected to wrap to the first question")
            return
        }
        let resumed = try card(source, workflow: workflow, snapshotNumber: 3)
        #expect(resumed.interaction?.question == "Question 0")
        #expect(resumed.interaction?.waiting?.draft == nil)
        #expect(!workflow.stageOtherDictation(candidate, for: target, text: "Late answer", snapshot: source))
        guard case .staleDictationRound = try select(
            other, on: resumed, workflow: workflow, snapshot: source, round: 5) else {
            Issue.record("A skipped recording became available after returning to the question"); return
        }
    }

    @Test(.bug(id: "waiting-back-then-skip"))
    func skippingAnEarlierAnswerAfterBackReturnsToItWithoutTheOldDraft() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot(blocking: true)
        func shown() throws -> TaskCardSnapshot {
            try card(source, workflow: workflow)
        }
        let first = try shown()
        _ = try select(try #require(first.interaction?.options.first), on: first, workflow: workflow, snapshot: source)
        let second = try shown()
        _ = try select(try #require(second.interaction?.options.last), on: second, workflow: workflow, snapshot: source)
        let previous = try shown()
        #expect(previous.interaction?.waiting?.draft != nil)
        _ = try skip(previous, workflow: workflow, snapshot: source)
        let last = try shown()
        guard case .changed = try select(
            try #require(last.interaction?.options[1]), on: last, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the missing question to return to Screen"); return
        }
        let gap = try shown()
        #expect(gap.interaction?.question == "Question 0")
        #expect(gap.interaction?.waiting?.draft == nil)
    }

    @Test(.bug(id: "waiting-retry-draft-and-skip"))
    func aFailedGroupRestoresTheLastAnswerForRetry() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot(blocking: true, multipleChoice: true)
        let first = try card(source, workflow: workflow)
        _ = try select(try #require(first.interaction?.options.first), on: first, workflow: workflow, snapshot: source)
        let last = try card(source, workflow: workflow)
        let interaction = try #require(last.interaction)
        let selection = Set(interaction.options.prefix(2).map(\.id))
        guard case .submit(let submission) = workflow.handle(.init(
            kind: .submitWaitingOption, taskID: TaskCardInteractionIdentifiers.taskID(for: last.id),
            snapshotSequence: 1, waitingID: interaction.waitingID, choices: 3, operationNumber: 2
        ), snapshot: source, canSubmit: true) else {
            Issue.record("Expected the complete group to submit"); return
        }
        #expect(workflow.releaseSubmission(submission))
        let reopened = try card(source, workflow: workflow)
        #expect(reopened.interaction?.waiting?.draft?.selectedOptionIDs == selection)
        #expect(reopened.interaction?.waiting?.metadata?.canSkip == false)
        guard case .rejected = try skip(reopened, workflow: workflow, snapshot: source) else {
            Issue.record("No other unanswered question is available")
            return
        }
        let retry = try card(source, workflow: workflow)
        #expect(retry.interaction?.waiting?.draft?.selectedOptionIDs == selection)
    }

    @Test(.bug(id: "waiting-async-retry-draft"))
    func failedAsyncOtherRestoresItsOwnRoundForTheOnlyRemainingQuestion() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot(answered: [0])
        let current = try card(source, workflow: workflow)
        let interaction = try #require(current.interaction)

        let other = try #require(interaction.options.first { $0.kind == .other })
        let candidate = USBInputReport.OtherCandidate(waitingID: interaction.waitingID, optionID: other.id, round: 17)
        let target = try #require(workflow.otherTarget(for: candidate, snapshot: source))
        #expect(workflow.stageOtherDictation(candidate, for: target, text: "Offline", snapshot: source))
        guard case .submit(let submission) = try select(
            other, on: current, workflow: workflow, snapshot: source, round: 17) else {
            Issue.record("Expected an async answer"); return
        }
        #expect(workflow.releaseSubmission(submission))
        let reopened = try card(source, workflow: workflow)
        #expect(reopened.interaction?.waiting?.draft?.other == TaskCardOtherDraft(round: 17, text: "Offline"))
        #expect(reopened.interaction?.waiting?.metadata?.canSkip == false)
    }

    @Test(.bug(id: "waiting-async-late-receipt"))
    func aLateReceiptCannotApplyAFailedAnswerToTheNextQuestion() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot()
        let first = try card(source, workflow: workflow)
        let option = try #require(first.interaction?.options.first)
        guard case .submit(let submission) = try select(option, on: first, workflow: workflow, snapshot: source) else {
            Issue.record("Expected an async submission"); return
        }
        #expect(workflow.releaseSubmission(submission))
        let observed = snapshot(answered: [0])
        workflow.reconcile(with: observed)
        let next = try card(observed, workflow: workflow)
        #expect(next.interaction?.question == "Question 1")
        #expect(next.interaction?.waiting?.draft == nil)
        #expect(next.interaction?.waiting?.metadata?.canSkip == false)
    }

    @Test(.bug(id: "waiting-async-late-write-failure"))
    func aLateFailureForAnObservedAnswerCannotReopenTheNextQuestionForDuplicateSubmission() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot()
        let first = try card(source, workflow: workflow)
        let option = try #require(first.interaction?.options.first)
        guard case .submit(let firstSubmission) = try select(
            option, on: first, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the first answer to submit"); return
        }

        let observed = snapshot(answered: [0])
        workflow.reconcile(with: observed)
        let next = try card(observed, workflow: workflow)
        let secondOption = try #require(next.interaction?.options.first)
        guard case .submit(let secondSubmission) = try select(
            secondOption, on: next, workflow: workflow, snapshot: observed) else {
            Issue.record("Expected the second answer to submit"); return
        }
        #expect(!workflow.canDispatch(firstSubmission, snapshot: observed))
        #expect(!workflow.releaseSubmission(firstSubmission))
        #expect(workflow.canDispatch(secondSubmission, snapshot: observed))
        guard case .rejected = try select(secondOption, on: next, workflow: workflow, snapshot: observed) else {
            Issue.record("A late failure allowed the second answer to be sent twice"); return
        }
    }

    private func skip(
        _ card: TaskCardSnapshot,
        workflow: ScreenQuestionWorkflow,
        snapshot: AgentMonitorSnapshot
    ) throws -> ScreenQuestionWorkflow.Result {
        let interaction = try #require(card.interaction)
        return workflow.handle(.init(
            kind: .skipQuestion, taskID: TaskCardInteractionIdentifiers.taskID(for: card.id),
            snapshotSequence: 1, waitingID: interaction.waitingID), snapshot: snapshot, canSubmit: true)
    }
}
