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

extension DeviceRuntimeIPCConnection {
    /// The helper has one exclusive maintenance slot. Until a late grant or
    /// release is settled, another acquisition could make recovery ambiguous.
    enum Maintenance {
        case acquiring(UUID, TimeInterval)
        case abandoned(UUID, TimeInterval, Task<Void, Never>)
        case held(String)
        case releasing(String, Task<Void, Never>)
    }

    func acquireMaintenance(budgets: DeviceRuntimeIPCRequestBudgets) async throws -> String {
        try Task.checkCancellation()
        let original = try maintenanceConnection()
        // Cancelling the TX wait immediately requests another session to hide
        // the OTA page. The abandoned request can still turn into a release.
        if case .abandoned(_, _, let expiry) = maintenance { await expiry.value }
        if case .releasing(_, let release) = maintenance { await release.value }
        try Task.checkCancellation()
        guard try maintenanceConnection() == original else { throw DeviceRuntimeIPCConnectionError.connClosed }
        guard maintenance == nil else {
            throw DeviceRuntimeIPCConnectionError(DeviceRuntimeIPCError(
                code: .domainError, domainTag: "maintenanceSessionBusy", detail: "maintenanceSessionBusy"))
        }
        let id = UUID()
        maintenance = .acquiring(id, budgets.general)
        defer {
            if case .acquiring(id, _) = maintenance { maintenance = nil }
        }
        let result = try await request(
            DeviceRuntimeIPCOp.maintenanceAcquireSession.rawValue, args: nil, timeout: budgets.acquireSession, id: id)
        guard case .acquiring(id, _) = maintenance else { throw DeviceRuntimeIPCConnectionError.connClosed }
        guard let token = acceptGrant(result) else { throw DeviceRuntimeIPCConnectionError.connClosed }
        if Task.isCancelled {
            await releaseMaintenance(token, timeout: budgets.general)
            throw CancellationError()
        }
        return token
    }

    func reclaimLateGrant(_ response: DeviceRuntimeIPCResponse) {
        guard case .abandoned(response.id, let timeout, let expiry) = maintenance else { return }
        expiry.cancel()
        maintenance = nil
        guard response.ok, let token = acceptGrant(response.result) else { return }
        beginRelease(token, timeout: timeout)
    }

    private func acceptGrant(_ result: Data?) -> String? {
        do {
            let token = try DeviceRuntimeIPCJSON.decode(String.self, from: result)
            maintenance = .held(token)
            return token
        } catch {
            maintenanceUnconfirmed("maintenance grant has no usable session ID error=\(error)")
            return nil
        }
    }

    func releaseMaintenance(_ token: String, timeout: TimeInterval) async {
        if case .held(token) = maintenance { beginRelease(token, timeout: timeout) }
        if case .releasing(token, let release) = maintenance { await release.value }
    }

    /// Cleanup owns its own cancellation status. A failed release leaves the
    /// helper's teardown as the only way to guarantee the Screen is returned.
    private func beginRelease(_ token: String, timeout: TimeInterval) {
        let release = Task {
            guard case .releasing(token, _) = maintenance else { return }
            do {
                _ = try await request(DeviceRuntimeIPCOp.otaSessionRelease.rawValue,
                                      args: DeviceRuntimeIPCJSON.encode(token), timeout: timeout)
                if case .releasing(token, _) = maintenance { maintenance = nil }
            } catch {
                guard case .releasing(token, _) = maintenance else { return }
                maintenanceUnconfirmed("maintenance release unconfirmed error=\(error)")
            }
        }
        maintenance = .releasing(token, release)
    }
}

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
        await connection.releaseMaintenance(sessionId, timeout: budgets.general)
    }
}
