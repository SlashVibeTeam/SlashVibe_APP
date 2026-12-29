import Foundation
import SlashVibeDeviceProtocols

/// A serial port candidate: the serial node path and the identity of its owning USB device; the identity is nil when the USB side cannot be found.
public struct CDCPortCandidate: Sendable, Equatable {
    public let path: String
    public let vendorID: UInt16?
    public let productID: UInt16?
    public let productName: String?
    public let physicalUSBRegistryID: UInt64?
    /// The unit's USB serial string, unlike the registry ID the same across restarts and updates. Only the form current
    /// firmware derives from the factory MAC, twelve upper-case hex digits, counts: some firmware reports a fixed string
    /// such as `SLASHVIBE_11`, shared by many units. Nothing logs this value or copies it into diagnostics, but the port
    /// path can contain the same string, and some connection states carry the path as their reason.
    public let deviceInstanceIdentity: DeviceInstanceIdentity?

    public init(path: String, vendorID: UInt16? = nil, productID: UInt16? = nil,
                productName: String? = nil, physicalUSBRegistryID: UInt64? = nil, serialNumber: String? = nil) {
        self.path = path
        self.vendorID = vendorID
        self.productID = productID
        self.productName = productName
        self.physicalUSBRegistryID = physicalUSBRegistryID
        deviceInstanceIdentity = serialNumber.flatMap { serial in
            guard serial.count == 12, serial.allSatisfy({ "0123456789ABCDEF".contains($0) }) else { return nil }
            return DeviceInstanceIdentity(rawValue: serial)
        }
    }
}
