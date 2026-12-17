import Foundation

/// Device facts obtained by the handshake: firmware version, board type and mode come from `sys.protocol.hello`, task capacity comes from the identity echo of the device business session,
/// and control message methods are the set enumerated by `sys.protocol.list`. Recovery completes only hello, and neither enumerates methods nor binds a device business session.
public struct ScreenDeviceInfo: Sendable, Equatable, Codable {
    public enum Mode: String, Sendable, Equatable, Codable {
        case application
        case recovery
    }

    public var deviceID: String
    public var firmwareVersion: String
    public var protocolVersion: Int
    public var screenWidth: Int
    public var screenHeight: Int
    public var transportKind: ScreenTransportKind
    public var board: String
    public var mode: Mode
    /// Number of tasks the device task pool can hold; 0 under Recovery.
    public var taskCapacity: Int
    /// Methods the device has registered as callable; empty under Recovery.
    public var controlMethods: Set<USBControlMethod>
    public var supportsInputReturn: Bool
    public var supportsConfigSyncV2: Bool
    public var supportsSemanticInteraction: Bool

    public init(
        deviceID: String = "SlashVibe-P4",
        firmwareVersion: String,
        board: String = "",
        mode: Mode = .application,
        taskCapacity: Int = 0,
        controlMethods: Set<USBControlMethod> = [],
        protocolVersion: Int = 1,
        screenWidth: Int = 0,
        screenHeight: Int = 0,
        transportKind: ScreenTransportKind = .cdc,
        supportsInputReturn: Bool = false,
        supportsConfigSyncV2: Bool = false,
        supportsSemanticInteraction: Bool = false
    ) {
        self.deviceID = deviceID
        self.firmwareVersion = firmwareVersion
        self.protocolVersion = protocolVersion
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.transportKind = transportKind
        self.board = board
        self.mode = mode
        self.taskCapacity = taskCapacity
        self.controlMethods = controlMethods
        self.supportsInputReturn = supportsInputReturn
        self.supportsConfigSyncV2 = supportsConfigSyncV2
        self.supportsSemanticInteraction = supportsSemanticInteraction
    }
}
