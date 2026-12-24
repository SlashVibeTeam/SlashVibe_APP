import Foundation

/// The termination belongs to the link whose subscription ended.
public struct DeviceMicTermination: Equatable, Sendable {
    public let link: DevicePluginLink
    public let reason: DeviceMicReason

    public init(link: DevicePluginLink, reason: DeviceMicReason) {
        self.link = link
        self.reason = reason
    }
}
