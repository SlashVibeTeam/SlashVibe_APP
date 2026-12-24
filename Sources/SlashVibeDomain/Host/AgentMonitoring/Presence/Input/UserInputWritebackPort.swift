/// Outbound port by which Application submits an Approval, Question, PlanApproval or UserAction
/// response to the Agent.
///
/// A normal return means the source's response channel accepted the submission; when an error is thrown the request stays pending.
/// The Port does not modify the Registry and does not produce AgentObservation. The return value of a Question submission is a
/// **same-origin translation receipt**: the answered list (Domain vocabulary, question key + answer text)
/// produced by the lane from the same translation as the wire envelope — the coordination layer uses it for optimistic bookkeeping and does not know the provider wire format; a lane without per-question
/// bookkeeping semantics returns empty.
/// Recheck the activation when looking up a route. The original call may have waited while a new relay registered
/// the same input ID. Standalone lanes without a consent-controlled plane have no activation.
public protocol UserInputWritebackPort: Sendable {
    func submit(
        _ submission: ApprovalSubmission, activation: AgentMonitoringActivation?
    ) async throws(UserInputWritebackError)

    func submit(
        _ submission: QuestionSubmission, activation: AgentMonitoringActivation?
    ) async throws(UserInputWritebackError) -> [QuestionAnswersObservation.Answer]

    func submit(
        _ submission: PlanApprovalSubmission, activation: AgentMonitoringActivation?
    ) async throws(UserInputWritebackError)

    /// Only cancel-type responses of UserAction (decline / cancel) go through writeback;
    /// the main action is completed outside SlashVibe and does not pass through this port.
    func submit(
        _ dismissal: UserActionDismissal, activation: AgentMonitoringActivation?
    ) async throws(UserInputWritebackError)
}
