/// Question request content provided by a source.
///
/// A sync question is anchored to the same-turn Tool's `activityKey` (native tool_use_id / call_id), which the outer
/// `UserInputActivityObservation.requestKey` repeats unless the source names the request separately. An async question
/// is anchored to the id of the assistant message entry that carries the questions, and `requestKey` equals it. QuestionPromptObservation keeps the
/// question / option keys (the product's native ID or the content itself), waiting for Application to construct
/// the full UserInputID, QuestionID and QuestionOptionID.
public struct QuestionRequestObservation: Sendable, Equatable, Codable {
    public let anchor: QuestionAnchor

    /// Whether SlashVibe currently has a usable channel to respond to this request; it is not the user's response content.
    public let responseCapability: UserInputResponseCapability

    /// The structured question content the Agent asks the user to answer.
    public let prompt: QuestionPromptObservation

    public init(
        anchor: QuestionAnchor,
        responseCapability: UserInputResponseCapability,
        prompt: QuestionPromptObservation
    ) {
        precondition(!anchor.key.isEmpty, "anchor key must not be empty")
        precondition(
            responseCapability != .dismissOnly,
            "QuestionRequestObservation capability must be writeBack or sourceOnly"
        )
        self.anchor = anchor
        self.responseCapability = responseCapability
        self.prompt = prompt
    }
}
