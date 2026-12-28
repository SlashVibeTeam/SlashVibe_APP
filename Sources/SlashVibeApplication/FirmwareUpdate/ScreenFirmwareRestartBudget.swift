import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The restarts resent for a committed END the Screen did not reboot from. The count belongs to the pending operation for as long as
/// the app runs: post-install verification and every later check share it, so checks that start by themselves cannot keep restarting
/// a device that never boots the new image.
///
/// A restart would cut off voice input under way, so none is sent while voice is busy, and that costs nothing.
/// It is sent only to the connection whose observation asked for it: after a reconnect the Screen may already run the new image.
actor ScreenFirmwareRestartBudget {
    private static let limit = 2
    private var spent: [UUID: Int] = [:]
    private let restartDevice: @Sendable () async throws -> Void
    private let isVoiceBusy: @Sendable () async -> Bool
    private let currentScreenEndpoint: @Sendable () async -> DeviceEndpointSnapshot?
    private let log: @Sendable (String, LogLevel) -> Void

    init(restartDevice: @escaping @Sendable () async throws -> Void,
         isVoiceBusy: @escaping @Sendable () async -> Bool,
         currentScreenEndpoint: @escaping @Sendable () async -> DeviceEndpointSnapshot?,
         log: @escaping @Sendable (String, LogLevel) -> Void) {
        self.restartDevice = restartDevice
        self.isVoiceBusy = isVoiceBusy
        self.currentScreenEndpoint = currentScreenEndpoint
        self.log = log
    }

    /// Returns true when it is worth observing again in this pass: the device answered the restart, or none was sent because the
    /// Screen left the connection `observedOn`.
    /// Every attempt spends the budget unless its error proves nothing was written: a rebooting device often fails the call after
    /// taking the command.
    func restartIfAllowed(operationID: UUID, observedOn: EndpointBindingGeneration?) async -> Bool {
        guard spent[operationID, default: 0] < Self.limit else { return false }
        // Asked right before the write: voice may have started since the check that wants the restart began.
        if await isVoiceBusy() {
            log("Screen restart for pending firmware update \(operationID.uuidString) held while voice input is in progress", .notice)
            return false
        }
        // Asked after voice: the Screen may have reconnected while that answered.
        guard await currentScreenEndpoint()?.bindingGeneration == observedOn else {
            log("Screen restart for pending firmware update \(operationID.uuidString) not sent: the Screen left the connection it was read on", .notice)
            return true
        }
        var failure: (any Error)?
        do {
            try await restartDevice()
        } catch ScreenFirmwareDeviceRestartError.deviceNotReady, ScreenFirmwareDeviceRestartError.maintenanceActive,
            ScreenFirmwareDeviceRestartError.operationAlreadyInProgress {
            return false
        } catch {
            failure = error
        }
        let used = spent[operationID, default: 0] + 1
        spent[operationID] = used
        let outcome = failure.map { "failed: \($0.localizedDescription)" } ?? "was accepted"
        log("Automatic Screen restart \(used) of \(Self.limit) for pending firmware update \(operationID.uuidString) \(outcome)", .notice)
        if used == Self.limit {
            log("No automatic Screen restart is left for pending firmware update \(operationID.uuidString) until the app restarts", .warning)
        }
        return failure == nil
    }
}
