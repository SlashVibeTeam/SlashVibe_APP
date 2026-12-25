import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Answer progress of one card: current question index, staged answers, and the draft sent down when entering this question.
/// A synchronous question is answered question by question by `cursor` and submitted as a whole group; an asynchronous question is submitted question by question, and `cursor` is computed from the unanswered items.
public struct ScreenQuestionProgress: Equatable, Sendable {
    struct StagedAnswer: Equatable, Sendable {
        let answer: QuestionAnswer
        /// The dictation round adopted when Other is chosen in the answer.
        let otherRound: UInt32?

        func freeformText(for option: QuestionOptionID) -> String? {
            switch answer.value {
            case .singleChoice(let id, let text): return id == option ? text : nil
            case .multipleChoice(let ids, let text): return ids.contains(option) ? text : nil
            case .text: return nil
            }
        }
    }

    struct OtherDictation: Equatable, Sendable {
        let optionID: UInt64
        let round: UInt32
        let text: String
    }

    struct PendingAnswer: Equatable, Sendable {
        let attempt: UInt64
        let questionID: QuestionID
    }

    var request: QuestionRequest
    var cursor: Int
    var stagedAnswers: [QuestionID: StagedAnswer]
    /// Restore on question entry or after a failed write. Unconfirmed dictation stays separate.
    var draftShown: StagedAnswer?
    /// A source observation can settle this answer before the write returns.
    var pending: PendingAnswer?
    var otherDictation: [QuestionID: OtherDictation] = [:]

    var confirmedAnswers: [QuestionAnswer] {
        request.prompt.questions.compactMap { stagedAnswers[$0.id]?.answer }
    }

    mutating func moveCursor(to index: Int) {
        guard request.prompt.questions.indices.contains(index) else { return }
        cursor = index
        draftShown = stagedAnswers[request.prompt.questions[index].id]
    }

    func draft(for current: AgentTaskBoardProjection.ScreenAnswerableQuestion) -> TaskCardWaitingDraft? {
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
