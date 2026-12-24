import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Owned synchronously by the Screen. A committed board identifies what the user saw,
/// while the monitor determines whether that question or approval is still writable.
final class ScreenQuestionWorkflow {
    struct Submission {
        enum Value {
            case question(cardID: String, QuestionSubmission)
            case approval(ApprovalSubmission)
        }

        let attempt: UInt64
        let action: ScreenSemanticInteractionAction
        let value: Value
    }

    enum Result {
        case rejected(String)
        /// Result 2 keeps the question on the Screen so the user can dictate again.
        case staleDictationRound(String)
        case changed(String)
        case submit(Submission)
    }

    private struct Target {
        let cardID: String
        let current: AgentTaskBoardProjection.ScreenAnswerableQuestion
        var progress: ScreenQuestionProgress
    }

    private(set) var bindings = PublishedInteractionBindings()
    private(set) var questionProgressByCardID: [String: ScreenQuestionProgress] = [:]
    private var pendingApprovals: [UserInputID: UInt64] = [:]
    private var attempt: UInt64 = 0

    func applied(_ board: TaskBoardSnapshot?, snapshotNumber: UInt64) {
        bindings.record(board, sequence: snapshotNumber)
    }

    func reset() {
        bindings.removeAll()
        // Reconnecting cannot make an upstream write safe to repeat.
        questionProgressByCardID = questionProgressByCardID.filter { $0.value.pending != nil }
        for key in questionProgressByCardID.keys {
            questionProgressByCardID[key]?.otherDictation.removeAll()
        }
    }

    /// A source receipt can arrive before the write returns. It settles just that answer.
    func reconcile(with snapshot: AgentMonitorSnapshot) {
        if !pendingApprovals.isEmpty {
            pendingApprovals = pendingApprovals.filter { id, _ in
                snapshot.presences[id.sessionID]?.inputInbox.pendingApprovals.contains { $0.id == id } == true
            }
        }
        for (cardID, var progress) in questionProgressByCardID {
            guard let presence = snapshot.presences[progress.request.id.sessionID],
                  presence.currentMainTurn != nil,
                  presence.inputInbox.nextQuestion == progress.request else {
                questionProgressByCardID[cardID] = nil
                continue
            }
            let observed = presence.inputInbox.questionAnswers[progress.request.id] ?? [:]
            guard !progress.request.anchor.isBlocking,
                  let submitted = progress.pending?.questionID ?? progress.draftShown?.answer.questionID,
                  observed[submitted] != nil else { continue }
            progress.pending = nil
            progress.stagedAnswers.removeValue(forKey: submitted)
            progress.draftShown = nil
            questionProgressByCardID[cardID] = progress
        }
    }

    func hasPendingAnswer(taskID: UInt64) -> Bool {
        questionProgressByCardID.contains { cardID, progress in
            progress.pending != nil && TaskCardInteractionIdentifiers.taskID(for: cardID) == taskID
        }
    }

    func currentInteraction(
        forTaskID taskID: UInt64,
        snapshot: AgentMonitorSnapshot,
        previousOrder: [String]
    ) -> TaskCardInteractionSnapshot? {
        let board = AgentTaskBoardProjection().makeTaskBoard(
            from: snapshot,
            previousOrder: previousOrder,
            questionProgressByCardID: questionProgressByCardID
        )
        let matches = board.cards.filter {
            TaskCardInteractionIdentifiers.taskID(for: $0.id) == taskID
        }
        guard matches.count == 1 else { return nil }
        return matches[0].interaction
    }

    func handle(
        _ action: ScreenSemanticInteractionAction,
        snapshot: AgentMonitorSnapshot,
        canSubmit: Bool
    ) -> Result {
        guard let rendered = bindings.binding(for: action), rendered.waitingID == action.waitingID else {
            return .rejected("rejected Screen answer: no matching applied question")
        }
        if rendered.kind == .approval {
            guard canSubmit, let approval = ScreenApproval.submission(
                for: action, rendered: rendered, snapshot: snapshot),
                pendingApprovals[approval.requestID] == nil else {
                return .rejected("rejected Screen approval: no matching writable pending decision")
            }
            attempt += 1
            pendingApprovals[approval.requestID] = attempt
            return .submit(Submission(attempt: attempt, action: action, value: .approval(approval)))
        }
        guard var target = target(taskID: action.taskID, rendered: rendered, snapshot: snapshot),
              target.progress.pending == nil else {
            return .rejected("rejected Screen answer: question changed or submission awaiting observation")
        }

        switch action.kind {
        case .previousQuestion:
            return previousQuestion(target, rendered: rendered)
        case .skipQuestion:
            guard rendered.waiting?.metadata?.canSkip == true,
                  let next = target.current.nextUnansweredIndex else {
                return .rejected("rejected Screen skip: no current skippable question")
            }
            // Skip supersedes a confirmation restored by Back or a failed write.
            let questionID = target.current.question.id
            target.progress.stagedAnswers.removeValue(forKey: questionID)
            target.progress.otherDictation.removeValue(forKey: questionID)
            target.progress.moveCursor(to: next)
            questionProgressByCardID[target.cardID] = target.progress
            return .changed("screen-question-skipped")
        case .submitWaitingOption:
            if action.optionKind == .navigationBack,
               rendered.options.contains(where: { $0.id == action.optionID && $0.kind == .navigationBack }) {
                return previousQuestion(target, rendered: rendered)
            }
            guard canSubmit,
                  let selection = ScreenCoordinator.selection(from: action, rendered: rendered) else {
                return .rejected("rejected Screen waiting option: no matching writable selection")
            }
            return select(selection, for: target, action: action)
        case .openHostSession, .returnHostSession:
            return .rejected("rejected Screen answer: unexpected host action")
        }
    }

    private func previousQuestion(_ target: Target, rendered: TaskCardInteractionSnapshot) -> Result {
        var progress = target.progress
        guard progress.request.anchor.isBlocking, progress.cursor > 0,
              rendered.waiting?.allowsPreviousQuestion == true else {
            return .rejected("rejected Screen question back: no previous question")
        }
        progress.moveCursor(to: progress.cursor - 1)
        questionProgressByCardID[target.cardID] = progress
        return .changed("screen-question-back")
    }

    private func select(
        _ selection: Set<UInt64>, for target: Target, action: ScreenSemanticInteractionAction
    ) -> Result {
        var progress = target.progress
        let current = target.current
        let selectedOptions = current.options.filter { option in
            selection.contains(TaskCardInteractionIdentifiers.optionID(
                waitingID: current.waitingID, optionKey: option.id.optionKey))
        }
        guard selectedOptions.count == selection.count, !selectedOptions.isEmpty else {
            return .rejected("rejected Screen waiting option: unknown option")
        }
        let freeformText: String?
        if let other = selectedOptions.first(where: { $0.allowsFreeform }) {
            guard let round = action.dictationRound,
                  selectedOptions.filter(\.allowsFreeform).count == 1 else {
                return .rejected("rejected Screen waiting option: Other requires one dictation round")
            }
            let optionID = TaskCardInteractionIdentifiers.optionID(
                waitingID: current.waitingID, optionKey: other.id.optionKey)
            let candidate = progress.otherDictation[current.question.id]
            let staged = progress.stagedAnswers[current.question.id]
            if let candidate, candidate.round == round, candidate.optionID == optionID {
                freeformText = candidate.text
            } else if let staged, staged.otherRound == round,
                      let text = staged.freeformText(for: other.id) {
                freeformText = text
            } else {
                return .staleDictationRound("rejected Screen waiting option: dictation round is stale")
            }
        } else {
            guard action.dictationRound == nil else {
                return .rejected("rejected Screen waiting option: dictation round without Other")
            }
            freeformText = nil
        }
        guard let answer = Self.answer(
            for: current, selectedOptions: selectedOptions, freeformText: freeformText) else {
            return .rejected("rejected Screen waiting option: invalid answer")
        }
        progress.stagedAnswers[current.question.id] = .init(answer: answer, otherRound: action.dictationRound)
        progress.otherDictation.removeValue(forKey: current.question.id)
        if progress.request.anchor.isBlocking, let next = current.nextUnansweredIndex {
            progress.moveCursor(to: next)
            questionProgressByCardID[target.cardID] = progress
            return .changed("screen-question-next")
        }
        let answers = progress.request.anchor.isBlocking ? progress.confirmedAnswers : [answer]
        guard let submission = try? QuestionSubmission(request: progress.request, answers: answers) else {
            return .rejected("rejected Screen waiting option: incomplete submission")
        }
        attempt += 1
        progress.pending = .init(attempt: attempt, questionID: current.question.id)
        questionProgressByCardID[target.cardID] = progress
        return .submit(Submission(
            attempt: attempt, action: action, value: .question(cardID: target.cardID, submission)))
    }

    /// Revalidate after the hop to the write task. A source observation or a new board may
    /// already have superseded the selection, even within the same request.
    func canDispatch(_ submission: Submission, snapshot: AgentMonitorSnapshot) -> Bool {
        let action = submission.action
        guard let rendered = bindings.binding(for: action), rendered.waitingID == action.waitingID else {
            return false
        }
        switch submission.value {
        case .approval(let approval):
            return pendingApprovals[approval.requestID] == submission.attempt
                && ScreenApproval.submission(for: action, rendered: rendered, snapshot: snapshot) == approval
        case .question(let cardID, _):
            guard let target = target(taskID: action.taskID, rendered: rendered, snapshot: snapshot),
                  target.cardID == cardID, let pending = target.progress.pending else { return false }
            return pending.attempt == submission.attempt && pending.questionID == target.current.question.id
        }
    }

    /// Only the matching failed write may restore its draft and unblock a retry.
    func releaseSubmission(_ submission: Submission) -> Bool {
        switch submission.value {
        case .approval(let approval):
            guard pendingApprovals[approval.requestID] == submission.attempt else { return false }
            pendingApprovals.removeValue(forKey: approval.requestID)
        case .question(let cardID, _):
            guard var progress = questionProgressByCardID[cardID],
                  let pending = progress.pending, pending.attempt == submission.attempt else { return false }
            progress.draftShown = progress.stagedAnswers[pending.questionID]
            progress.pending = nil
            questionProgressByCardID[cardID] = progress
        }
        return true
    }

    func otherTarget(
        for candidate: USBInputReport.OtherCandidate, snapshot: AgentMonitorSnapshot
    ) -> USBInputReport.Target? {
        guard let applied = bindings.otherTarget(for: candidate),
              let rendered = bindings.binding(forTaskID: applied.taskID),
              let target = target(taskID: applied.taskID, rendered: rendered, snapshot: snapshot),
              target.progress.pending == nil else { return nil }
        return applied
    }

    func stageOtherDictation(
        _ candidate: USBInputReport.OtherCandidate,
        for applied: USBInputReport.Target,
        text: String,
        snapshot: AgentMonitorSnapshot
    ) -> Bool {
        guard bindings.shows(taskID: applied.taskID, snapshotNumber: applied.snapshotNumber),
              bindings.otherTarget(for: candidate)?.taskID == applied.taskID,
              let rendered = bindings.binding(forTaskID: applied.taskID),
              var target = target(taskID: applied.taskID, rendered: rendered, snapshot: snapshot),
              target.progress.pending == nil,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        target.progress.otherDictation[target.current.question.id] = .init(
            optionID: candidate.optionID, round: candidate.round, text: text)
        questionProgressByCardID[target.cardID] = target.progress
        return true
    }

    private func target(
        taskID: UInt64, rendered: TaskCardInteractionSnapshot, snapshot: AgentMonitorSnapshot
    ) -> Target? {
        guard rendered.kind == .waiting else { return nil }
        let matches = snapshot.presences.values.filter {
            $0.currentMainTurn != nil
                && TaskCardInteractionIdentifiers.taskID(for: AgentTaskBoardProjection.cardID(for: $0.id)) == taskID
        }
        guard matches.count == 1, let presence = matches.first,
              let request = presence.inputInbox.nextQuestion,
              request.responseCapability == .writeBack else { return nil }
        let cardID = AgentTaskBoardProjection.cardID(for: presence.id)
        let progress = questionProgressByCardID[cardID] ?? ScreenQuestionProgress(
            request: request, cursor: 0, stagedAnswers: [:], draftShown: nil)
        guard progress.request == request,
              var current = AgentTaskBoardProjection.interaction(for: presence, questionProgress: progress) else {
            return nil
        }
        // A failed write can reach the Screen before its refreshed draft.
        current.waiting?.draft = rendered.waiting?.draft
        guard current == rendered,
              let question = AgentTaskBoardProjection.answerableQuestion(
                  in: request, inbox: presence.inputInbox, progress: progress, cardID: cardID),
              question.waitingID == rendered.waitingID else { return nil }
        return Target(cardID: cardID, current: question, progress: progress)
    }

    private static func answer(
        for current: AgentTaskBoardProjection.ScreenAnswerableQuestion,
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
}
