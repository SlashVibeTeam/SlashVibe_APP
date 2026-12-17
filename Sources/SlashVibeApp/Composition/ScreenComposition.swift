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

    /// - Parameters:
    ///   - monitor: observed for the snapshot, and answered through when the user answers a question or an approval on the device.
    ///   - deviceEndpointStore: the endpoint registry the coordinator admits device events against.
    ///   - runtimePort, inputDiagnostics, pluginInput, projectionPort: the real device's ports; no device is connected while the simulated device is the current endpoint.
    ///   - simulatedDevice: nil when the host provides no simulated device.
    static func make(
        monitor: any AgentMonitorSnapshotSource & AgentMonitorResponsePort,
        deviceEndpointStore: DeviceEndpointStore,
        runtimePort: any ScreenRuntimeTransport,
        inputDiagnostics: any ScreenInputDiagnosticsPort,
        pluginInput: any DevicePluginInputSource,
        projectionPort: any DisplayProjectionTransport,
        simulatedDevice: (any SimulatedEndpointLifecycle)?,
        voiceCoordinator: any DisplayVoiceStateSource,
        voiceInputHandler: (@MainActor (PhysicalControlEventKind, VoiceTarget, USBInputReport.OtherCandidate?) -> Void)? = nil,
        screenOtherDictation: (any ScreenOtherDictationPort)? = nil,
        undoCurrentInputHandler: @escaping @MainActor () -> Void = {},
        voiceInputResetHandler: @escaping @MainActor () -> Void = {},
        txBatteryHandler: @escaping @MainActor (USBTXBattery, EndpointBindingGeneration) -> Void = { _, _ in },
        tokenMetricsObservation: (any TokenMetricsStreamSource)? = nil,
        externalAppFocus: (any HostApplicationFocusPort)? = nil,
        jumpPort: (any JumpAnchorExecutionPort)? = nil,
        hostScrollPort: (any HostConversationScrollPort)? = nil,
        logHandler: (@Sendable (String, LogLevel) -> Void)? = nil,
        sessionOrdering: @escaping @MainActor () -> AgentSessionOrdering = { .default },
        keymap: (@MainActor () -> Keymap)? = nil,
        frontmostApplication: @escaping @MainActor () -> String? = { nil },
        keymapActionHandler: @escaping @MainActor (KeymapAction) -> Void = { _ in }
    ) -> Result {
        // The coordinator talks only to the "current device endpoint": real device and simulated device are relayed through it.
        let deviceEndpoint = ActiveDeviceEndpoint(
            transport: runtimePort,
            projectionPublisher: DeviceRuntimeIPCProjectionPublisher(transport: projectionPort),
            diagnostics: inputDiagnostics,
            pluginInput: pluginInput,
            simulated: simulatedDevice
        )
        let screenCoordinator = ScreenCoordinator(
            voiceCoordinator: voiceCoordinator,
            taskObservation: monitor,
            responsePort: monitor,
            displayBuilder: DefaultDisplaySnapshotBuilder(),
            transport: deviceEndpoint,
            projectionPublisher: deviceEndpoint,
            endpointStore: deviceEndpointStore,
            voiceInputHandler: voiceInputHandler,
            screenOtherDictation: screenOtherDictation,
            undoCurrentInputHandler: undoCurrentInputHandler,
            voiceInputResetHandler: voiceInputResetHandler,
            txBatteryHandler: txBatteryHandler,
            tokenMetricsObservation: tokenMetricsObservation,
            externalAppFocus: externalAppFocus,
            jumpPort: jumpPort,
            hostScrollPort: hostScrollPort,
            logHandler: logHandler,
            sessionOrdering: sessionOrdering,
            keymap: keymap,
            frontmostApplication: frontmostApplication,
            keymapActionHandler: keymapActionHandler
        )
        return Result(deviceEndpoint: deviceEndpoint, screenCoordinator: screenCoordinator)
    }
}
