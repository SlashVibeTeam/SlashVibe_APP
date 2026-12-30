import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceClient
import SlashVibeDeviceProtocols
import SlashVibeInfrastructure

/// Production and integration tests share one Screen assembly. One monitor supplies the
/// task board and receives replies. Both directions use the same active device endpoint.
@MainActor
enum ScreenComposition {
    struct Result {
        /// The current device endpoint as the coordinator sees it: real device and simulated device are relayed through it.
        let deviceEndpoint: ActiveDeviceEndpoint
        let screenCoordinator: ScreenCoordinator
    }

    /// The coordinator talks only to the "current device endpoint": real device and simulated device are relayed through it.
    /// It is made apart from the coordinator so that other readers of the device can have their replies numbered by it.
    ///
    /// - Parameters:
    ///   - runtimePort, inputDiagnostics, pluginInput, projectionPort: the real device's ports; no device is connected while the simulated device is the current endpoint.
    ///   - simulatedDevice: nil when the host provides no simulated device.
    static func makeDeviceEndpoint(
        runtimePort: any ScreenRuntimeTransport,
        inputDiagnostics: any ScreenInputDiagnosticsPort,
        pluginInput: any DevicePluginInputSource,
        projectionPort: any DisplayProjectionTransport,
        simulatedDevice: (any SimulatedEndpointLifecycle)?
    ) -> ActiveDeviceEndpoint {
        ActiveDeviceEndpoint(
            transport: runtimePort,
            projectionPublisher: DeviceRuntimeIPCProjectionPublisher(transport: projectionPort),
            diagnostics: inputDiagnostics,
            pluginInput: pluginInput,
            simulated: simulatedDevice
        )
    }

    /// - Parameters:
    ///   - monitor: observed for the snapshot, and answered through when the user answers a question or an approval on the device.
    ///   - deviceEndpointStore: the endpoint registry the coordinator admits device events against.
    ///   - deviceEndpoint: the current device endpoint, from `makeDeviceEndpoint`.
    static func make(
        monitor: any AgentMonitorSnapshotSource & AgentMonitorResponsePort,
        deviceEndpointStore: DeviceEndpointStore,
        deviceEndpoint: ActiveDeviceEndpoint,
        voiceCoordinator: any DisplayVoiceStateSource,
        voiceInputHandler: ScreenCoordinator.VoiceInputHandler? = nil,
        screenOtherDictation: (any ScreenOtherDictationPort)? = nil,
        undoCurrentInputHandler: @escaping ScreenCoordinator.UndoHandler = {},
        deviceVoice: ScreenVoiceInputCoordinator? = nil,
        txBatteryHandler: @escaping @Sendable (USBTXBattery, EndpointBindingGeneration) -> Void = { _, _ in },
        tokenMetricsObservation: (any TokenMetricsStreamSource)? = nil,
        externalAppFocus: (any HostApplicationFocusPort)? = nil,
        jumpPort: (any JumpAnchorExecutionPort)? = nil,
        hostScrollRouter: HostConversationScrollRouter? = nil,
        logHandler: (@Sendable (String, LogLevel) -> Void)? = nil,
        sessionOrdering: @escaping @Sendable () -> AgentSessionOrdering = { .default },
        keymap: (@Sendable () -> Keymap)? = nil,
        frontmostApplication: @escaping @Sendable () -> String? = { nil },
        keymapStepRunner: KeymapStepRunner? = nil,
        keymapBuiltinHandler: @escaping ScreenCoordinator.KeymapHandler = { _ in }
    ) -> Result {
        let screenCoordinator = ScreenCoordinator(
            voiceCoordinator: voiceCoordinator,
            taskObservation: monitor,
            responsePort: monitor,
            transport: deviceEndpoint,
            projectionPublisher: deviceEndpoint,
            endpointStore: deviceEndpointStore,
            voiceInputHandler: voiceInputHandler,
            screenOtherDictation: screenOtherDictation,
            undoCurrentInputHandler: undoCurrentInputHandler,
            deviceVoice: deviceVoice,
            txBatteryHandler: txBatteryHandler,
            tokenMetricsObservation: tokenMetricsObservation,
            externalAppFocus: externalAppFocus,
            jumpPort: jumpPort,
            hostScrollRouter: hostScrollRouter,
            logHandler: logHandler,
            sessionOrdering: sessionOrdering,
            keymap: keymap,
            frontmostApplication: frontmostApplication,
            keymapStepRunner: keymapStepRunner,
            keymapBuiltinHandler: keymapBuiltinHandler
        )
        return Result(deviceEndpoint: deviceEndpoint, screenCoordinator: screenCoordinator)
    }
}
