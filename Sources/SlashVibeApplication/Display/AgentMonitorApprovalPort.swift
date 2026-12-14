import SlashVibeDomain

/// Writes a validated decision to an active approval request.
public protocol AgentMonitorApprovalPort: Sendable {
    func submit(_ submission: ApprovalSubmission) async throws
}

extension AgentMonitorCoordinator: AgentMonitorApprovalPort {}
