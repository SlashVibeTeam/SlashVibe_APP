import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The IPC-layer time limit is a safety net, not the primary timeout mechanism (semantics such as reliable-command retry live inside the helper).
/// Slow ops (audio asset upload, maintenance requests, maintenance sessions, debug sweeps) are relaxed separately.
public struct DeviceRuntimeIPCRequestBudgets: Sendable, Equatable {
    public var general: TimeInterval = 20
    public var acquireSession: TimeInterval = 60
    public var otaSendRequest: TimeInterval = 60
    public var inspectScreenDebug: TimeInterval = 60

    public init(
        general: TimeInterval = 20,
        acquireSession: TimeInterval = 60,
        otaSendRequest: TimeInterval = 60,
        inspectScreenDebug: TimeInterval = 60
    ) {
        self.general = general
        self.acquireSession = acquireSession
        self.otaSendRequest = otaSendRequest
        self.inspectScreenDebug = inspectScreenDebug
    }

    public static let fallback = DeviceRuntimeIPCRequestBudgets()
}

// MARK: - Error mapping

enum DeviceRuntimeIPCClientMapping {
    /// domainTag → Domain errors the Application catches by type; the rest are thrown as-is
    /// (port families that the Application does not catch by case keep a generic error shape).
    static func map<T: Error>(_ error: Error, to type: T.Type) -> Error {
        guard case let DeviceRuntimeIPCConnectionError.ipc(_, domainTag, detail) = error,
              let tag = domainTag else { return error }
        let payload = detail ?? ""
        switch type {
        case is ScreenFirmwareDeviceInspectionError.Type:
            switch tag {
            case "deviceNotReady": return ScreenFirmwareDeviceInspectionError.deviceNotReady
            case "maintenanceActive": return ScreenFirmwareDeviceInspectionError.maintenanceActive
            case "inspectionAlreadyInProgress":
                return ScreenFirmwareDeviceInspectionError.inspectionAlreadyInProgress
            case "responseTimeout": return ScreenFirmwareDeviceInspectionError.responseTimeout
            case "bindingChanged": return ScreenFirmwareDeviceInspectionError.bindingChanged
            case "writeFailed": return ScreenFirmwareDeviceInspectionError.writeFailed(payload)
            default: return error
            }
        case is ScreenFirmwareDeviceRestartError.Type:
            switch tag {
            case "deviceNotReady": return ScreenFirmwareDeviceRestartError.deviceNotReady
            case "maintenanceActive": return ScreenFirmwareDeviceRestartError.maintenanceActive
            case "operationAlreadyInProgress":
                return ScreenFirmwareDeviceRestartError.operationAlreadyInProgress
            case "responseTimeout": return ScreenFirmwareDeviceRestartError.responseTimeout
            case "bindingChanged": return ScreenFirmwareDeviceRestartError.bindingChanged
            case "notSent": return ScreenFirmwareDeviceRestartError.notSent
            case "writeFailed": return ScreenFirmwareDeviceRestartError.writeFailed(payload)
            default: return error
            }
        case is ScreenLEDError.Type:
            // The mapping rule is aligned with the Core-side CDCLEDPort (runtimeSuspended/maintenanceSessionBusy
            // → busy; notConnected/staleWrite/maintenanceSessionReleased → disconnected).
            switch tag {
            case "runtimeSuspended", "maintenanceSessionBusy": return ScreenLEDError.busy
            case "notConnected", "staleWrite", "maintenanceSessionReleased":
                return ScreenLEDError.disconnected
            case "unsupportedCapability": return ScreenLEDError.unsupported
            case "invalidResponse": return ScreenLEDError.invalidResponse
            case "timeout", "responseTimeout": return ScreenLEDError.timeout
            case "cancelled": return ScreenLEDError.cancelled
            case "deviceFailure": return ScreenLEDError.deviceFailure(payload)
            default: return ScreenLEDError.transportFailure(payload)
            }
        case is ControllerUSBCheckError.Type:
            // runtimeSuspended = the install-time maintenance session is active; the inspection path presents it as unavailable.
            switch tag {
            case "notConnected": return ControllerUSBCheckError.notConnected
            case "timeout": return ControllerUSBCheckError.timeout
            case "runtimeSuspended", "maintenanceSessionBusy":
                return ControllerUSBCheckError.unavailable("Screen firmware maintenance is active.")
            case "invalidResponse": return ControllerUSBCheckError.invalidResponse
            default: return ControllerUSBCheckError.unavailable(payload)
            }
        case is MicFirmwareTransportError.Type:
            // runtimeSuspended = the install-time maintenance session is active; notConnected = the Screen link is not ready.
            switch tag {
            case "timeout": return MicFirmwareTransportError.timeout
            case "unsupportedCapability": return MicFirmwareTransportError.unsupportedCapability
            case "runtimeSuspended", "maintenanceSessionBusy":
                return MicFirmwareTransportError.unavailable("Screen firmware maintenance is active.")
            case "notConnected":
                return MicFirmwareTransportError.disconnected("Screen is not connected.")
            case "unavailable": return MicFirmwareTransportError.unavailable(payload)
            case "disconnected": return MicFirmwareTransportError.disconnected(payload)
            case "deviceRejected": return MicFirmwareTransportError.deviceRejected(payload)
            case "unexpectedResponse": return MicFirmwareTransportError.unexpectedResponse(payload)
            default: return MicFirmwareTransportError.unavailable(payload)
            }
        default:
            return error
        }
    }
}

// MARK: - Facade

/// Six-port IPC client. Ports and streams stay stable across helper restarts (consumers hold references that are not swapped out),
/// reconnect is driven by `reconnect(socketPath:)` or the supervisor; a helper crash is equivalent to a device disconnect.
public final class DeviceRuntimeIPCClient: ScreenInputDiagnosticsPort, DevicePluginInputSource, Sendable {
    private final class ProxyToken: Sendable {}

    public let runtime: DeviceRuntimeIPCRuntimeTransport
    public let projection: DeviceRuntimeIPCProjectionTransport
    public let settings: DeviceRuntimeIPCSettingsTransport
    public let debug: DeviceRuntimeIPCDebugTransport
    public let maintenance: DeviceRuntimeIPCFirmwareMaintenanceTransport
    public let pluginDisplay: DeviceRuntimeIPCPluginDisplayTransport
    public let boardLED: DeviceRuntimeIPCLEDPort
    private let connection: DeviceRuntimeIPCConnection
    private let budgets: DeviceRuntimeIPCRequestBudgets
    private let lifecycleMemo: DeviceRuntimeIPCLifecycleMemo

    /// Input diagnostics observation stream; the device reports only after `requestInputDiagnostics()`, with no steady-state traffic.
    public var inputDiagnostics: AsyncStream<ScreenDebugInputDiagnosticsObservation> {
        connection.inputDiagnostics.subscribe(.bufferingOldest(256))
    }

    /// Keys and joystick of the device during streaming: derived by the device runtime from the input state reports at address 1 and emitted only during this period;
    /// forwarded via the current device endpoint to the on-screen service's input routing, in order, one by one.
    public var pluginInputEvents: AsyncStream<DevicePluginDisplayInputEvent> {
        connection.pluginInputEvents.subscribe(.bufferingOldest(256))
    }

    /// Stream of the device's current display channel (delivered after edge detection, so a value is a change: monitor or plugin); for display source
    /// state awareness, latest-wins — a new subscriber immediately gets the most recent channel.
    public var displayChannelStates: AsyncStream<DisplayChannel> {
        connection.displayChannelStates.subscribe(.bufferingNewest(1))
    }

    /// Idle construction: ports are built first, and the connection is established by `connect(socketPath:)` or the supervisor
    /// (when the supervisor restarts the helper, reconnect does not swap port objects).
    public init(
        budgets: DeviceRuntimeIPCRequestBudgets = .fallback,
        log: @escaping @Sendable (String, LogLevel) -> Void = { _, _ in }
    ) {
        let connection = DeviceRuntimeIPCConnection(log: log)
        let proxySource = ObjectIdentifier(ProxyToken())
        let lifecycleMemo = DeviceRuntimeIPCLifecycleMemo()
        self.connection = connection
        self.budgets = budgets
        self.lifecycleMemo = lifecycleMemo
        runtime = DeviceRuntimeIPCRuntimeTransport(
            connection: connection, budgets: budgets, lifecycleMemo: lifecycleMemo)
        projection = DeviceRuntimeIPCProjectionTransport(connection: connection, budgets: budgets, proxySource: proxySource)
        settings = DeviceRuntimeIPCSettingsTransport(connection: connection, budgets: budgets)
        debug = DeviceRuntimeIPCDebugTransport(connection: connection, budgets: budgets)
        maintenance = DeviceRuntimeIPCFirmwareMaintenanceTransport(connection: connection, budgets: budgets)
        pluginDisplay = DeviceRuntimeIPCPluginDisplayTransport(connection: connection, budgets: budgets)
        boardLED = DeviceRuntimeIPCLEDPort(connection: connection, budgets: budgets)
    }

    @discardableResult
    public func connect(
        socketPath: String? = nil, client: String = "slashvibe-mac"
    ) async throws -> DeviceRuntimeIPCCapabilities {
        if let socketPath {
            try await connection.attach(socketPath: socketPath)
        }
        let capabilities = try await connection.handshake(
            client: client, timeout: budgets.general)
        await replayRuntimeStartIfMemoed()
        return capabilities
    }

    /// Reconnect entry after a helper restart: the same convergence path as `connect` (re-handshake + lifecycle replay).
    @discardableResult
    public func reconnect(socketPath: String, client: String = "slashvibe-mac") async throws -> DeviceRuntimeIPCCapabilities {
        try await connect(socketPath: socketPath, client: client)
    }

    /// On session establishment the host-driven device lifecycle is restored: the helper is stateless (first connect and crash restart
    /// are isomorphic), and the `runtime.start` source of truth is memoized on this side. The host's start request may precede session establishment
    /// (the supervisor launching the helper runs concurrently with the coordinator starting; on a path with no session the request fails immediately,
    /// the failure is swallowed by `try?` leaving only the memo), and this replay converges it uniformly.
    private func replayRuntimeStartIfMemoed() async {
        guard lifecycleMemo.load() else { return }
        _ = try? await connection.request(
            DeviceRuntimeIPCOp.runtimeStart.rawValue, args: nil, timeout: budgets.general)
    }

    /// Direct runtime call surface outside the port family (the sending end of HostStateRelay).
    public func sendHostDisplayState(
        _ state: HostDisplayPowerState, expectedGeneration: EndpointBindingGeneration
    ) async throws {
        _ = try await connection.request(
            DeviceRuntimeIPCOp.runtimeSendHostDisplayState.rawValue,
            args: DeviceRuntimeIPCJSON.encode(DeviceRuntimeIPCSendHostDisplayStateArgs(
                state: state, expectedGeneration: expectedGeneration)),
            timeout: budgets.general)
    }

    // MARK: Tutorial polling

    public func requestInputDiagnostics() async throws {
        _ = try await connection.request(
            DeviceRuntimeIPCOp.debugRequestInputDiagnostics.rawValue,
            args: nil, timeout: budgets.general)
    }

    // MARK: CLI control surface reverse registration (the helper serves the socket on the original fixed path; the handler is in this process)

    public func setScreenOTAHandler(
        _ handler: @escaping @Sendable (ScreenFirmwareUpdateControlRequest) async -> ScreenFirmwareUpdateControlResponse
    ) async {
        await connection.setReverseHandler(op: DeviceRuntimeIPCOp.cliScreenOta.rawValue) { args in
            guard let args else { throw DeviceRuntimeIPCError(code: .invalidPayload) }
            return try JSONEncoder().encode(
                await handler(try JSONDecoder().decode(ScreenFirmwareUpdateControlRequest.self, from: args)))
        }
    }

    public func setScreenDebugHandler(
        _ handler: @escaping @Sendable (ScreenDebugControlRequest) async -> ScreenDebugControlResponse
    ) async {
        await connection.setReverseHandler(op: DeviceRuntimeIPCOp.cliScreenDebug.rawValue) { args in
            guard let args else { throw DeviceRuntimeIPCError(code: .invalidPayload) }
            return try JSONEncoder().encode(
                await handler(try JSONDecoder().decode(ScreenDebugControlRequest.self, from: args)))
        }
    }

    public func shutdown() async {
        await connection.shutdown()
    }
}
