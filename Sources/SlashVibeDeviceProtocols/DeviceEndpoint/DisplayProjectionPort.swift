import Foundation

public struct DisplayProjectionEnvelope: Sendable, Equatable {
    public let target: LogicalEndpointID
    public let bindingGeneration: EndpointBindingGeneration
    /// A recovered Screen needs a new commit even when the wire binding survives.
    public let connectionID: UUID?
    public let snapshot: DisplaySnapshot

    public init(
        target: LogicalEndpointID,
        bindingGeneration: EndpointBindingGeneration,
        connectionID: UUID? = nil,
        snapshot: DisplaySnapshot
    ) {
        self.target = target
        self.bindingGeneration = bindingGeneration
        self.connectionID = connectionID
        self.snapshot = snapshot
    }
}

/// The synchronous result of `publish`; it only says whether this snapshot was handed to the link, and whether the device commits it is announced separately by `DisplayProjectionCommit`.
public enum DisplayProjectionReceipt: Sendable, Equatable, Codable {
    /// Written out, or queued behind the in-flight snapshot as the latest pending content.
    case submitted
    /// No content to send: it matches the state the device has confirmed, or it is the one the device has already rejected.
    case unchanged
    /// The binding has changed generation, and this snapshot does not belong to the current session.
    case superseded
    /// Cannot be encoded, for example the display mode is not dashboard, or the task count exceeds device capacity.
    case rejected
    /// There is currently no usable device binding.
    case unavailable
    /// The current endpoint has no screen to refresh: builds hosting a simulated device do not include the firmware rendering library. The endpoint itself is usable and is not a link fault.
    case screenUnavailable
}

/// Keep the publishing binding through the host queues, including simulator handoffs.
/// A device echoes the USB transaction number. The application sequence on the snapshot
/// can differ after coalescing, an unchanged publication, resync, or a new connection.
public enum DisplayProjectionCommit: Sendable, Equatable {
    case applied(binding: EndpointBindingGeneration, snapshotNumber: UInt64, snapshot: DisplaySnapshot)
    case rejected(binding: EndpointBindingGeneration, sequence: UInt64, reason: UInt8)
}

public protocol DisplayProjectionPort: Sendable {
    func publish(_ envelope: DisplayProjectionEnvelope) async -> DisplayProjectionReceipt

    /// Gives results in the order the device confirmed them.
    var commits: AsyncStream<DisplayProjectionCommit> { get }
}
