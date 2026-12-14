import Foundation
import SlashVibeDomain

/// Only confirmed answers are passed in. A dictation preview alone never fills a question.
struct IslandQuestionDraft {
    var single: [QuestionID: QuestionOptionID] = [:]
    var multi: [QuestionID: Set<QuestionOptionID>] = [:]
    var freeText: [QuestionID: String] = [:]

    init(confirmed: [QuestionAnswer] = []) {
        for answer in confirmed {
            let id = answer.questionID
            switch answer.value {
            case .singleChoice(let option, let text):
                single[id] = option
                freeText[id] = text
            case .multipleChoice(let options, let text):
                multi[id] = options
                freeText[id] = text
            case .text(let text):
                freeText[id] = text
            }
        }
    }

    func answer(for question: QuestionItem) -> QuestionAnswer? {
        let id = question.id
        let text = freeText[id]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value: QuestionAnswerValue
        switch question.answerMode {
        case .freeText:
            guard let text else { return nil }
            value = .text(text)
        case .singleChoice(let options):
            guard let option = single[id] else { return nil }
            let other = options.contains { $0.id == option && $0.allowsFreeform }
            value = .singleChoice(optionID: option, freeformText: other ? text : nil)
        case .multipleChoice(let options):
            guard let selected = multi[id], !selected.isEmpty else { return nil }
            let other = options.contains { selected.contains($0.id) && $0.allowsFreeform }
            value = .multipleChoice(optionIDs: selected, freeformText: other ? text : nil)
        }
        return try? QuestionAnswer(question: question, value: value)
    }

    func answers(for request: QuestionRequest, excluding sent: Set<QuestionID> = []) -> [QuestionAnswer]? {
        // A blocking write must always carry the complete group, even after a retry.
        guard !request.anchor.isBlocking || sent.isEmpty else { return nil }
        var answers = [QuestionAnswer]()
        for question in request.prompt.questions where !sent.contains(question.id) {
            if let answer = answer(for: question) {
                answers.append(answer)
            } else if request.anchor.isBlocking || single[question.id] != nil ||
                        multi[question.id]?.isEmpty == false {
                return nil
            }
        }
        return answers.isEmpty ? nil : answers
    }
}
