import AppKit
import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceProtocols
import SlashVibeInfrastructure
import SlashVibeDeviceClient

@MainActor
enum AgentComposition {
    struct Result {
        let screenCoordinator: ScreenCoordinator
        let deviceEndpoint: ActiveDeviceEndpoint
        let screenSettingsCoordinator: ScreenSettingsCoordinator
        let txPowerCoordinator: TXPowerCoordinator
        /// The Screen endpoint in the runtime's numbering, for whatever compares it with a runtime reply.
        let currentScreenEndpoint: @Sendable () async -> DeviceEndpointSnapshot?
        let wirelessHallCoordinator: WirelessHallCalibrationCoordinator
        let deviceInitializationCoordinator: DeviceInitializationCoordinator
        let deviceFirmwareWorkflowCoordinator: DeviceFirmwareWorkflowCoordinator
        let deviceFirmwareUpdateCoordinator: DeviceFirmwareUpdateCoordinator
        let screenFirmwareUpdateCoordinator: ScreenFirmwareUpdateCoordinator
        let screenFirmwareReconnectCoordinator: ScreenFirmwareReconnectCoordinator
        let screenFirmwareImageInspector: any ScreenFirmwareImageInspector
        let screenOTAControlHandler: ScreenFirmwareUpdateControlHandler
        let screenDebugControlHandler: ScreenDebugCoordinator
        let keymapCoordinator: KeymapCoordinator
        /// The Agent monitoring assembly: the shared runtime objects and one registration per agent.
        let monitor: AgentMonitorComposition.Result
        let monitorRuntime: AgentMonitoringRuntime
    }

    static func make(
        voiceCoordinator: VoiceSessionCoordinator,
        deviceEndpointStore: DeviceEndpointStore,
        runtimePort: any ScreenRuntimeTransport,
        inputDiagnostics: any ScreenInputDiagnosticsPort,
        pluginInput: any DevicePluginInputSource,
        projectionPort: any DisplayProjectionTransport,
        simulatedDevice: (any SimulatedEndpointLifecycle)?,
        settingsPort: any ScreenSettingsTransport,
        speakerRouteChanged: @escaping @Sendable (UInt64?, ScreenSettingsCoordinator.SpeakerGainOwner) -> Void,
        debugPort: any ScreenDebugTransport,
        maintenancePort: any FirmwareMaintenanceSessionStarter & ScreenFirmwareDeviceInspector & ScreenFirmwareDeviceRestartPort,
        providerTokenUsageReader: any ProviderTokenUsageSource,
        usageStatsStore: any UsageStatsStore
    ) -> Result {
        let monitor = AgentMonitorComposition.make(
            providerTokenUsageReader: providerTokenUsageReader,
            usageStatsStore: usageStatsStore
        )
        let monitorRuntime = AgentMonitoringRuntimeComposition.make(monitor)

        let deviceVoice = ScreenVoiceInputCoordinator(
            capture: voiceCoordinator,
            voiceState: voiceCoordinator,
            focusedInputHandler: { kind in
                voiceCoordinator.routePhysicalControlEvent(PhysicalControlEvent(source: .screen, kind: kind))
            },
            log: { SlashVibeLog.log($0, category: .voice, level: $1) }
        )
        weak var screenCoordinator: ScreenCoordinator?
        // Built below, once the endpoint its reads are checked against exists.
        weak var txBatteryReceiver: TXPowerCoordinator?
        let keymapCoordinator = KeymapComposition.makeCoordinator()
        let screen = ScreenComposition.make(
            monitor: monitor.coordinator,
            deviceEndpointStore: deviceEndpointStore,
            runtimePort: runtimePort,
            inputDiagnostics: inputDiagnostics,
            pluginInput: pluginInput,
            projectionPort: projectionPort,
            simulatedDevice: simulatedDevice,
            voiceCoordinator: deviceVoice,
            voiceInputHandler: { kind, target, otherCandidate in
                if let otherCandidate, kind == .pushToTalkPressed {
                    // Dictation inside the Screen's Other row is started by the Screen coordinator, which reports to the device.
                    if screenCoordinator?.beginScreenOtherDictation(otherCandidate) == false {
                        deviceVoice.repeatActiveCapture()
                    }
                    return
                }
                // Tutorial owns its capture target. The physical-control branch's contextual
                // voice path must not bypass its interceptor into a real host session.
                if screenCoordinator?.tutorial != nil {
                    voiceCoordinator.routePhysicalControlEvent(PhysicalControlEvent(source: .screen, kind: kind))
                    return
                }
                deviceVoice.handle(kind, target: target)
            },
            screenOtherDictation: deviceVoice,
            undoCurrentInputHandler: { voiceCoordinator.undoCurrentInput() },
            voiceInputResetHandler: { deviceVoice.reset() },
            txBatteryHandler: { battery, generation in
                txBatteryReceiver?.receive(battery, bindingGeneration: generation)
            },
            tokenMetricsObservation: monitor.tokenMetrics,
            externalAppFocus: DeviceHostApplicationFocusAdapter(),
            jumpPort: DeviceHostSessionJumpAdapter(
                otherHosts: monitor.jumpExecutor, claudeGuiSessionID: monitor.claudeGuiSessionID),
            hostScrollPort: HostConversationScrollRouter(
                codex: CodexConversationScrollAdapter(), claude: monitor.claudeScroll),
            logHandler: { message, level in
                SlashVibeLog.log(message, category: .display, level: level)
            },
            sessionOrdering: {
                AppPreferenceStore.current.string(forKey: AppPreferenceKeys.AgentSessions.ordering)
                    .flatMap(AgentSessionOrdering.init(rawValue:)) ?? .default
            },
            keymap: { keymapCoordinator.snapshot.keymap },
            frontmostApplication: { KeymapComposition.frontmostApplication() },
            keymapActionHandler: KeymapComposition.actionHandler(voiceCoordinator: voiceCoordinator)
        )
        screenCoordinator = screen.screenCoordinator
        monitorRuntime.observeScreen(screen.screenCoordinator)
        #if DEBUG
        // Debug builds: the device's debug keys from standard input, when the environment asks for them (the end-to-end run).
        DebugDeviceInputComposition.startIfEnabled(endpoint: screen.deviceEndpoint)
        #endif
        let screenSettingsCoordinator = ScreenSettingsCoordinator(
            transport: settingsPort,
            brightnessStore: ScreenSettingsCoordinator.BrightnessStore(
                // A missing key falls back to the default brightness; out-of-range stored values are clamped back to 20…100 (protocol quantization).
                load: {
                    let key = AppPreferenceKeys.DeviceScreen.brightness
                    guard AppPreferenceStore.current.object(forKey: key) != nil else {
                        return AppPreferenceKeys.DeviceScreen.defaultBrightness
                    }
                    let stored = AppPreferenceStore.current.integer(forKey: key)
                    return UInt8(min(max(stored, 20), 100))
                },
                persist: { AppPreferenceStore.current.set(Int($0), forKey: AppPreferenceKeys.DeviceScreen.brightness) }),
            speakerRouteChanged: speakerRouteChanged,
            log: { SlashVibeLog.log($0, category: .display, level: $1) }
        )
        // A runtime reply (device inspection, TX battery, Screen LED) carries the runtime's generation;
        // the registry holds the endpoint's.
        let currentScreenEndpoint: @Sendable () async -> DeviceEndpointSnapshot? = {
            [deviceEndpointStore, deviceEndpoint = screen.deviceEndpoint] in
            await deviceEndpoint.runtimeScreenEndpoint(
                await deviceEndpointStore.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID])
        }
        let txPowerCoordinator = TXPowerCoordinator(
            reader: DeviceRuntimeIPCDebugAdapter(transport: debugPort),
            endpoints: deviceEndpointStore,
            currentScreenEndpoint: currentScreenEndpoint,
            // The loopback endpoint (simulated device) has no controller to read: do not send reads to the real device's debug port.
            isSimulatedEndpoint: {
                screenCoordinator?.connectionState.isLoopback == true
            }
        )
        txBatteryReceiver = txPowerCoordinator
        let isVoiceBusy: @Sendable () async -> Bool = { await voiceCoordinator.isBusyForDeviceMaintenance }
        let screenFirmwareUpdate = ScreenFirmwareUpdateComposition.make(
            provider: maintenancePort,
            deviceInspector: maintenancePort,
            deviceRestarter: maintenancePort,
            currentScreenEndpoint: currentScreenEndpoint,
            isVoiceBusy: isVoiceBusy
        )
        let screenDebugControlHandler = ScreenDebugComposition.make(
            transport: debugPort,
            provider: maintenancePort,
            firmwareCoordinator: screenFirmwareUpdate.coordinator
        )

        return Result(
            screenCoordinator: screen.screenCoordinator,
            deviceEndpoint: screen.deviceEndpoint,
            screenSettingsCoordinator: screenSettingsCoordinator,
            txPowerCoordinator: txPowerCoordinator,
            currentScreenEndpoint: currentScreenEndpoint,
            wirelessHallCoordinator: screenFirmwareUpdate.hallCoordinator,
            deviceInitializationCoordinator: screenFirmwareUpdate.initializationCoordinator,
            deviceFirmwareWorkflowCoordinator: screenFirmwareUpdate.workflowCoordinator,
            deviceFirmwareUpdateCoordinator: screenFirmwareUpdate.deviceCoordinator,
            screenFirmwareUpdateCoordinator: screenFirmwareUpdate.coordinator,
            screenFirmwareReconnectCoordinator: ScreenFirmwareReconnectCoordinator(
                endpoints: deviceEndpointStore, currentScreenEndpoint: currentScreenEndpoint,
                workflow: screenFirmwareUpdate.workflowCoordinator, isVoiceBusy: isVoiceBusy),
            screenFirmwareImageInspector: screenFirmwareUpdate.imageInspector,
            screenOTAControlHandler: screenFirmwareUpdate.controlHandler,
            screenDebugControlHandler: screenDebugControlHandler,
            keymapCoordinator: keymapCoordinator,
            monitor: monitor,
            monitorRuntime: monitorRuntime
        )
    }
}
