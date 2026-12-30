import SlashVibeDomain

/// The Screen writes to Agent Monitor only through this narrow port: answers, which have already been validated against the
/// current source of truth, and the reply waits the user has seen on the device.
public protocol AgentMonitorResponsePort: Sendable {
    func submit(_ submission: QuestionSubmission) async throws
    func submit(_ submission: ApprovalSubmission) async throws
    /// Does nothing for any request that is not a pending reply wait on a completed turn, so it is safe to repeat.
    func resolveSeenReplyWait(_ requestID: UserInputID) async
}

extension AgentMonitorCoordinator: AgentMonitorResponsePort {}
