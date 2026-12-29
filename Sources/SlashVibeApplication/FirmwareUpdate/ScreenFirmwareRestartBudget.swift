import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The restarts resent for a committed END the Screen did not reboot from. The count belongs to the pending operation for as long as
/// the app runs: post-install verification and every later check share it, so checks that start by themselves cannot keep restarting
/// a device that never boots the new image.
///
/// A restart would cut off voice input under way, so no automatic one is sent while voice is busy: `isHeldByVoice` is asked right
/// before each, the one that follows END included, and a held restart costs nothing.
/// Each goes only to the connection whose observation asked for it, which the restart port enforces at the write: after a
/// reconnect the Screen may already run the new image.
actor ScreenFirmwareRestartBudget {
    private static let limit = 2
    private var spent: [UUID: Int] = [:]
    private let restartDevice: @Sendable (EndpointBindingGeneration) async throws -> Void
    private let isVoiceBusy: @Sendable () async -> Bool
    private let log: @Sendable (String, LogLevel) -> Void

    init(restartDevice: @escaping @Sendable (EndpointBindingGeneration) async throws -> Void,
         isVoiceBusy: @escaping @Sendable () async -> Bool,
         log: @escaping @Sendable (String, LogLevel) -> Void) {
        self.restartDevice = restartDevice
        self.isVoiceBusy = isVoiceBusy
        self.log = log
    }

    /// Asked right before an automatic restart is sent: voice may have started since the check that wants it began.
    /// `records` writes the `update` line of a held restart; a caller that asks again and again passes false after the first.
    func isHeldByVoice(operationID: UUID, records: Bool = true) async -> Bool {
        guard await isVoiceBusy() else { return false }
        if records {
            log("Screen restart for pending firmware update \(operationID.uuidString) held while voice input is in progress", .notice)
        }
        return true
    }

    /// Writes the `update` line of a restart the port refused as `.notSent`.
    func recordUnsent(operationID: UUID) {
        log("Screen restart for pending firmware update \(operationID.uuidString) not sent: the Screen left the connection it was read on", .notice)
    }

    /// Returns true when it is worth observing again in this pass: the device answered the restart, or none was sent because the
    /// Screen left the connection `observedOn`.
    /// Every attempt spends the budget unless its error proves nothing was written: a rebooting device often fails the call after
    /// taking the command.
    func restartIfAllowed(operationID: UUID, observedOn: EndpointBindingGeneration) async -> Bool {
        guard spent[operationID, default: 0] < Self.limit else { return false }
        if await isHeldByVoice(operationID: operationID) { return false }
        var failure: (any Error)?
        do {
            try await restartDevice(observedOn)
        } catch ScreenFirmwareDeviceRestartError.notSent {
            recordUnsent(operationID: operationID)
            return true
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
