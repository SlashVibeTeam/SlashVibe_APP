import Foundation
import SlashVibeDomain

/// `fields` of `form.created` → `QuestionPromptObservation`:
/// `key` is `q0`…; `type` is `string` (single choice) or `multiselect`; option value and label are the same.
/// `custom: true` (free input allowed) is not included in the observation: v1 questions are read-only, and answering is done inside OpenCode.
enum OpenCodeQuestionPrompt {
    static func prompt(fields: HookJSON?) -> QuestionPromptObservation? {
        let items = (fields?.array ?? []).compactMap { field -> QuestionItemObservation? in
            guard let key = OpenCodeObservationAdapter.sanitized(field.value(forKey: "key")?.string),
                  let text = OpenCodeObservationAdapter.sanitized(field.value(forKey: "description")?.string)
                    ?? OpenCodeObservationAdapter.sanitized(field.value(forKey: "title")?.string) else {
                return nil
            }
            let options = (field.value(forKey: "options")?.array ?? []).compactMap { option -> QuestionOptionObservation? in
                guard let value = OpenCodeObservationAdapter.sanitized(option.value(forKey: "value")?.string) else {
                    return nil
                }
                return QuestionOptionObservation(
                    optionKey: value,
                    label: OpenCodeObservationAdapter.sanitized(option.value(forKey: "label")?.string) ?? value,
                    description: OpenCodeObservationAdapter.sanitized(option.value(forKey: "description")?.string)
                )
            }
            let mode: QuestionAnswerModeObservation
            if options.isEmpty {
                mode = .freeText
            } else if field.value(forKey: "type")?.string == "multiselect" {
                mode = .multipleChoice(options: options)
            } else {
                mode = .singleChoice(options: options)
            }
            return QuestionItemObservation(
                questionKey: key,
                header: OpenCodeObservationAdapter.sanitized(field.value(forKey: "title")?.string),
                text: text,
                answerMode: mode
            )
        }
        return items.isEmpty ? nil : QuestionPromptObservation(questions: items)
    }
}
