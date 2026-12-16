/// Only shared Codex terminals expose native approvals through the daemon.
public protocol CodexIPCApprovalPort: Sendable {
    var approvalEvents: AsyncStream<CodexIPCApprovalEvent> { get }
    func followApprovals(conversationID: String) async
    func unfollowApprovals(conversationID: String) async
    func submitApproval(
        route: CodexIPCApprovalRoute,
        decision: ApprovalDecision
    ) async throws(CodexIPCApprovalError)
}

public enum CodexIPCApprovalError: Error, Sendable, Equatable {
    case unavailable
    case rejected
    case outcomeUnknown
}

public enum CodexIPCApprovalEvent: Sendable, Equatable {
    case synchronized(
        conversationID: String,
        requests: [CodexIPCPendingApproval]
    )
    /// Loss of authority is not evidence that any request has been resolved.
    case invalidated(conversationID: String)
}
