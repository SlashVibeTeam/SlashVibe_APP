import SlashVibeDomain

/// One subscription per shared terminal. A decision is valid only on the connection that announced it.
public actor CodexDaemonApprovals: CodexIPCApprovalPort {
    private let daemon: CodexDaemonReplyClient
    private var watches: [String: (watch: CodexDaemonApprovalWatch, task: Task<Void, Never>)] = [:]
    private let events: AsyncStream<CodexIPCApprovalEvent>.Continuation
    public nonisolated let approvalEvents: AsyncStream<CodexIPCApprovalEvent>

    public init(daemon: CodexDaemonReplyClient) {
        self.daemon = daemon
        (approvalEvents, events) = AsyncStream.makeStream()
    }

    deinit {
        for entry in watches.values {
            entry.watch.stop()
            entry.task.cancel()
        }
        events.finish()
    }

    public func followApprovals(conversationID: String) {
        guard watches[conversationID] == nil else { return }
        let watch = CodexDaemonApprovalWatch(id: conversationID, client: daemon, events: events)
        watches[conversationID] = (watch, Task { await watch.run() })
    }

    public func unfollowApprovals(conversationID: String) {
        guard let entry = watches.removeValue(forKey: conversationID) else { return }
        entry.watch.stop()
        entry.task.cancel()
    }

    public func submitApproval(
        route: CodexIPCApprovalRoute, decision: ApprovalDecision
    ) async throws(CodexIPCApprovalError) {
        guard let entry = watches[route.conversationID] else { throw .unavailable }
        try await entry.watch.submit(route, decision: decision)
    }
}
