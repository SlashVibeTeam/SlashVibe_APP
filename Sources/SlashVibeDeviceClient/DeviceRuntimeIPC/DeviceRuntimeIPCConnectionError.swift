import Foundation
import SlashVibeDeviceProtocols

enum DeviceRuntimeIPCConnectionError: Error, Equatable {
    case connectFailed(Int32)
    case timeout
    case connClosed
    case capacityExceeded
    case ipc(code: String, domainTag: String?, detail: String?)

    init(_ error: DeviceRuntimeIPCError) {
        switch error.code {
        case .timeout: self = .timeout
        case .connClosed: self = .connClosed
        case .capacityExceeded: self = .capacityExceeded
        case .unsupportedVersion, .unknownOp, .invalidPayload, .notReady:
            self = .ipc(code: error.code.rawValue, domainTag: error.domainTag, detail: error.detail)
        case .domainError:
            self = .ipc(code: error.code.rawValue, domainTag: error.domainTag, detail: error.detail)
        }
    }
}
