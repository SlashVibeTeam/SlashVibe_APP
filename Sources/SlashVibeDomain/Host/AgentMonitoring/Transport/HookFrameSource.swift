import Foundation

/// One consumer observes the same order as the socket reader, including EOF.
public enum HookTransportEvent: Sendable {
    case frame(HookTransportConnectionID, HookIngestFrame)
    case disconnected(HookTransportConnectionID)
}

public protocol HookFrameSource: Sendable {
    var events: AsyncStream<HookTransportEvent> { get }
    /// Write back response bytes. Returns false on failure, to be mapped to a domain error by the caller.
    func sendResponse(_ data: Data, on connectionID: HookTransportConnectionID) async -> Bool
    /// Close and release the connection (idempotent).
    func closeConnection(_ connectionID: HookTransportConnectionID) async
}
