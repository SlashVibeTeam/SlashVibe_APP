import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

// MARK: - Direct-connection surfaces outside the port family (LED / tutorial polling)

/// IPC implementation of LED control; the domainTag → `ScreenLEDError` mapping follows the same rule as
/// the Core-side `CDCLEDPort` mapping of CDCTransportError.
public struct DeviceRuntimeIPCLEDPort: ScreenLEDPort, Sendable {
    let connection: DeviceRuntimeIPCConnection
    let budgets: DeviceRuntimeIPCRequestBudgets

    public func requestLED(enabled: Bool?) async throws -> ScreenLEDObservation {
        do {
            return try DeviceRuntimeIPCJSON.decode(
                ScreenLEDObservation.self,
                from: try await connection.request(
                    DeviceRuntimeIPCOp.debugRequestBoardLED.rawValue,
                    args: DeviceRuntimeIPCJSON.encode(DeviceRuntimeIPCRequestBoardLEDArgs(enabled: enabled)),
                    timeout: budgets.general))
        } catch let error as DeviceRuntimeIPCConnectionError {
            // Disconnect / timeout is device-side semantics within the port family, not an IPC fault.
            switch error {
            case .connClosed: throw ScreenLEDError.disconnected
            case .timeout: throw ScreenLEDError.timeout
            default: throw ScreenLEDError.transportFailure(String(describing: error))
            }
        } catch {
            throw DeviceRuntimeIPCClientMapping.map(error, to: ScreenLEDError.self)
        }
    }
}

// MARK: - OTA session

public struct DeviceRuntimeIPCFirmwareMaintenanceSession: FirmwareMaintenanceSession, Sendable {
    public let events: AsyncStream<FirmwareMaintenanceSessionEvent>
    private let connection: DeviceRuntimeIPCConnection
    private let sessionId: String
    private let budgets: DeviceRuntimeIPCRequestBudgets

    init(connection: DeviceRuntimeIPCConnection, sessionId: String, budgets: DeviceRuntimeIPCRequestBudgets) {
        self.connection = connection
        self.sessionId = sessionId
        self.budgets = budgets
        let upstream = connection.firmwareSessionEvents.subscribe(.bufferingOldest(256))
        let identifier = sessionId
        events = AsyncStream(bufferingPolicy: .bufferingOldest(256)) { continuation in
            let task = Task {
                for await carrier in upstream where carrier.sessionId == identifier {
                    continuation.yield(carrier.event)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func send(_ request: USBMaintenanceRequest) async throws {
        // One request including the request header is at most 519 bytes and needs no chunking.
        _ = try await connection.request(
            DeviceRuntimeIPCOp.otaSessionSendRequest.rawValue,
            args: DeviceRuntimeIPCJSON.encode(DeviceRuntimeIPCOTASendRequestArgs(
                sessionId: sessionId, request: request)),
            timeout: budgets.otaSendRequest)
    }

    public func send(debugCommand: String) async throws {
        _ = try await connection.request(
            DeviceRuntimeIPCOp.otaSessionSendDebugCommand.rawValue,
            args: DeviceRuntimeIPCJSON.encode(DeviceRuntimeIPCOTASendDebugCommandArgs(
                sessionId: sessionId, command: debugCommand)),
            timeout: budgets.otaSendRequest)
    }

    public func release() async {
        _ = try? await connection.request(
            DeviceRuntimeIPCOp.otaSessionRelease.rawValue,
            args: DeviceRuntimeIPCJSON.encode(sessionId),
            timeout: budgets.general)
    }
}
