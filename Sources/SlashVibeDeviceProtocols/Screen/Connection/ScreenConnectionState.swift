import Foundation

public enum ScreenTransportKind: String, Sendable, Equatable, Codable {
    case loopback
    case fileDump
    case hid
    case cdc
    case unknown
}

public enum ScreenConnectionPhase: String, Sendable, Equatable, Codable {
    case disconnected
    case discovering
    case connecting
    case ready
    case degraded
    case failed

    public init(status: DeviceEndpointStatus) {
        switch status {
        case .disconnected: self = .disconnected
        case .connecting: self = .connecting
        case .ready: self = .ready
        case .degraded: self = .degraded
        case .failed: self = .failed
        }
    }
}

public struct ScreenConnectionState: Sendable, Equatable, Codable {
    public var phase: ScreenConnectionPhase
    public var deviceInfo: ScreenDeviceInfo?
    public var bindingGeneration: EndpointBindingGeneration?
    /// USB device node for the current macOS enumeration. It ties the physical CDC port to the audio interface on the same board.
    public var physicalUSBRegistryID: UInt64?
    /// Which unit the Screen on this connection is, from its USB serial string; nil when none was read. It never goes to a
    /// log or to copied diagnostics.
    public var deviceInstanceIdentity: DeviceInstanceIdentity?
    public var reason: String?
    public var updatedAt: Date

    public init(
        phase: ScreenConnectionPhase,
        deviceInfo: ScreenDeviceInfo? = nil,
        bindingGeneration: EndpointBindingGeneration? = nil,
        physicalUSBRegistryID: UInt64? = nil,
        deviceInstanceIdentity: DeviceInstanceIdentity? = nil,
        reason: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.phase = phase
        self.deviceInfo = deviceInfo
        self.bindingGeneration = bindingGeneration
        self.physicalUSBRegistryID = physicalUSBRegistryID
        self.deviceInstanceIdentity = deviceInstanceIdentity
        self.reason = reason
        self.updatedAt = updatedAt
    }

    public static var disconnected: ScreenConnectionState {
        ScreenConnectionState(phase: .disconnected)
    }

    /// Loopback endpoint: the device lives inside the host process (simulated device), and has no controller, battery or firmware to read.
    public var isLoopback: Bool { deviceInfo?.transportKind == .loopback }

    /// A real device is ready: the loopback endpoint has no firmware, so it never takes a firmware update.
    public var acceptsFirmwareUpdate: Bool { phase == .ready && !isLoopback }
}
