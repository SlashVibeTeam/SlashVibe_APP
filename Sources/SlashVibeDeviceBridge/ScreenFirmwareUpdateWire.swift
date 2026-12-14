import Foundation

// Wire DTOs private to slashvibe-device-bridge; they do not depend on SlashVibeDomain.framework and do not
// compile Domain sources. Compatibility with Domain is pinned by
// Tests/SlashVibeTests/Device/FirmwareUpdate/Integration/ScreenFirmwareUpdateOTACommandTests.swift.

struct ScreenFirmwareActivationRecord: Codable, Sendable, Equatable {
    let operationID: UUID
    let imageSHA256: String
    let imageProjectName: String
    let imageVersion: String
    let imageByteCount: Int
    let targetPartition: String
    let createdAt: Date
    var bundle: ScreenFirmwareBundleActivation?

    init(
        operationID: UUID,
        imageSHA256: String,
        imageProjectName: String,
        imageVersion: String,
        imageByteCount: Int,
        targetPartition: String,
        createdAt: Date,
        bundle: ScreenFirmwareBundleActivation? = nil
    ) {
        self.operationID = operationID
        self.imageSHA256 = imageSHA256
        self.imageProjectName = imageProjectName
        self.imageVersion = imageVersion
        self.imageByteCount = imageByteCount
        self.targetPartition = targetPartition
        self.createdAt = createdAt
        self.bundle = bundle
    }
}

struct ScreenFirmwareActivationConfirmation: Codable, Sendable, Equatable {
    let operationID: UUID
    let observation: ScreenFirmwareDeviceObservation

    init(operationID: UUID, observation: ScreenFirmwareDeviceObservation) {
        self.operationID = operationID
        self.observation = observation
    }
}

struct ScreenFirmwareImageMetadata: Codable, Sendable, Equatable {
    let url: URL
    let displayName: String
    let projectName: String
    let version: String
    let buildDate: String
    let byteCount: Int
    let sha256: String
    let elfSHA256: String?

    init(
        url: URL,
        displayName: String,
        projectName: String,
        version: String,
        buildDate: String,
        byteCount: Int,
        sha256: String,
        elfSHA256: String? = nil
    ) {
        self.url = url
        self.displayName = displayName
        self.projectName = projectName
        self.version = version
        self.buildDate = buildDate
        self.byteCount = byteCount
        self.sha256 = sha256
        self.elfSHA256 = elfSHA256
    }
}

enum ScreenFirmwareUpdatePhase: String, Codable, Sendable, Equatable {
    case idle
    case preparing
    case transferring
    case awaitingReconciliation
    case outcomeUnknown
    case failed
}

struct ScreenFirmwareTransferProgress: Codable, Sendable, Equatable {
    let completedByteCount: Int
    let totalByteCount: Int

    init(completedByteCount: Int, totalByteCount: Int) {
        self.completedByteCount = completedByteCount
        self.totalByteCount = totalByteCount
    }
}

struct ScreenFirmwareUpdateFailure: Codable, Sendable, Equatable {
    let description: String
    let requiresReconciliation: Bool
    /// Kept consistent with the same-named field in Domain: error case names and associated values, shared by the UI and the CLI.
    let diagnostic: String?

    init(description: String, requiresReconciliation: Bool, diagnostic: String? = nil) {
        self.description = description
        self.requiresReconciliation = requiresReconciliation
        self.diagnostic = diagnostic
    }
}

struct ScreenFirmwareUpdateSnapshot: Codable, Sendable, Equatable {
    let phase: ScreenFirmwareUpdatePhase
    let image: ScreenFirmwareImageMetadata?
    let progress: ScreenFirmwareTransferProgress?
    let targetPartition: String?
    let failure: ScreenFirmwareUpdateFailure?

    init(
        phase: ScreenFirmwareUpdatePhase,
        image: ScreenFirmwareImageMetadata?,
        progress: ScreenFirmwareTransferProgress?,
        targetPartition: String?,
        failure: ScreenFirmwareUpdateFailure?
    ) {
        self.phase = phase
        self.image = image
        self.progress = progress
        self.targetPartition = targetPartition
        self.failure = failure
    }

    static let idle = ScreenFirmwareUpdateSnapshot(
        phase: .idle,
        image: nil,
        progress: nil,
        targetPartition: nil,
        failure: nil
    )
}

struct ScreenUIAssetMetadata: Codable, Sendable, Equatable {
    let byteCount: Int
    let sha256: String
    let schema: Int
    let packVersion: String

    init(byteCount: Int, sha256: String, schema: Int, packVersion: String) {
        self.byteCount = byteCount
        self.sha256 = sha256
        self.schema = schema
        self.packVersion = packVersion
    }
}

struct ScreenUIAssetObservation: Codable, Sendable, Equatable {
    let partition: String
    let byteCount: Int
    let sha256: String?
    let schema: Int
    let packVersion: String?
    let ready: Bool
    let verified: Bool
    let bundleID: String?

    init(partition: String, byteCount: Int, sha256: String?, schema: Int,
                packVersion: String?, ready: Bool, verified: Bool, bundleID: String?) {
        self.partition = partition
        self.byteCount = byteCount
        self.sha256 = sha256
        self.schema = schema
        self.packVersion = packVersion
        self.ready = ready
        self.verified = verified
        self.bundleID = bundleID
    }
}

struct ScreenUIOTASlotObservation: Codable, Sendable, Equatable {
    let slot: String
    let phase: String
    let bundleID: String?
    let appSHA256: String?
    let assetSHA256: String?
    let assetByteCount: Int
    init(slot: String, phase: String, bundleID: String?, appSHA256: String?,
                assetSHA256: String?, assetByteCount: Int) {
        self.slot = slot
        self.phase = phase
        self.bundleID = bundleID
        self.appSHA256 = appSHA256
        self.assetSHA256 = assetSHA256
        self.assetByteCount = assetByteCount
    }
}

struct ScreenFirmwareBundleActivation: Codable, Sendable, Equatable {
    let bundleID: String
    let resources: ScreenUIAssetMetadata
    let targetAssetsPartition: String
    let originalRunningPartition: String
    let originalConfiguredPartition: String
    let originalELFSHA256: String
    let appELFSHA256: String
    let hardwareProfile: String?
    var activationEndAttempted: Bool

    init(bundleID: String, resources: ScreenUIAssetMetadata,
                targetAssetsPartition: String, originalRunningPartition: String,
                originalConfiguredPartition: String, originalELFSHA256: String,
                appELFSHA256: String, hardwareProfile: String? = nil, activationEndAttempted: Bool = false) {
        self.bundleID = bundleID
        self.resources = resources
        self.targetAssetsPartition = targetAssetsPartition
        self.originalRunningPartition = originalRunningPartition
        self.originalConfiguredPartition = originalConfiguredPartition
        self.originalELFSHA256 = originalELFSHA256
        self.appELFSHA256 = appELFSHA256
        self.hardwareProfile = hardwareProfile
        self.activationEndAttempted = activationEndAttempted
    }
}
