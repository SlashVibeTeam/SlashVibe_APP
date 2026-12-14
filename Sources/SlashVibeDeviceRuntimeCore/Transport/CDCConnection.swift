import Foundation

public protocol CDCConnection: AnyObject, Sendable {
    var bytes: AsyncStream<Data> { get }
    var ownershipPath: String? { get }
    var physicalUSBRegistryID: UInt64? { get }

    func open() async throws
    func close() async
    func write(_ data: Data) async throws
}

public protocol CDCWriteTelemetry: AnyObject {
    func takeLastWriteMetrics() -> CDCWriteMetrics?
}

public extension CDCConnection {
    var ownershipPath: String? { nil }
    var physicalUSBRegistryID: UInt64? { nil }
}

protocol CDCConnectionOwnershipTransfer: CDCConnection {
    func detachOwnershipLease() -> POSIXCDCPortOwnershipLease?
    func installBorrowedOwnershipLease(_ lease: POSIXCDCPortOwnershipLease) throws
    func assumeOwnership(of lease: POSIXCDCPortOwnershipLease) throws
}
