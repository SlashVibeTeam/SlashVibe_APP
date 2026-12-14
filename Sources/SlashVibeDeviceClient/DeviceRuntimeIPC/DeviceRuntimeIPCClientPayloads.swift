import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

// MARK: - Client-side op payload bindings

/// Client-side type bindings, peers of the Core-side server glue (the two sides share no code, and compatibility is pinned
/// by contract tests). The binding.source of the projection context does not cross the wire: the client rebuilds it with this connection's
/// proxy identity, and a new proxy after a helper restart invalidates all old contexts.

struct DeviceRuntimeIPCProjectionContextWire: Codable, Equatable {
    let sessionID: UInt64
    let generation: UInt64
    let deviceInfo: ScreenDeviceInfo
}

struct DeviceRuntimeIPCSendHostDisplayStateArgs: Codable {
    let state: HostDisplayPowerState
    let expectedGeneration: EndpointBindingGeneration
}

struct DeviceRuntimeIPCSendUserActionResultArgs: Codable {
    let result: USBUserActionResult
    let expectedGeneration: EndpointBindingGeneration
}

struct DeviceRuntimeIPCSendOtherDictationResultArgs: Codable {
    let result: USBOtherDictationResult
    let expectedGeneration: EndpointBindingGeneration
}

struct DeviceRuntimeIPCSendRecordingStateArgs: Codable {
    let state: USBRecordingState
    let expectedGeneration: EndpointBindingGeneration
}

struct DeviceRuntimeIPCPublishProjectionArgs: Codable {
    let frames: [ScreenPacketFrame]
    let context: DeviceRuntimeIPCProjectionContextWire
}

struct DeviceRuntimeIPCRequestBoardLEDArgs: Codable {
    let enabled: Bool?
}

struct DeviceRuntimeIPCOTASendRequestArgs: Codable {
    let sessionId: String
    let request: USBMaintenanceRequest
}

struct DeviceRuntimeIPCOTASendDebugCommandArgs: Codable {
    let sessionId: String
    let command: String
}

struct DeviceRuntimeIPCPluginDisplaySubmitFrameArgs: Codable {
    let jpeg: Data
}

enum DeviceRuntimeIPCJSON {
    static func encode<T: Encodable>(_ value: T) -> Data? {
        try? JSONEncoder().encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data?) throws -> T {
        guard let data, let value = try? JSONDecoder().decode(type, from: data) else {
            throw DeviceRuntimeIPCConnectionError.ipc(code: "invalidResult", domainTag: nil, detail: nil)
        }
        return value
    }
}
