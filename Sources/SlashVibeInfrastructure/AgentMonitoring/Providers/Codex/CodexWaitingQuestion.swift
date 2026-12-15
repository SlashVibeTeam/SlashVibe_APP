import Foundation
import SlashVibeDomain

/// The hook and the rollout describe one message. They must agree on the question key,
/// option keys and selection mode regardless of which observation is received first.
enum CodexWaitingQuestion {
    static func item(messageID: String, index: Int, title: String, labels: [String]) -> QuestionItemObservation {
        let keys = labels.compactMap { JSONLineParser.nonEmptyString($0) }
        let mode: QuestionAnswerModeObservation
        // Codex uses each label as its stable key. Ambiguous keys cannot safely identify a choice.
        if keys.isEmpty || keys.count != labels.count || Set(keys).count != keys.count
            || keys.contains(CodexAsyncQuestionParser.freeformOptionKey) {
            mode = .freeText
        } else {
            var options = keys.map {
                QuestionOptionObservation(optionKey: $0, label: $0, description: nil, allowsFreeform: false)
            }
            options.append(.init(optionKey: CodexAsyncQuestionParser.freeformOptionKey, label: "Other",
                                 description: nil, allowsFreeform: true))
            mode = allowsMultiple(title) ? .multipleChoice(options: options) : .singleChoice(options: options)
        }
        return QuestionItemObservation(
            questionKey: CodexAsyncQuestionParser.questionKey(messageItemID: messageID, index: index),
            header: nil, text: title, answerMode: mode)
    }

    /// Async Codex supplies suggestions without a selection mode. Require a standalone
    /// instruction so a title such as “不可多选” keeps the default single-choice behavior.
    private static func allowsMultiple(_ title: String) -> Bool {
        let tokens = title.components(separatedBy: .punctuationCharacters.union(.newlines))
        return tokens.contains { token in
            switch token.trimmingCharacters(in: .whitespaces).lowercased() {
            case "可多选", "多选", "可多選", "多選", "select all that apply": return true
            default: return false
            }
        }
    }

    /// A PostToolUse response is single-use. Groups still need the native per-question route.
    static func request(_ payload: CodexHookPayload, messageID: String) -> UserInputActivityObservation? {
        guard payload.toolName == CodexAsyncQuestionParser.toolName,
              payload.agentID == nil, payload.toolResponse?.parsed.value(forKey: "accepted")?.bool == true,
              let questions = payload.toolInput?.value(forKey: "questions")?.array, questions.count == 1,
              let question = questions.first,
              let title = JSONLineParser.nonEmptyString(question.value(forKey: "title")?.string),
              let raw = question.value(forKey: "options")?.array, (1...5).contains(raw.count) else { return nil }
        let labels = raw.compactMap(\.string)
        guard labels.count == raw.count else { return nil }
        let questionItem = item(messageID: messageID, index: 0, title: title, labels: labels)
        guard questionItem.answerMode != .freeText else { return nil }
        return .init(requestKey: messageID, kind: .question, update: .requested(.question(
            .init(anchor: .assistantMessage(key: messageID), responseCapability: .writeBack,
                  prompt: .init(context: nil, questions: [questionItem])))))
    }
}
