import Foundation

/// A grant on one link and one source. Revocation applies to PCM already queued
/// for delivery, including the transport's latest candidate.
public final class DeviceMicSubscription: @unchecked Sendable {
    public let link: DevicePluginLink
    public let origin: DeviceMicOrigin
    /// Shared while an origin has listeners. New after the last listener
    /// leaves, even if an observer never sees the empty roster.
    public let captureID: UUID
    public let beganAt = ContinuousClock.now
    private let lock = NSLock()
    private var revoked = false

    public init(link: DevicePluginLink, origin: DeviceMicOrigin, captureID: UUID = UUID()) {
        self.link = link
        self.origin = origin
        self.captureID = captureID
    }

    public var isActive: Bool { link.isOpen && lock.withLock { !revoked } }
    public func revoke() { lock.withLock { revoked = true } }
}
