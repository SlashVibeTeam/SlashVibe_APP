import Foundation

/// The desktop supplies suggestions and accepts one free-text alternative. A PostToolUse
/// reply must refer to this invocation's question and may not make a permission decision.
struct CodexPostToolQuestion {
    private static let other = "__freeform__"

    private let questionKey: String
    private let title: String
    private let options: [String]

    init?(source: RelaySource, payload: [String: Any]) {
        let tool = "request_user_input_async"
        guard source == .codex,
              payload["hook_event_name"] as? String == "PostToolUse",
              payload["tool_name"] as? String == tool,
              let id = nonEmpty(payload["tool_use_id"] as? String),
              Self.wasAccepted(payload["tool_response"]),
              let input = payload["tool_input"] as? [String: Any],
              let questions = input["questions"] as? [[String: Any]], questions.count == 1,
              let title = nonEmpty(questions[0]["title"] as? String),
              let labels = questions[0]["options"] as? [String], (1...5).contains(labels.count) else { return nil }
        let options = labels.compactMap { nonEmpty($0) }
        guard Set(options).count == labels.count, !options.contains(Self.other) else { return nil }

        // This standalone executable does not link Domain. Match CodexAsyncQuestionParser's
        // exact JSON.stringify([tool, id, index]) identity, including unescaped slashes.
        guard let key = try? JSONSerialization.data(withJSONObject: [tool, id, 0] as [Any],
                                                     options: .withoutEscapingSlashes) else { return nil }
        self.questionKey = String(decoding: key, as: UTF8.self)
        self.title = title
        self.options = options
    }

    private static func wasAccepted(_ response: Any?) -> Bool {
        let data: Data
        if let text = response as? String {
            data = Data(text.utf8)
        } else if let object = response as? [String: Any],
                  let encoded = try? JSONSerialization.data(withJSONObject: object) {
            data = encoded
        } else {
            return false
        }
        struct Result: Decodable { let accepted: Bool }
        return (try? JSONDecoder().decode(Result.self, from: data))?.accepted == true
    }

    func reply(to wire: [String: Any]) -> Data? {
        guard wire["kind"] as? String == "question",
              let answers = wire["answers"] as? [[String: Any]], answers.count == 1,
              answers[0]["questionKey"] as? String == questionKey,
              let value = answers[0]["value"] as? [String: Any],
              let selections = orderedSelections(value) else { return nil }

        let reason: [String: Any] = ["questionItemId": questionKey, "question": title, "answer": selections]
        guard let content = try? JSONSerialization.data(withJSONObject: reason, options: .withoutEscapingSlashes) else {
            return nil
        }
        return try? JSONSerialization.data(withJSONObject: [
            "continue": false, "stopReason": String(decoding: content, as: UTF8.self)
        ] as [String: Any])
    }

    private func orderedSelections(_ value: [String: Any]) -> [String]? {
        let keys: [String]
        switch value["type"] as? String {
        case "singleChoice":
            guard let key = value["optionKey"] as? String else { return nil }
            keys = [key]
        case "multipleChoice":
            guard let selected = value["optionKeys"] as? [String], !selected.isEmpty else { return nil }
            keys = selected
        default:
            return nil
        }

        // MultipleChoice is a set on the app side. Restore display order before writing.
        let selected = Set(keys)
        guard keys.count == selected.count else { return nil }
        var labels = options.filter(selected.contains)
        if selected.contains(Self.other) {
            guard let text = nonEmpty(value["freeformText"] as? String) else { return nil }
            labels.append(text)
        } else if let extra = value["freeformText"], !(extra is NSNull) {
            return nil
        }
        return labels.count == selected.count ? labels : nil
    }
}
