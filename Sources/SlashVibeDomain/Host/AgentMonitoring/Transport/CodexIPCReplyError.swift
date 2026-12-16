/// Domain errors for Codex daemon writeback.
///
/// Raw provider-side failures (errno, timeout details, raw frames) are logged by Infrastructure itself
/// and do not enter this type; Application maps only explainable semantics to the routing layer.
public enum CodexIPCReplyError: Error, Sendable, Equatable {
    case socketUnavailable

    /// initialize failed or timed out.
    case handshakeFailed

    /// The turn ended or that question has already been answered.
    case questionUnavailable

    /// The connection dropped during read / write.
    case connectionLost

    /// The writeback request was rejected by the router or timed out (the connection is still alive).
    case submitFailed
}
