import Foundation

// Wire DTOs private to slashvibe-device-bridge; they do not depend on SlashVibeDomain.framework and do not
// compile Domain sources. Compatibility with Domain is pinned by
// Tests/SlashVibeTests/Device/FirmwareUpdate/Integration/ScreenFirmwareUpdateOTACommandTests.swift.

struct DeviceInstanceIdentity: RawRepresentable, Hashable, Sendable, Codable {
    let rawValue: String
}

enum DeviceEndpointStatus: String, Hashable, Sendable, Codable {
    case disconnected
    case connecting
    case ready
    case degraded
    case failed
}

struct ScreenFirmwareDeviceInspection: Codable, Sendable, Equatable {
    let observation: ScreenFirmwareDeviceObservation
    let deviceIdentity: DeviceInstanceIdentity?
    let endpointStatus: DeviceEndpointStatus?
}

struct EndpointBindingGeneration: RawRepresentable, Hashable, Comparable, Codable, Sendable {
    static let initial = EndpointBindingGeneration(rawValue: 0)

    let rawValue: UInt64

    init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    func advanced() -> Self {
        precondition(rawValue < UInt64.max, "Endpoint binding generation exhausted")
        return EndpointBindingGeneration(rawValue: rawValue + 1)
    }
}

struct ScreenFirmwareDeviceHealth: Codable, Sendable, Equatable {
    let state: String
    let pendingVerify: Bool

    init(state: String, pendingVerify: Bool) {
        self.state = state
        self.pendingVerify = pendingVerify
    }
}

struct ScreenFirmwareDeviceObservation: Codable, Sendable, Equatable {
    let bindingGeneration: EndpointBindingGeneration
    let applicationName: String?
    let version: String?
    let runningPartition: String
    let configuredPartition: String
    let health: ScreenFirmwareDeviceHealth?
    let elfSHA256: String?
    let uiAssets: ScreenUIAssetObservation?
    let uiOTASlots: [ScreenUIOTASlotObservation]?

    init(
        bindingGeneration: EndpointBindingGeneration,
        applicationName: String?,
        version: String?,
        runningPartition: String,
        configuredPartition: String,
        health: ScreenFirmwareDeviceHealth?,
        elfSHA256: String? = nil,
        uiAssets: ScreenUIAssetObservation? = nil,
        uiOTASlots: [ScreenUIOTASlotObservation]? = nil
    ) {
        self.bindingGeneration = bindingGeneration
        self.applicationName = applicationName
        self.version = version
        self.runningPartition = runningPartition
        self.configuredPartition = configuredPartition
        self.health = health
        self.elfSHA256 = elfSHA256
        self.uiAssets = uiAssets
        self.uiOTASlots = uiOTASlots
    }
}
