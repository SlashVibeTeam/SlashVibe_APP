import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Answer progress for a question on the Screen. A synchronous question is staged question by question and submitted as a whole group; an asynchronous question is submitted question by question.
/// The submit semantics are overwrite writes: the bitmap overwrites the current question's staged answer, then by position decides whether to advance or submit the whole group.
@MainActor
final class ScreenQuestionWorkflow {
    struct Submission {
        let cardID: String
        let request: QuestionRequest
        let value: QuestionSubmission
    }

    struct Mutation {
        let rebuildReason: String
        let message: String?
        let level: LogLevel
        let submission: Submission?
        var completion: ScreenQuestionCompletion? = nil
    }

    enum Result {
        /// Explicit failure: the device receives `0x28` result 0, and the simulated screen only logs.
        case rejected(String)
        /// The Other dictation round referenced by the submission is no longer available: the device receives `0x28` result 2 and stays on this question to dictate again.
        case staleDictationRound(String)
        case mutated(Mutation)
    }

    private struct Target {
        let cardID: String
        let presence: AgentPresence
        let request: QuestionRequest
    }

    private var progressByCardID: [String: ScreenQuestionProgress] = [:]

    var questionProgressByCardID: [String: ScreenQuestionProgress] { progressByCardID }

    func reset() {
        // Reconnecting cannot revoke an active Mac form or make an upstream write safe to repeat.
        progressByCardID = progressByCardID.filter {
            $0.value.completingOnMac || $0.value.submissionInFlight
        }
        for key in progressByCardID.keys {
            progressByCardID[key]?.otherDictation.removeAll()
        }
    }

    /// Retire a resolved request. An asynchronous answer only retires its own write, and previously
    /// skipped questions remain pending until they are filled or the request expires.
    func reconcile(with snapshot: AgentMonitorSnapshot) -> [ScreenQuestionCompletion] {
        var completions: [ScreenQuestionCompletion] = []
        for (cardID, var progress) in progressByCardID {
            guard let presence = snapshot.presences[progress.request.id.sessionID],
                  presence.currentMainTurn != nil,
                  presence.inputInbox.nextQuestion == progress.request else {
                progressByCardID[cardID] = nil
                continue
            }
            let observed = presence.inputInbox.questionAnswers[progress.request.id] ?? [:]
            if progress.completingOnMac, progress.completionAnsweredQuestions != observed {
                cancelCompletion(progress.request.id)
                continue
            }
            guard !progress.request.anchor.isBlocking,
                  let submitted = progress.awaitingAsyncAnswer ?? progress.draftShown?.answer.questionID,
                  observed[submitted] != nil else { continue }
            progress.awaitingAsyncAnswer = nil
            progress.submissionInFlight = false
            progress.stagedAnswers.removeValue(forKey: submitted)
            progress.draftShown = nil
            progress.skippedQuestionIDs.subtract(observed.keys)
            if !progress.skippedQuestionIDs.isEmpty,
               AgentMonitorDisplayProjection.answerableQuestion(
                   in: progress.request, inbox: presence.inputInbox, cursor: progress.cursor,
                   cardID: cardID, skipping: progress.skippedQuestionIDs) == nil {
                completions.append(progress.prepareCompletion(answeredQuestions: observed))
            }
            progressByCardID[cardID] = progress
        }
        return completions
    }

    func hasSubmissionInFlight(taskID: UInt64) -> Bool {
        progressByCardID.contains { cardID, progress in
            progress.submissionInFlight && TaskCardInteractionIdentifiers.taskID(for: cardID) == taskID
        }
    }

    /// Return editing to Screen after the Mac sheet closes or a presentation could not begin.
    @discardableResult
    func cancelCompletion(_ requestID: UserInputID) -> Bool {
        guard let key = progressByCardID.first(where: { $0.value.request.id == requestID })?.key,
              var progress = progressByCardID[key], progress.completingOnMac else { return false }
        progress.completingOnMac = false
        progress.completionAnsweredQuestions.removeAll()
        progress.skippedQuestionIDs.removeAll()
        if progress.request.anchor.isBlocking {
            progress.moveCursor(to: progress.cursor)
        }
        progressByCardID[key] = progress
        return true
    }

    /// The currently published interaction; compared against the rendering snapshot reported by the device to identify stale actions.
    func currentInteraction(
        forTaskID taskID: UInt64,
        snapshot: AgentMonitorSnapshot,
        previousOrder: [String],
        canRespondToApprovals: Bool = false
    ) -> TaskCardInteractionSnapshot? {
        let board = AgentMonitorDisplayProjection(
            canRespondToApprovals: canRespondToApprovals
        ).makeTaskBoard(
            from: snapshot,
            previousOrder: previousOrder,
            questionProgressByCardID: progressByCardID
        )
        let matches = board.cards.filter {
            TaskCardInteractionIdentifiers.taskID(for: $0.id) == taskID
        }
        guard matches.count == 1 else { return nil }
        return matches[0].interaction
    }

    /// Submit the current question's selection. `selection` is the stable option ID; when Other is chosen, `dictationRound` retrieves the dictation text.
    func handleWaitingSelection(
        taskID: UInt64,
        waitingID: UInt64,
        selection: Set<UInt64>,
        dictationRound: UInt32?,
        renderedInteraction: TaskCardInteractionSnapshot,
        snapshot: AgentMonitorSnapshot,
        previousOrder: [String]
    ) -> Result {
        guard let target = target(
            forTaskID: taskID,
            renderedInteraction: renderedInteraction,
            snapshot: snapshot,
            previousOrder: previousOrder
        ) else {
            return .rejected("rejected Screen waiting option: rendered interaction is stale")
        }
        let existing = progressByCardID[target.cardID]
        guard existing?.request == nil || existing?.request == target.request else {
            return .rejected("rejected Screen waiting option: stale staged request")
        }
        guard existing?.submissionInFlight != true, existing?.completingOnMac != true else {
            return .rejected("rejected Screen waiting option: submission awaiting observation")
        }
        guard renderedInteraction.kind == .waiting,
              renderedInteraction.waitingID == waitingID,
              let current = AgentMonitorDisplayProjection.answerableQuestion(
                  in: target.request,
                  inbox: target.presence.inputInbox,
                  cursor: existing?.cursor ?? 0,
                  cardID: target.cardID,
                  skipping: existing?.skippedQuestionIDs ?? []),
              current.waitingID == waitingID else {
            return .rejected("rejected Screen waiting option: no matching writable question")
        }
        let selectedOptions = current.options.filter { option in
            selection.contains(TaskCardInteractionIdentifiers.optionID(
                waitingID: current.waitingID, optionKey: option.id.optionKey))
        }
        guard selectedOptions.count == selection.count, !selectedOptions.isEmpty else {
            return .rejected("rejected Screen waiting option: unknown option")
        }
        let usesOther = selectedOptions.contains { $0.allowsFreeform }
        let freeformText: String?
        if usesOther {
            guard let round = dictationRound else {
                return .rejected("rejected Screen waiting option: Other requires a dictation round")
            }
            let candidate = existing?.otherDictation[current.question.id]
            let staged = existing?.stagedAnswers[current.question.id]
            if candidate?.round == round {
                freeformText = candidate?.text
            } else if staged?.otherRound == round, let staged {
                freeformText = Self.freeformText(of: staged.answer)
            } else {
                return .staleDictationRound("rejected Screen waiting option: dictation round is stale")
            }
        } else {
            guard dictationRound == nil else {
                return .rejected("rejected Screen waiting option: dictation round without Other")
            }
            freeformText = nil
        }
        guard let answer = Self.answer(
            for: current, selectedOptions: selectedOptions, freeformText: freeformText) else {
            return .rejected("rejected Screen waiting option: invalid answer")
        }

        var progress = existing ?? ScreenQuestionProgress(
            request: target.request, cursor: 0, stagedAnswers: [:], draftShown: nil)
        progress.stagedAnswers[current.question.id] = ScreenQuestionProgress.StagedAnswer(
            answer: answer,
            otherRound: usesOther ? dictationRound : nil)
        progress.otherDictation.removeValue(forKey: current.question.id)
        if target.request.anchor.isBlocking,
           current.index < target.request.prompt.questions.count - 1 {
            progress.moveCursor(to: current.index + 1)
            progressByCardID[target.cardID] = progress
            return .mutated(Mutation(
                rebuildReason: "screen-question-next",
                message: "staged Screen waiting option; advancing to next question",
                level: .info,
                submission: nil))
        }
        if target.request.anchor.isBlocking,
           progress.stagedAnswers.count < target.request.prompt.questions.count {
            let completion = progress.prepareCompletion()
            progressByCardID[target.cardID] = progress
            return .mutated(Mutation(
                rebuildReason: "screen-question-complete-on-mac", message: nil, level: .info,
                submission: nil, completion: completion))
        }
        let answers = target.request.anchor.isBlocking ? progress.confirmedAnswers : [answer]
        guard let submission = try? QuestionSubmission(request: target.request, answers: answers) else {
            return .rejected("rejected Screen waiting option: incomplete submission")
        }
        progress.submissionInFlight = true
        if !target.request.anchor.isBlocking {
            progress.awaitingAsyncAnswer = current.question.id
        }
        progressByCardID[target.cardID] = progress
        return .mutated(Mutation(
            rebuildReason: "screen-question-submit",
            message: nil,
            level: .info,
            submission: Submission(cardID: target.cardID, request: target.request, value: submission)))
    }

    /// Skip changes the question cursor and never writes an answer.
    func handleSkipQuestion(
        taskID: UInt64,
        waitingID: UInt64,
        renderedInteraction: TaskCardInteractionSnapshot,
        snapshot: AgentMonitorSnapshot,
        previousOrder: [String]
    ) -> Result {
        guard renderedInteraction.waiting?.metadata?.canSkip == true,
              renderedInteraction.kind == .waiting,
              renderedInteraction.waitingID == waitingID,
              let target = target(
                  forTaskID: taskID, renderedInteraction: renderedInteraction,
                  snapshot: snapshot, previousOrder: previousOrder) else {
            return .rejected("rejected Screen skip: no current skippable question")
        }
        var progress = progressByCardID[target.cardID] ?? ScreenQuestionProgress(
            request: target.request, cursor: 0, stagedAnswers: [:], draftShown: nil)
        guard progress.request == target.request,
              !progress.submissionInFlight, !progress.completingOnMac,
              let current = AgentMonitorDisplayProjection.answerableQuestion(
                  in: target.request, inbox: target.presence.inputInbox,
                  cursor: progress.cursor, cardID: target.cardID,
                  skipping: progress.skippedQuestionIDs),
              current.waitingID == waitingID else {
            return .rejected("rejected Screen skip: question changed")
        }

        // Skip supersedes an earlier confirmation, including one restored by Back or a failed write.
        // Keep every other question intact for the completion card.
        progress.stagedAnswers.removeValue(forKey: current.question.id)
        progress.otherDictation.removeValue(forKey: current.question.id)
        progress.draftShown = nil
        let hasNext: Bool
        if target.request.anchor.isBlocking {
            hasNext = current.index + 1 < target.request.prompt.questions.count
            if hasNext {
                progress.moveCursor(to: current.index + 1)
            }
        } else {
            progress.skippedQuestionIDs.insert(current.question.id)
            hasNext = AgentMonitorDisplayProjection.answerableQuestion(
                in: target.request, inbox: target.presence.inputInbox, cursor: progress.cursor,
                cardID: target.cardID, skipping: progress.skippedQuestionIDs) != nil
        }
        let completion = hasNext ? nil : progress.prepareCompletion(
            answeredQuestions: target.presence.inputInbox.questionAnswers[target.request.id] ?? [:])
        progressByCardID[target.cardID] = progress
        return .mutated(Mutation(
            rebuildReason: hasNext ? "screen-question-skipped" : "screen-question-complete-on-mac",
            message: nil, level: .info, submission: nil, completion: completion))
    }

    /// Go back to the previous modifiable question; the answer is kept as a draft and sent down with field 8.
    func handlePreviousQuestion(
        taskID: UInt64,
        waitingID: UInt64,
        renderedInteraction: TaskCardInteractionSnapshot,
        snapshot: AgentMonitorSnapshot,
        previousOrder: [String]
    ) -> Result {
        guard let target = target(
            forTaskID: taskID,
            renderedInteraction: renderedInteraction,
            snapshot: snapshot,
            previousOrder: previousOrder
        ) else {
            return .rejected("rejected Screen question back: rendered interaction is stale")
        }
        guard target.request.anchor.isBlocking,
              var progress = progressByCardID[target.cardID],
              progress.request == target.request,
              progress.cursor > 0,
              !progress.submissionInFlight,
              !progress.completingOnMac,
              renderedInteraction.kind == .waiting,
              renderedInteraction.waitingID == waitingID,
              renderedInteraction.waiting?.allowsPreviousQuestion == true else {
            return .rejected("rejected Screen question back: no previous question")
        }
        progress.moveCursor(to: progress.cursor - 1)
        progressByCardID[target.cardID] = progress
        return .mutated(Mutation(
            rebuildReason: "screen-question-back",
            message: "returned to previous Screen question",
            level: .info,
            submission: nil))
    }

    /// Upstream submission failed: keep the whole group's draft and cursor, and allow a retry.
    func releaseSubmission(cardID: String, request: QuestionRequest) -> Bool {
        guard var progress = progressByCardID[cardID], progress.request == request,
              progress.submissionInFlight else { return false }
        let questionID = progress.awaitingAsyncAnswer ?? request.prompt.questions[progress.cursor].id
        progress.draftShown = progress.stagedAnswers[questionID]
        progress.submissionInFlight = false
        progress.awaitingAsyncAnswer = nil
        progressByCardID[cardID] = progress
        return true
    }

    /// Record the current question's Other dictation result, taken by round at submission time; returns false when the target is no longer the current question.
    @discardableResult
    func stageOtherDictation(
        taskID: UInt64,
        waitingID: UInt64,
        optionID: UInt64,
        round: UInt32,
        text: String,
        snapshot: AgentMonitorSnapshot
    ) -> Bool {
        guard let target = presenceTarget(forTaskID: taskID, in: snapshot),
              let current = AgentMonitorDisplayProjection.answerableQuestion(
                  in: target.request,
                  inbox: target.presence.inputInbox,
                  cursor: progressByCardID[target.cardID]?.cursor ?? 0,
                  cardID: target.cardID,
                  skipping: progressByCardID[target.cardID]?.skippedQuestionIDs ?? []),
              current.waitingID == waitingID,
              current.options.contains(where: {
                  $0.allowsFreeform
                      && TaskCardInteractionIdentifiers.optionID(
                          waitingID: waitingID, optionKey: $0.id.optionKey) == optionID
              }) else { return false }
        var progress = progressByCardID[target.cardID] ?? ScreenQuestionProgress(
            request: target.request, cursor: 0, stagedAnswers: [:], draftShown: nil)
        guard progress.request == target.request, !progress.completingOnMac, !progress.submissionInFlight,
              round != 0, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        progress.otherDictation[current.question.id] = ScreenQuestionProgress.OtherDictation(round: round, text: text)
        progressByCardID[target.cardID] = progress
        return true
    }

    // MARK: - Internal

    private func target(
        forTaskID taskID: UInt64,
        renderedInteraction: TaskCardInteractionSnapshot,
        snapshot: AgentMonitorSnapshot,
        previousOrder: [String]
    ) -> Target? {
        guard let target = presenceTarget(forTaskID: taskID, in: snapshot) else { return nil }
        guard var current = currentInteraction(
            forTaskID: taskID, snapshot: snapshot, previousOrder: previousOrder
        ) else { return nil }
        // The failure result may arrive before the refreshed draft. Draft values do not
        // identify an action. Still compare the full question, option order and permissions.
        current.waiting?.draft = renderedInteraction.waiting?.draft
        guard current == renderedInteraction else { return nil }
        return target
    }

    private func presenceTarget(forTaskID taskID: UInt64, in snapshot: AgentMonitorSnapshot) -> Target? {
        let matches = snapshot.presences.values.compactMap { presence -> Target? in
            guard presence.currentMainTurn != nil else { return nil }
            let cardID = AgentMonitorDisplayProjection.cardID(for: presence.id)
            guard TaskCardInteractionIdentifiers.taskID(for: cardID) == taskID,
                  let request = presence.inputInbox.nextQuestion,
                  request.responseCapability == .writeBack else { return nil }
            return Target(cardID: cardID, presence: presence, request: request)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func answer(
        for current: AgentMonitorDisplayProjection.ScreenAnswerableQuestion,
        selectedOptions: [QuestionOption],
        freeformText: String?
    ) -> QuestionAnswer? {
        let value: QuestionAnswerValue
        switch current.question.answerMode {
        case .singleChoice:
            guard selectedOptions.count == 1 else { return nil }
            value = .singleChoice(optionID: selectedOptions[0].id, freeformText: freeformText)
        case .multipleChoice:
            value = .multipleChoice(
                optionIDs: Set(selectedOptions.map(\.id)), freeformText: freeformText)
        case .freeText:
            return nil
        }
        return try? QuestionAnswer(question: current.question, value: value)
    }

    private static func freeformText(of answer: QuestionAnswer) -> String? {
        switch answer.value {
        case .singleChoice(_, let text), .multipleChoice(_, let text): return text
        case .text: return nil
        }
    }

}
