import Foundation
import SlashVibeDomain

public enum DeviceFirmwareUpdatePhase: String, Codable, Sendable, Equatable {
    case idle, preparing, transferring, confirming, succeeded, failed, outcomeUnknown
}

public struct DeviceFirmwareImageMetadata: Codable, Sendable, Equatable {
    public let target: DeviceFirmwareTarget
    public let productID: String
    public let version: String
    public let revision: UInt32?
    public let byteCount: Int
    public let sha256: String
    public let crc16: UInt16?

    public init(target: DeviceFirmwareTarget, productID: String, version: String,
                revision: UInt32? = nil, byteCount: Int, sha256: String, crc16: UInt16? = nil) {
        self.target = target
        self.productID = productID
        self.version = version
        self.revision = revision
        self.byteCount = byteCount
        self.sha256 = sha256
        self.crc16 = crc16
    }
}

public struct DeviceFirmwareUpdateSnapshot: Codable, Sendable, Equatable {
    public var operationID: UUID?
    public var target: DeviceFirmwareTarget
    public var phase: DeviceFirmwareUpdatePhase
    public var image: DeviceFirmwareImageMetadata?
    public var progress: ScreenFirmwareTransferProgress?
    public var observation: MicFirmwareObservation?
    public var screen: ScreenFirmwareUpdateSnapshot?
    public var inspection: ScreenFirmwareDeviceInspection?
    public var failure: ScreenFirmwareUpdateFailure?

    public init(target: DeviceFirmwareTarget, phase: DeviceFirmwareUpdatePhase = .idle,
                operationID: UUID? = nil, image: DeviceFirmwareImageMetadata? = nil) {
        self.target = target
        self.phase = phase
        self.operationID = operationID
        self.image = image
    }
}

public enum DeviceFirmwareUpdateError: Error, Sendable, Equatable, LocalizedError {
    case busy
    case invalidRequest(String)
    case unresolvedActivation
    case installationUnverified
    case updateNotApplied(target: DeviceFirmwareTarget, runningRevision: UInt32)
    case activationUnattributable(String)

    public var errorDescription: String? {
        switch self {
        case .busy: "Another device firmware operation is in progress."
        case .invalidRequest(let reason): reason
        case .unresolvedActivation: "Verify the pending device activation, or end the failed task before retrying."
        case .installationUnverified: "The target revision was not continuously confirmed. Verify the result, or end the failed task before retrying."
        case .updateNotApplied(let target, let runningRevision):
            "The \(target.rawValue.uppercased()) still runs another version (revision \(runningRevision)). The update can be retried."
        case .activationUnattributable(let reason):
            "The last update cannot be confirmed automatically. \(reason) End the failed task to check the versions again."
        }
    }
}

public extension DeviceFirmwareUpdateError {
    /// For a pending record that names no Screen: nothing read from any Screen can answer for it.
    static let recordNamesNoScreen = activationUnattributable("The update did not record which Screen it went through.")

    /// Why the `attached` Screen cannot answer for an update that went through the `recorded` one; nil when it can.
    static func unattributable(recorded: DeviceInstanceIdentity?, attached: DeviceInstanceIdentity?) -> Self? {
        guard let recorded else { return recordNamesNoScreen }
        guard let attached else { return .activationUnattributable("The connected Screen reports no identity.") }
        guard attached == recorded else {
            return .activationUnattributable("The update went through another Screen than the one connected.")
        }
        return nil
    }
}

public extension ScreenFirmwareUpdateFailure {
    /// The failed task shown for a record that no read can attribute to the connected device: the record stays until the
    /// user ends the task, and every install is refused until then.
    var keepsUnattributedRecord: Bool {
        !requiresReconciliation && diagnostic?.contains("activationUnattributable") == true
    }
}
