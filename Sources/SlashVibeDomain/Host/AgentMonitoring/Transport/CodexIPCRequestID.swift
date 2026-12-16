/// The app-server correlates JSON-RPC IDs by type as well as value. Preserve numeric zero.
public enum CodexIPCRequestID: Hashable, Sendable {
    case int(Int)
    case string(String)
}
