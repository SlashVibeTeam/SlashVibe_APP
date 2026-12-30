import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The verdict of one device observation on a pending install intent. The conclusion is derived only from device facts and does not read host history.
public enum ScreenFirmwareActivationVerdict: Sendable, Equatable {
    /// The new image runs in the target slot, with version, partition and health evidence all present.
    case installed
    /// END has been committed and boot points to the target slot, awaiting reboot to take effect.
    case awaitingRestart
    /// The new image failed to boot and the bootloader returned to the original slot.
    case rolledBack(targetPartition: String)
    /// This install did not take effect and can be reinstalled directly. Two kinds of evidence land here: the device is still running the original image (END not committed),
    /// or the target slot is running but the version evidence does not match (the slot does not hold the one we wanted).
    case notApplied(targetPartition: String, reasons: [String])
    /// The device is still self-verifying (pending verify) or the evidence is self-contradictory; re-read later.
    case inconclusive(reasons: [String])
}

/// Pure function from device facts to install conclusion. No I/O, no host state.
public enum ScreenFirmwareActivationVerifier {
    public static func verdict(
        record: ScreenFirmwareActivationRecord,
        observation: ScreenFirmwareDeviceObservation
    ) -> ScreenFirmwareActivationVerdict {
        if observation.isLegacyFactory {
            return .inconclusive(reasons: [ScreenFirmwareLayoutError.deviceRequiresROMMigration.localizedDescription])
        }
        // Wait for the bootloader to settle before deciding the outcome of a pending self-verification.
        if observation.health?.pendingVerify == true {
            return .inconclusive(reasons: ["OTA health is still pending verification"])
        }

        let failures = evidenceFailures(record: record, observation: observation)
        if failures.isEmpty {
            return .installed
        }
        if observation.runningPartition == record.targetPartition {
            // The target slot is running. Incomplete identity evidence leaves activation inconclusive because the device would reject another BEGIN.
            if record.imageELFSHA256 != nil && observation.elfSHA256 == nil {
                return .inconclusive(reasons: failures)
            }
            return .notApplied(targetPartition: record.targetPartition, reasons: failures)
        }
        if observation.configuredPartition == record.targetPartition {
            return .awaitingRestart
        }
        if confirmsRollback(record: record, observation: observation) {
            return .rolledBack(targetPartition: record.targetPartition)
        }
        return .notApplied(
            targetPartition: record.targetPartition,
            reasons: heldBackReasons(record: record, observation: observation)
        )
    }

    static func evidenceFailures(
        record: ScreenFirmwareActivationRecord,
        observation: ScreenFirmwareDeviceObservation
    ) -> [String] {
        var failures: [String] = []
        if observation.applicationName == nil {
            failures.append("application identity is missing")
        } else if observation.applicationName != record.imageProjectName {
            failures.append("application identity does not match the selected image")
        }
        if observation.version != record.imageVersion {
            failures.append("version does not match \(record.imageVersion)")
        }
        if observation.runningPartition != record.targetPartition {
            failures.append("running partition does not match \(record.targetPartition)")
        }
        if observation.configuredPartition != record.targetPartition {
            failures.append("configured partition does not match \(record.targetPartition)")
        }
        if let elf = record.imageELFSHA256, observation.elfSHA256 != elf {
            failures.append("App ELF SHA-256 does not match")
        }
        guard let health = observation.health else {
            failures.append("OTA health is missing")
            return failures
        }
        if health.state.lowercased() != "valid" {
            failures.append("OTA health state is not valid")
        }
        return failures
    }

    /// The device has never booted the new image: boot still points to the original slot and there is no rollback record.
    private static func heldBackReasons(
        record: ScreenFirmwareActivationRecord,
        observation: ScreenFirmwareDeviceObservation
    ) -> [String] {
        var reasons = [
            "boot still points to \(observation.runningPartition)",
            "device runs \(observation.applicationName ?? "unknown") \(observation.version ?? "unknown version")"
        ]
        if let health = observation.health, health.recovered {
            reasons.append("device recovered from an invalid OTA partition")
        }
        if let state = observation.health?.state, state.lowercased() != "valid" {
            reasons.append("OTA health state is \(state)")
        }
        reasons.append("target partition \(record.targetPartition) was never activated")
        return reasons
    }

    private static func confirmsRollback(
        record: ScreenFirmwareActivationRecord,
        observation: ScreenFirmwareDeviceObservation
    ) -> Bool {
        guard let health = observation.health, health.recovered, !health.pendingVerify else { return false }
        return observation.applicationName == record.imageProjectName
            && health.state.lowercased() == "valid"
            && health.lastInvalidPartition == record.targetPartition
            && observation.runningPartition == observation.configuredPartition
            && ["ota_0", "ota_1"].contains(observation.runningPartition)
            && observation.runningPartition != record.targetPartition
    }
}
