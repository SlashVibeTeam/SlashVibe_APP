import Foundation

/// A stable identity that `HookTransport` assigns to each relay connection it accepts.
///
/// One hook invocation of the same relay process corresponds to one connection; after the connection closes, the ID is not reused.
/// `AgentWritebackCoordinator` uses it to map a `UserInputID` (coordinate) to a specific response channel;
/// when `HookTransport` detects a disconnect, it notifies by this ID to remove the route → `AgentMonitorBridgeIngress` produces route-unavailable.
public struct HookTransportConnectionID: Hashable, Sendable {
    public let raw: UUID
    /// Local monotonic time, independent of the relay's clock. Identity is still the transport UUID.
    public let acceptedAt = ContinuousClock.now

    public init(_ raw: UUID = UUID()) {
        self.raw = raw
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.raw == rhs.raw }

    public func hash(into hasher: inout Hasher) { hasher.combine(raw) }
}
