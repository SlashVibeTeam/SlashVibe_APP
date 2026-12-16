/// The thread and turn come from the request ID. Only the question labels need to be retained.
public struct CodexIPCSteerRoute: Sendable, Equatable {
    public let questionTextsByKey: [String: String]

    public init(questionTextsByKey: [String: String]) {
        self.questionTextsByKey = questionTextsByKey
    }
}
