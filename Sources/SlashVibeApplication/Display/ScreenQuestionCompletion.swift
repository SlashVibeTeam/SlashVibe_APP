import SlashVibeDomain

/// A live question request and the answers the user already confirmed on Screen.
public struct ScreenQuestionCompletion: Sendable, Equatable {
    public let request: QuestionRequest
    public let answers: [QuestionAnswer]
    /// Async source answers already acknowledged when the handoff began.
    public let answeredQuestions: [QuestionID: String]
}
