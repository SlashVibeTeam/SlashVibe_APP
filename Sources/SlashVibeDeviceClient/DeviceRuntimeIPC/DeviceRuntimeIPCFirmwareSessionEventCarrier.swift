import Foundation
import SlashVibeDeviceProtocols

/// On-wire form of the firmwareSessionEvents stream; correlated by sessionId to the session obtained from acquireSession.
struct DeviceRuntimeIPCFirmwareSessionEventCarrier: Decodable, Sendable {
    let sessionId: String
    let event: FirmwareMaintenanceSessionEvent
}
