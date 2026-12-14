import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

// MARK: - Six-port implementation

/// Runtime lifecycle memo: after a helper restart the client replays `runtime.start`,
/// restoring the device lifecycle state the host has driven (ADR 0009 "Lifecycle is bound to the host; no resident service").
final class DeviceRuntimeIPCLifecycleMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false

    func load() -> Bool {
        lock.withLock { started }
    }

    func store(_ value: Bool) {
        lock.withLock { started = value }
    }
}

public struct DeviceRuntimeIPCRuntimeTransport: ScreenRuntimeTransport, Sendable {
    let connection: DeviceRuntimeIPCConnection
    let budgets: DeviceRuntimeIPCRequestBudgets
    let lifecycleMemo: DeviceRuntimeIPCLifecycleMemo

    public var inboundEvents: AsyncStream<ScreenInboundObservation> {
        connection.inboundEvents.subscribe(.bufferingOldest(1024))
    }

    public var connectionStates: AsyncStream<ScreenConnectionState> {
        connection.connectionStates.subscribe(.bufferingNewest(1))
    }

    public var supportsFragmentation: Bool {
        connection.capabilityBox.load()?.supportsFragmentation ?? false
    }

    public var supportsBidirectionalEvents: Bool {
        connection.capabilityBox.load()?.supportsBidirectionalEvents ?? false
    }

    public func start() async {
        _ = try? await connection.request(
            DeviceRuntimeIPCOp.runtimeStart.rawValue, args: nil, timeout: budgets.general)
        lifecycleMemo.store(true)
    }

    public func stop() async {
        _ = try? await connection.request(
            DeviceRuntimeIPCOp.runtimeStop.rawValue, args: nil, timeout: budgets.general)
        lifecycleMemo.store(false)
    }

    public func sendInputCommand(_ input: ScreenInputEventKind) async throws {
        _ = try await connection.request(
            DeviceRuntimeIPCOp.runtimeSendInputCommand.rawValue,
            args: DeviceRuntimeIPCJSON.encode(input),
            timeout: budgets.general)
    }

    public func sendUserActionResult(
        _ result: USBUserActionResult, expectedGeneration: EndpointBindingGeneration
    ) async throws {
        _ = try await connection.request(
            DeviceRuntimeIPCOp.runtimeSendUserActionResult.rawValue,
            args: DeviceRuntimeIPCJSON.encode(DeviceRuntimeIPCSendUserActionResultArgs(
                result: result, expectedGeneration: expectedGeneration)),
            timeout: budgets.general)
    }

    public func sendOtherDictationResult(
        _ result: USBOtherDictationResult, expectedGeneration: EndpointBindingGeneration
    ) async throws {
        _ = try await connection.request(
            DeviceRuntimeIPCOp.runtimeSendOtherDictationResult.rawValue,
            args: DeviceRuntimeIPCJSON.encode(DeviceRuntimeIPCSendOtherDictationResultArgs(
                result: result, expectedGeneration: expectedGeneration)),
            timeout: budgets.general)
    }

    public func sendRecordingState(
        _ state: USBRecordingState, expectedGeneration: EndpointBindingGeneration
    ) async throws {
        _ = try await connection.request(
            DeviceRuntimeIPCOp.runtimeSendRecordingState.rawValue,
            args: DeviceRuntimeIPCJSON.encode(DeviceRuntimeIPCSendRecordingStateArgs(
                state: state, expectedGeneration: expectedGeneration)),
            timeout: budgets.general)
    }
}

public struct DeviceRuntimeIPCProjectionTransport: DisplayProjectionTransport, Sendable {
    let connection: DeviceRuntimeIPCConnection
    let budgets: DeviceRuntimeIPCRequestBudgets
    /// Proxy identity: the client-side stand-in for binding.source, with the same lifecycle as this connection.
    let proxySource: ObjectIdentifier

    public var hasCurrentProjectionBinding: Bool {
        connection.capabilityBox.load()?.hasCurrentProjectionBinding ?? false
    }

    /// Port methods are synchronous reads; IPC emulates them with a blocking bridge (a local socket round trip is microseconds, 2 s safety net,
    /// timeout/disconnect returns nil — the same semantics as "no current binding" in-process).
    public func currentProjectionContext(
        expectedGeneration: EndpointBindingGeneration
    ) -> CDCProjectionContext? {
        final class ResultBox: @unchecked Sendable {
            var value: CDCProjectionContext?
        }
        let box = ResultBox()
        let semaphore = DispatchSemaphore(value: 0)
        let connection = connection
        let proxySource = proxySource
        Task.detached(priority: .userInitiated) {
            defer { semaphore.signal() }
            guard let result = try? await connection.request(
                DeviceRuntimeIPCOp.projectionCurrentProjectionContext.rawValue,
                args: DeviceRuntimeIPCJSON.encode(expectedGeneration),
                timeout: 2) else { return }
            guard let wire = try? DeviceRuntimeIPCJSON.decode(
                DeviceRuntimeIPCProjectionContextWire.self, from: result) else { return }
            box.value = CDCProjectionContext(
                binding: CDCSessionBinding(
                    source: proxySource, sessionID: wire.sessionID, generation: wire.generation),
                deviceInfo: wire.deviceInfo)
        }
        guard semaphore.wait(timeout: .now() + 2.5) == .success else { return nil }
        return box.value
    }

    public var snapshotResults: AsyncStream<DisplaySnapshotResult> {
        connection.projectionResults.subscribe(.bufferingOldest(256))
    }

    public func publishProjection(
        _ frames: [ScreenPacketFrame],
        context: CDCProjectionContext
    ) async -> DisplayProjectionReceipt {
        let args = DeviceRuntimeIPCPublishProjectionArgs(
            frames: frames,
            context: DeviceRuntimeIPCProjectionContextWire(
                sessionID: context.binding.sessionID,
                generation: context.binding.generation,
                deviceInfo: context.deviceInfo))
        guard let result = try? await connection.request(
            DeviceRuntimeIPCOp.projectionPublishProjection.rawValue,
            args: DeviceRuntimeIPCJSON.encode(args),
            timeout: budgets.general) else { return .unavailable }
        return (try? DeviceRuntimeIPCJSON.decode(DisplayProjectionReceipt.self, from: result)) ?? .unavailable
    }
}

/// IPC client surface of the plugin display session (`pluginDisplay.*` ops). The response to submitFrame comes back only after the
/// runtime-side bulk write completes, and the App side drives latest-wins admission
/// with the response arriving as the "write complete" signal.
public struct DeviceRuntimeIPCPluginDisplayTransport: Sendable {
    let connection: DeviceRuntimeIPCConnection
    let budgets: DeviceRuntimeIPCRequestBudgets

    /// Returns after the device enters streaming; throws if the device is not in the loop, in maintenance, or has not completed the switch.
    public func startSession() async throws {
        _ = try await connection.request(
            DeviceRuntimeIPCOp.pluginDisplayStartSession.rawValue,
            args: nil,
            timeout: budgets.general)
    }

    public func submitFrame(jpeg: Data) async throws {
        _ = try await connection.request(
            DeviceRuntimeIPCOp.pluginDisplaySubmitFrame.rawValue,
            args: DeviceRuntimeIPCJSON.encode(DeviceRuntimeIPCPluginDisplaySubmitFrameArgs(jpeg: jpeg)),
            timeout: budgets.general)
    }

    public func stopSession() async throws {
        _ = try await connection.request(
            DeviceRuntimeIPCOp.pluginDisplayStopSession.rawValue,
            args: nil,
            timeout: budgets.general)
    }
}

public struct DeviceRuntimeIPCSettingsTransport: ScreenSettingsTransport, Sendable {
    let connection: DeviceRuntimeIPCConnection
    let budgets: DeviceRuntimeIPCRequestBudgets

    public var settingsResponses: AsyncStream<ScreenSettingsResponse> {
        connection.settingsResponses.subscribe(.bufferingOldest(256))
    }

    public var connectionStates: AsyncStream<ScreenConnectionState> {
        connection.connectionStates.subscribe(.bufferingNewest(1))
    }

    public func sendSettingsCommand(_ command: ScreenSettingsCommand) async throws {
        _ = try await connection.request(
            DeviceRuntimeIPCOp.settingsSendSettingsCommand.rawValue,
            args: DeviceRuntimeIPCJSON.encode(command),
            timeout: budgets.general)
    }

}

public struct DeviceRuntimeIPCDebugTransport: ScreenDebugTransport, Sendable {
    let connection: DeviceRuntimeIPCConnection
    let budgets: DeviceRuntimeIPCRequestBudgets

    public func queryRunningFirmwareHealth() async throws -> ScreenFirmwareHealthSnapshot {
        try DeviceRuntimeIPCJSON.decode(
            ScreenFirmwareHealthSnapshot.self,
            from: try await connection.request(
                DeviceRuntimeIPCOp.debugQueryRunningFirmwareHealth.rawValue,
                args: nil, timeout: budgets.general))
    }

    public func queryRunningFirmwareVersion() async throws -> String {
        try DeviceRuntimeIPCJSON.decode(
            String.self,
            from: try await connection.request(
                DeviceRuntimeIPCOp.debugQueryRunningFirmwareVersion.rawValue,
                args: nil, timeout: budgets.general))
    }

    public func readTXBattery() async throws -> TXBatteryObservation {
        try DeviceRuntimeIPCJSON.decode(
            TXBatteryObservation.self,
            from: try await connection.request(
                DeviceRuntimeIPCOp.debugReadTXBattery.rawValue,
                args: nil, timeout: budgets.general))
    }

    public func sendInputCommand(_ input: ScreenInputEventKind) async throws {
        _ = try await connection.request(
            DeviceRuntimeIPCOp.debugSendInputCommand.rawValue,
            args: DeviceRuntimeIPCJSON.encode(input),
            timeout: budgets.general)
    }

    public func inspectScreenDebug() async throws -> ScreenDebugInspection {
        try DeviceRuntimeIPCJSON.decode(
            ScreenDebugInspection.self,
            from: try await connection.request(
                DeviceRuntimeIPCOp.debugInspectScreenDebug.rawValue,
                args: nil, timeout: budgets.inspectScreenDebug))
    }
}

public struct DeviceRuntimeIPCFirmwareMaintenanceTransport:
    FirmwareMaintenanceSessionStarter, ScreenFirmwareDeviceInspector, ScreenFirmwareDeviceRestartPort,
    DeviceLightMaintenanceSource, Sendable {
    let connection: DeviceRuntimeIPCConnection
    let budgets: DeviceRuntimeIPCRequestBudgets

    public func acquireFirmwareUpdateSession() async throws -> any FirmwareMaintenanceSession {
        let sessionId = try DeviceRuntimeIPCJSON.decode(
            String.self,
            from: try await connection.request(
                DeviceRuntimeIPCOp.maintenanceAcquireSession.rawValue,
                args: nil, timeout: budgets.acquireSession))
        return DeviceRuntimeIPCFirmwareMaintenanceSession(connection: connection, sessionId: sessionId, budgets: budgets)
    }

    public func inspectCurrentDevice() async throws -> ScreenFirmwareDeviceObservation {
        do {
            return try DeviceRuntimeIPCJSON.decode(
                ScreenFirmwareDeviceObservation.self,
                from: try await connection.request(
                    DeviceRuntimeIPCOp.maintenanceInspectCurrentDevice.rawValue,
                    args: nil, timeout: budgets.general))
        } catch {
            throw DeviceRuntimeIPCClientMapping.map(error, to: ScreenFirmwareDeviceInspectionError.self)
        }
    }

    public func queryRunningFirmwareVersion() async throws -> String {
        do {
            return try DeviceRuntimeIPCJSON.decode(
                String.self,
                from: try await connection.request(
                    DeviceRuntimeIPCOp.maintenanceQueryRunningFirmwareVersion.rawValue,
                    args: nil, timeout: budgets.general))
        } catch {
            throw DeviceRuntimeIPCClientMapping.map(error, to: ScreenFirmwareDeviceInspectionError.self)
        }
    }

    public func queryControllerUSBStatus() async throws -> ControllerUSBObservation {
        do {
            return try DeviceRuntimeIPCJSON.decode(
                ControllerUSBObservation.self,
                from: try await connection.request(
                    DeviceRuntimeIPCOp.maintenanceQueryControllerUSB.rawValue,
                    args: nil, timeout: budgets.general))
        } catch {
            throw DeviceRuntimeIPCClientMapping.map(error, to: ControllerUSBCheckError.self)
        }
    }

    public func queryMicFirmwareStatus(target: DeviceFirmwareTarget) async throws -> MicFirmwareObservation {
        do {
            return try DeviceRuntimeIPCJSON.decode(
                MicFirmwareObservation.self,
                from: try await connection.request(
                    DeviceRuntimeIPCOp.maintenanceQueryMicStatus.rawValue,
                    args: DeviceRuntimeIPCJSON.encode(target), timeout: budgets.general))
        } catch {
            throw DeviceRuntimeIPCClientMapping.map(error, to: MicFirmwareTransportError.self)
        }
    }

    public func restartCurrentDevice() async throws {
        do {
            _ = try await connection.request(
                DeviceRuntimeIPCOp.maintenanceRestartCurrentDevice.rawValue,
                args: nil, timeout: budgets.general)
        } catch {
            throw DeviceRuntimeIPCClientMapping.map(error, to: ScreenFirmwareDeviceRestartError.self)
        }
    }
}
