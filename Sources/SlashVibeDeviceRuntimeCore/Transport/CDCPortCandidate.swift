import Foundation

/// A serial port candidate: the serial node path and the identity of its owning USB device; the identity is nil when the USB side cannot be found.
public struct CDCPortCandidate: Sendable, Equatable {
    public let path: String
    public let vendorID: UInt16?
    public let productID: UInt16?
    public let productName: String?
    public let physicalUSBRegistryID: UInt64?

    public init(path: String, vendorID: UInt16? = nil, productID: UInt16? = nil,
                productName: String? = nil, physicalUSBRegistryID: UInt64? = nil) {
        self.path = path
        self.vendorID = vendorID
        self.productID = productID
        self.productName = productName
        self.physicalUSBRegistryID = physicalUSBRegistryID
    }
}
