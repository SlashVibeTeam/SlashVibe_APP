import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeApplication
@testable import SlashVibeDeviceProtocols

@MainActor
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
        let options = try #require(AgentMonitorDisplayProjection.answerOptions(for: question))
        let reordered = QuestionItem(id: question.id, text: question.text,
                                     answerMode: .singleChoice(options: Array(options.reversed())))
        let originalID = AgentMonitorDisplayProjection.waitingID(for: question, cardID: "card")
        #expect(AgentMonitorDisplayProjection.waitingID(for: reordered, cardID: "card") != originalID)
    }

    private func card(
        _ snapshot: AgentMonitorSnapshot,
        workflow: ScreenQuestionWorkflow
    ) throws -> TaskCardSnapshot {
        try #require(AgentMonitorDisplayProjection().makeTaskBoard(
            from: snapshot,
            questionProgressByCardID: workflow.questionProgressByCardID
        ).cards.first)
    }

    private func select(
        _ option: TaskCardInteractionOptionSnapshot,
        on card: TaskCardSnapshot,
        workflow: ScreenQuestionWorkflow,
        snapshot: AgentMonitorSnapshot
    ) throws -> ScreenQuestionWorkflow.Result {
        let interaction = try #require(card.interaction)
        let taskID = TaskCardInteractionIdentifiers.taskID(for: card.id)
        if option.kind == .navigationBack {
            return workflow.handlePreviousQuestion(
                taskID: taskID, waitingID: interaction.waitingID,
                renderedInteraction: interaction, snapshot: snapshot, previousOrder: [])
        }
        return workflow.handleWaitingSelection(
            taskID: taskID, waitingID: interaction.waitingID,
            selection: [option.id], dictationRound: nil,
            renderedInteraction: interaction, snapshot: snapshot, previousOrder: [])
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

        guard case .mutated(let staged) = try select(firstInteraction.options[0], on: current,
                                                     workflow: workflow, snapshot: source),
              staged.submission == nil else {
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
        guard case .mutated = try select(back, on: current, workflow: workflow, snapshot: source) else {
            Issue.record("Expected a return to the previous question"); return
        }
        current = try card(source, workflow: workflow)
        #expect(current.interaction?.question == "Question 0")
        let draft = try #require(current.interaction?.waiting?.draft)
        #expect(draft.selectedOptionIDs == [firstInteraction.options[0].id])
        #expect(draft.other == nil)

        // Advance as-is; the draft is not lost.
        guard case .mutated(let advanced) = try select(
            try #require(current.interaction?.options[0]),
            on: current, workflow: workflow, snapshot: source),
              advanced.submission == nil else {
            Issue.record("Expected the staged answer to advance again"); return
        }
        current = try card(source, workflow: workflow)
        guard case .mutated(let submitted) = try select(
            try #require(current.interaction?.options[1]),
            on: current, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the whole group to submit"); return
        }
        let submission = try #require(submitted.submission)
        #expect(submission.value.answers.map(\.questionID.questionKey) == ["q0", "q1"])

        // Retry after an upstream failure: the whole group of drafts and the cursor are kept.
        #expect(workflow.releaseSubmission(cardID: submission.cardID, request: submission.request))
        guard case .mutated(let retried) = try select(
            try #require(current.interaction?.options[1]),
            on: current, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the retry to submit again"); return
        }
        #expect(retried.submission?.value.answers.map(\.questionID.questionKey) == ["q0", "q1"])
    }

    @Test
    func multipleChoiceSubmitsEverySelectedOptionInOneAnswer() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot(multipleChoice: true)
        let current = try card(source, workflow: workflow)
        let interaction = try #require(current.interaction)
        #expect(interaction.waiting?.questionType == .multipleChoice)
        #expect(interaction.waiting?.rightAction == .submitQuestion)

        guard case .mutated(let mutation) = workflow.handleWaitingSelection(
            taskID: TaskCardInteractionIdentifiers.taskID(for: current.id),
            waitingID: interaction.waitingID,
            selection: [interaction.options[0].id, interaction.options[1].id],
            dictationRound: nil,
            renderedInteraction: interaction,
            snapshot: source,
            previousOrder: []) else {
            Issue.record("Expected a multiple-choice submission"); return
        }
        let submission = try #require(mutation.submission)
        #expect(submission.value.answers.count == 1)
        #expect(submission.value.answers[0].value == .multipleChoice(
            optionIDs: [
                QuestionOptionID(
                    questionID: QuestionID(
                        requestID: submission.value.requestID,
                        questionKey: "q0"),
                    optionKey: "yes"),
                QuestionOptionID(
                    questionID: QuestionID(
                        requestID: submission.value.requestID,
                        questionKey: "q0"),
                    optionKey: "no"),
            ],
            freeformText: nil))
        // Block duplicate submissions until the snapshot observes the answer.
        guard case .rejected = workflow.handleWaitingSelection(
            taskID: TaskCardInteractionIdentifiers.taskID(for: current.id),
            waitingID: interaction.waitingID,
            selection: [interaction.options[0].id],
            dictationRound: nil,
            renderedInteraction: interaction,
            snapshot: source,
            previousOrder: []) else {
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

        guard case .rejected = workflow.handleWaitingSelection(
            taskID: TaskCardInteractionIdentifiers.taskID(for: current.id),
            waitingID: interaction.waitingID,
            selection: [other.id],
            dictationRound: nil,
            renderedInteraction: interaction,
            snapshot: source,
            previousOrder: []) else {
            Issue.record("Other without a dictation round must be rejected"); return
        }
        // There is a round but the host has no matching dictation result: reply "round unavailable", and the device stays on this question to dictate again.
        guard case .staleDictationRound = workflow.handleWaitingSelection(
            taskID: TaskCardInteractionIdentifiers.taskID(for: current.id),
            waitingID: interaction.waitingID,
            selection: [other.id],
            dictationRound: 19,
            renderedInteraction: interaction,
            snapshot: source,
            previousOrder: []) else {
            Issue.record("An unknown dictation round must be reported as stale"); return
        }
    }

    @Test
    func aSkippedBlockingQuestionOpensMacWithOnlyConfirmedAnswers() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot(blocking: true)
        let first = try card(source, workflow: workflow)
        guard case .mutated(let skipped) = try skip(first, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the first question to be skipped")
            return
        }
        #expect(skipped.submission == nil)
        #expect(skipped.completion == nil)
        let second = try card(source, workflow: workflow)
        let interaction = try #require(second.interaction)
        #expect(interaction.waiting?.metadata?.index == 2)
        #expect(interaction.waiting?.metadata?.total == 2)

        guard case .mutated(let edited) = try select(
            interaction.options[1], on: second, workflow: workflow, snapshot: source) else {
            Issue.record("Expected to complete the unfinished group on Mac")
            return
        }
        let completion = try #require(edited.completion)
        #expect(edited.submission == nil)
        #expect(completion.answers.map(\.questionID.questionKey) == ["q1"])
        let completing = try card(source, workflow: workflow)
        #expect(completing.interaction?.waiting?.metadata?.completingOnMac == true)

        // The Mac panel can stay open even if Screen reconnects. Closing it resumes the saved draft.
        workflow.reset()
        #expect(workflow.cancelCompletion(completion.request.id))
        let resumed = try card(source, workflow: workflow)
        #expect(resumed.interaction?.waiting?.draft?.selectedOptionIDs == [interaction.options[1].id])
        #expect(resumed.interaction?.waiting?.metadata?.completingOnMac == false)
    }

    @Test
    func skippedAsynchronousQuestionIsOfferedOnMacAfterTheNextAnswerIsObserved() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot()
        let first = try card(source, workflow: workflow)
        guard case .mutated = try skip(first, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the first question to be skipped")
            return
        }
        let second = try card(source, workflow: workflow)
        let option = try #require(second.interaction?.options.first)
        guard case .mutated(let edited) = try select(
            option, on: second, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the second question to submit separately")
            return
        }
        #expect(edited.completion == nil)
        #expect(edited.submission?.value.answers.map(\.questionID.questionKey) == ["q1"])
        #expect(workflow.reconcile(with: source).isEmpty)
        let observed = snapshot(answered: [1])
        let completions = workflow.reconcile(with: observed)
        #expect(completions.count == 1)
        #expect(completions.first?.answers.isEmpty == true)
        #expect(completions.first?.answeredQuestions.keys.map(\.questionKey) == ["q1"])
        let completing = try card(observed, workflow: workflow)
        #expect(completing.interaction?.question == "Question 0")
        #expect(completing.interaction?.waiting?.metadata?.completingOnMac == true)
        #expect(workflow.reconcile(with: observed).isEmpty)
        let requestID = try #require(completions.first?.request.id)
        #expect(workflow.cancelCompletion(requestID))
        let resumed = try card(observed, workflow: workflow)
        let resumedInteraction = try #require(resumed.interaction)
        #expect(resumedInteraction.question == "Question 0")
        #expect(resumedInteraction.waiting?.metadata?.completingOnMac == false)
        guard case .mutated(let answered) = try select(
            resumedInteraction.options[0], on: resumed, workflow: workflow, snapshot: observed) else {
            Issue.record("Expected Screen to answer the skipped question after closing the Mac panel")
            return
        }
        #expect(answered.submission?.value.answers.map(\.questionID.questionKey) == ["q0"])
    }

    @Test
    func unconfirmedOtherDictationDoesNotAnswerASkippedQuestion() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot(blocking: true)
        let first = try card(source, workflow: workflow)
        let firstInteraction = try #require(first.interaction)
        let other = try #require(firstInteraction.options.first(where: { $0.kind == .other }))
        let staged = workflow.stageOtherDictation(
            taskID: TaskCardInteractionIdentifiers.taskID(for: first.id),
            waitingID: firstInteraction.waitingID, optionID: other.id,
            round: 5, text: "Unconfirmed speech", snapshot: source)
        #expect(staged)
        guard case .mutated = try skip(first, workflow: workflow, snapshot: source) else {
            Issue.record("Expected an unconfirmed dictation to leave the question skippable")
            return
        }
        let second = try card(source, workflow: workflow)
        guard case .mutated(let skipped) = try skip(second, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the incomplete group to move to Mac")
            return
        }
        #expect(skipped.completion?.answers.isEmpty == true)
        #expect(skipped.submission == nil)
    }

    @Test(.bug(id: "waiting-back-then-skip"))
    func skippingAnEarlierAnswerAfterBackLeavesItForMac() throws {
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
        guard case .mutated(let result) = try select(
            try #require(last.interaction?.options[1]), on: last, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the missing question to open on Mac"); return
        }
        #expect(result.submission == nil)
        #expect(result.completion?.answers.map(\.questionID.questionKey) == ["q1"])
    }

    @Test(.bug(id: "waiting-retry-draft-and-skip"))
    func aFailedGroupRestoresTheLastAnswerUntilExplicitlySkipped() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot(blocking: true, multipleChoice: true)
        let first = try card(source, workflow: workflow)
        _ = try select(try #require(first.interaction?.options.first), on: first, workflow: workflow, snapshot: source)
        let last = try card(source, workflow: workflow)
        let interaction = try #require(last.interaction)
        let selection = Set(interaction.options.prefix(2).map(\.id))
        guard case .mutated(let attempt) = workflow.handleWaitingSelection(
            taskID: TaskCardInteractionIdentifiers.taskID(for: last.id), waitingID: interaction.waitingID,
            selection: selection, dictationRound: nil, renderedInteraction: interaction,
            snapshot: source, previousOrder: []) else {
            Issue.record("Expected the complete group to submit"); return
        }
        let submission = try #require(attempt.submission)
        #expect(workflow.releaseSubmission(cardID: last.id, request: submission.request))
        let reopened = try card(source, workflow: workflow)
        #expect(reopened.interaction?.waiting?.draft?.selectedOptionIDs == selection)
        #expect(reopened.interaction?.waiting?.metadata?.canSkip == true)
        guard case .mutated(let skipped) = try skip(reopened, workflow: workflow, snapshot: source) else {
            Issue.record("Failed submission must allow skip"); return
        }
        #expect(skipped.submission == nil)
        #expect(skipped.completion?.answers.map(\.questionID.questionKey) == ["q0"])
        #expect(workflow.cancelCompletion(submission.request.id))
        let resumed = try card(source, workflow: workflow)
        #expect(resumed.interaction?.waiting?.draft == nil)
    }

    @Test(.bug(id: "waiting-async-retry-draft"))
    func failedAsyncOtherRestoresItsOwnRoundAndDoesNotFillASkippedQuestion() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot(answered: [0])
        let current = try card(source, workflow: workflow)
        let interaction = try #require(current.interaction)
        let task = TaskCardInteractionIdentifiers.taskID(for: current.id)
        let other = try #require(interaction.options.first { $0.kind == .other })
        #expect(workflow.stageOtherDictation(
            taskID: task, waitingID: interaction.waitingID, optionID: other.id, round: 17,
            text: "Offline", snapshot: source))
        guard case .mutated(let attempt) = workflow.handleWaitingSelection(
            taskID: task, waitingID: interaction.waitingID, selection: [other.id], dictationRound: 17,
            renderedInteraction: interaction, snapshot: source, previousOrder: []) else {
            Issue.record("Expected an async answer"); return
        }
        let submission = try #require(attempt.submission)
        #expect(workflow.releaseSubmission(cardID: current.id, request: submission.request))
        let reopened = try card(source, workflow: workflow)
        #expect(reopened.interaction?.waiting?.draft?.other == TaskCardOtherDraft(round: 17, text: "Offline"))
        guard case .mutated(let result) = try skip(reopened, workflow: workflow, snapshot: source) else {
            Issue.record("Expected the last async question to move to Mac"); return
        }
        #expect(result.completion?.answers.isEmpty == true)
        #expect(result.completion?.answeredQuestions.count == 1)
    }

    @Test(.bug(id: "waiting-async-late-receipt"))
    func aLateReceiptCannotApplyAFailedAnswerToTheNextQuestion() throws {
        let workflow = ScreenQuestionWorkflow()
        let source = snapshot()
        let first = try card(source, workflow: workflow)
        let option = try #require(first.interaction?.options.first)
        guard case .mutated(let attempt) = try select(option, on: first, workflow: workflow, snapshot: source),
              let submission = attempt.submission else {
            Issue.record("Expected an async submission"); return
        }
        #expect(workflow.releaseSubmission(cardID: first.id, request: submission.request))
        let observed = snapshot(answered: [0])
        #expect(workflow.reconcile(with: observed).isEmpty)
        let next = try card(observed, workflow: workflow)
        #expect(next.interaction?.question == "Question 1")
        #expect(next.interaction?.waiting?.draft == nil)
        guard case .mutated(let skipped) = try skip(next, workflow: workflow, snapshot: observed) else {
            Issue.record("Expected to complete the remaining question on Mac"); return
        }
        #expect(skipped.completion?.answers.isEmpty == true)
    }

    private func skip(
        _ card: TaskCardSnapshot,
        workflow: ScreenQuestionWorkflow,
        snapshot: AgentMonitorSnapshot
    ) throws -> ScreenQuestionWorkflow.Result {
        let interaction = try #require(card.interaction)
        return workflow.handleSkipQuestion(
            taskID: TaskCardInteractionIdentifiers.taskID(for: card.id),
            waitingID: interaction.waitingID,
            renderedInteraction: interaction, snapshot: snapshot, previousOrder: [])
    }
}
