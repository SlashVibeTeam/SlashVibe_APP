import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Answer progress of one card: current question index, staged answers, and the draft sent down when entering this question.
/// A synchronous question is answered question by question by `cursor` and submitted as a whole group; an asynchronous question is submitted question by question, and `cursor` is computed from the unanswered items.
public struct ScreenQuestionProgress: Equatable {
    struct StagedAnswer: Equatable {
        let answer: QuestionAnswer
        /// The dictation round adopted when Other is chosen in the answer.
        let otherRound: UInt32?
    }

    struct OtherDictation: Equatable {
        let round: UInt32
        let text: String
    }

    var request: QuestionRequest
    var cursor: Int
    var stagedAnswers: [QuestionID: StagedAnswer]
    /// Restore on question entry or after a failed write. Unconfirmed dictation stays separate.
    var draftShown: StagedAnswer?
    /// The whole group has been handed upstream, waiting for the snapshot to observe the answers; duplicate submissions are blocked meanwhile.
    var submissionInFlight = false
    var awaitingAsyncAnswer: QuestionID?
    var skippedQuestionIDs: Set<QuestionID> = []
    var otherDictation: [QuestionID: OtherDictation] = [:]
    var completingOnMac = false
    var completionAnsweredQuestions: [QuestionID: String] = [:]

    var confirmedAnswers: [QuestionAnswer] {
        request.prompt.questions.compactMap { stagedAnswers[$0.id]?.answer }
    }

    mutating func prepareCompletion(answeredQuestions: [QuestionID: String] = [:]) -> ScreenQuestionCompletion {
        completingOnMac = true
        completionAnsweredQuestions = answeredQuestions
        return ScreenQuestionCompletion(
            request: request, answers: confirmedAnswers, answeredQuestions: answeredQuestions)
    }

    mutating func moveCursor(to index: Int) {
        guard request.prompt.questions.indices.contains(index) else { return }
        cursor = index
        draftShown = stagedAnswers[request.prompt.questions[index].id]
    }

    func draft(for current: AgentMonitorDisplayProjection.ScreenAnswerableQuestion) -> TaskCardWaitingDraft? {
        // A late source receipt can advance an async request after a local write failure.
        guard let staged = draftShown, staged.answer.questionID == current.question.id else { return nil }
        let waitingID = current.waitingID
        let selectedIDs: [QuestionOptionID]
        let freeformText: String?
        switch staged.answer.value {
        case .text:
            return nil
        case .singleChoice(let optionID, let text):
            selectedIDs = [optionID]
            freeformText = text
        case .multipleChoice(let optionIDs, let text):
            selectedIDs = Array(optionIDs)
            freeformText = text
        }
        let ids = Set(selectedIDs.map {
            TaskCardInteractionIdentifiers.optionID(waitingID: waitingID, optionKey: $0.optionKey)
        })
        let other = freeformText.flatMap { text in
            staged.otherRound.map { TaskCardOtherDraft(round: $0, text: text) }
        }
        guard !ids.isEmpty else { return nil }
        return TaskCardWaitingDraft(selectedOptionIDs: ids, other: other)
    }
}
