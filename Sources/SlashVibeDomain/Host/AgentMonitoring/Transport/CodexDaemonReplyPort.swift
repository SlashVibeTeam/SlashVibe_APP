/// Shared terminal input is valid only for its original running turn.
public protocol CodexDaemonReplyPort: Sendable {
    func steer(threadID: String, turnID: String, messageText: String) async throws(CodexIPCReplyError)
}
