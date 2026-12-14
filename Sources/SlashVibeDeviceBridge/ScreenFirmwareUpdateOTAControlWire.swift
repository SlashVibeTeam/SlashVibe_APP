import Foundation

// This file is the OTA control-plane wire DTO private to slashvibe-device-bridge.
// It does not depend on SlashVibeDomain.framework and does not compile Domain sources;
// compatibility with Domain is guaranteed by Tests/SlashVibeTests/Device/FirmwareUpdate/Integration/ScreenFirmwareUpdateOTACommandTests.swift.

enum ScreenFirmwareUpdateControlCommand: String, Codable, Sendable, Equatable {
    case hallQuery = "hall-query"
    case hallStart = "hall-start"
    case hallCancel = "hall-cancel"
    case hallStatus = "hall-status"
    case hallRange = "hall-range"
    case hallStream = "hall-stream"
    case hallLED = "hall-led"
    case hallCapture = "hall-capture"
    case hallCaptureStop = "hall-capture-stop"
    case hallLabel = "hall-label"
    case workflowStatus = "workflow-status"
    case cancelWaiting = "cancel-waiting"
    case workflowReconcile = "workflow-reconcile"
    case resetFailed = "reset-failed"
    case status
    case inspect
    case txusb
    case restart
    case preflight
    case install
    case reconcile
}

struct ScreenFirmwareUpdateControlRequest: Codable, Sendable, Equatable {
    static let currentVersion = 1

    let version: Int
    let id: UUID
    let command: ScreenFirmwareUpdateControlCommand
    let path: String?
    let target: DeviceFirmwareTarget?
    let hallValue: Int?
    let hallCondition: WirelessHallCondition?
    let manifestPath: String?

    init(
        version: Int = Self.currentVersion,
        id: UUID,
        command: ScreenFirmwareUpdateControlCommand,
        path: String? = nil,
        target: DeviceFirmwareTarget? = nil,
        manifestPath: String? = nil,
        hallValue: Int? = nil,
        hallCondition: WirelessHallCondition? = nil
    ) {
        self.version = version
        self.id = id
        self.command = command
        self.path = path
        self.target = target
        self.manifestPath = manifestPath
        self.hallValue = hallValue
        self.hallCondition = hallCondition
    }
}

struct ScreenFirmwareUpdateControlError: Codable, Sendable, Equatable {
    let code: String
    let message: String

    init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

struct ScreenFirmwareUpdateControlResponse: Codable, Sendable, Equatable {
    let version: Int
    let id: UUID?
    let ok: Bool
    let snapshot: ScreenFirmwareUpdateSnapshot?
    let image: ScreenFirmwareImageMetadata?
    let workflowSnapshot: DeviceFirmwareWorkflowSnapshot?
    let deviceSnapshot: DeviceFirmwareUpdateSnapshot?
    let activation: ScreenFirmwareActivationRecord?
    let confirmation: ScreenFirmwareActivationConfirmation?
    let diagnostics: [String]?
    let inspection: ScreenFirmwareDeviceInspection?
    let hallSnapshot: WirelessHallCalibrationSnapshot?
    let error: ScreenFirmwareUpdateControlError?

    init(
        version: Int = ScreenFirmwareUpdateControlRequest.currentVersion,
        id: UUID?,
        ok: Bool,
        snapshot: ScreenFirmwareUpdateSnapshot?,
        image: ScreenFirmwareImageMetadata? = nil,
        activation: ScreenFirmwareActivationRecord? = nil,
        confirmation: ScreenFirmwareActivationConfirmation? = nil,
        inspection: ScreenFirmwareDeviceInspection? = nil,
        diagnostics: [String]? = nil,
        error: ScreenFirmwareUpdateControlError? = nil,
        deviceSnapshot: DeviceFirmwareUpdateSnapshot? = nil,
        workflowSnapshot: DeviceFirmwareWorkflowSnapshot? = nil,
        hallSnapshot: WirelessHallCalibrationSnapshot? = nil
    ) {
        self.hallSnapshot = hallSnapshot
        self.version = version
        self.id = id
        self.ok = ok
        self.snapshot = snapshot
        self.image = image
        self.activation = activation
        self.confirmation = confirmation
        self.diagnostics = diagnostics
        self.inspection = inspection
        self.error = error
        self.workflowSnapshot = workflowSnapshot
        self.deviceSnapshot = deviceSnapshot
    }
}
