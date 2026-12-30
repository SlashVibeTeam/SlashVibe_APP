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
        let txPowerCoordinator: TXPowerModel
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
        maintenancePort: any FirmwareMaintenanceSessionStarter & ScreenFirmwareDeviceInspector
            & ScreenFirmwareDeviceRestartPort & DeviceLightMaintenanceSource,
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
            foregroundPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
            log: { SlashVibeLog.log($0, category: .voice, level: $1) }
        )
        weak var screenCoordinator: ScreenCoordinator?
        let deviceEndpoint = ScreenComposition.makeDeviceEndpoint(
            runtimePort: runtimePort,
            inputDiagnostics: inputDiagnostics,
            pluginInput: pluginInput,
            projectionPort: projectionPort,
            simulatedDevice: simulatedDevice
        )
        let powerCoordinator = TXPowerCoordinator(
            reader: deviceEndpoint.renumbering(DeviceRuntimeIPCDebugAdapter(transport: debugPort)),
            endpoints: deviceEndpointStore
        )
        let txPowerCoordinator = TXPowerModel(coordinator: powerCoordinator)
        let keymapCoordinator = KeymapComposition.makeCoordinator()
        let claudeScroll = ClaudeConversationScrollAdapter()
        let screen = ScreenComposition.make(
            monitor: monitor.coordinator,
            deviceEndpointStore: deviceEndpointStore,
            deviceEndpoint: deviceEndpoint,
            voiceCoordinator: deviceVoice,
            voiceInputHandler: { kind, target in
                // Tutorial owns its capture target. The physical-control branch's contextual
                // voice path must not bypass its interceptor into a real host session.
                if screenCoordinator?.practice.tutorial != nil {
                    voiceCoordinator.routePhysicalControlEvent(PhysicalControlEvent(source: .screen, kind: kind))
                    return
                }
                voiceCoordinator.routeScreenInput(kind, target: target, from: deviceVoice)
            },
            screenOtherDictation: deviceVoice,
            undoCurrentInputHandler: { voiceCoordinator.undoCurrentInput() },
            deviceVoice: deviceVoice,
            txBatteryHandler: { battery, generation in
                powerCoordinator.receive(battery, bindingGeneration: generation)
            },
            tokenMetricsObservation: monitor.tokenMetrics,
            externalAppFocus: DeviceHostApplicationFocusAdapter(),
            jumpPort: DeviceHostSessionJumpAdapter(executor: monitor.jumpExecutor) { cli, gui in
                await claudeScroll.bind(cliSessionID: cli, guiSessionID: gui)
            },
            hostScrollRouter: HostConversationScrollRouter(
                codex: CodexConversationScrollAdapter(), claude: claudeScroll),
            logHandler: { message, level in
                SlashVibeLog.log(message, category: .display, level: level)
            },
            sessionOrdering: {
                AppPreferenceStore.current.string(forKey: AppPreferenceKeys.AgentSessions.ordering)
                    .flatMap(AgentSessionOrdering.init(rawValue:)) ?? .default
            },
            keymap: { keymapCoordinator.inputMapping },
            frontmostApplication: { KeymapComposition.frontmostApplication() },
            keymapStepRunner: KeymapComposition.stepRunner,
            keymapBuiltinHandler: KeymapComposition.builtinHandler(voiceCoordinator: voiceCoordinator)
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
        let isVoiceBusy: @Sendable () async -> Bool = { voiceCoordinator.isBusyForDeviceMaintenance }
        let screenFirmwareUpdate = ScreenFirmwareUpdateComposition.make(
            provider: maintenancePort,
            deviceInspector: deviceEndpoint.renumbering(maintenancePort),
            deviceRestarter: deviceEndpoint.renumbering(restarter: maintenancePort),
            currentScreenEndpoint: { [deviceEndpointStore] in
                deviceEndpointStore.endpointRegistry[
                    DeviceEndpointStore.primaryScreenEndpointID
                ]
            },
            lightQueries: maintenancePort,
            physicalScreenState: { [endpoint = screen.deviceEndpoint] in await endpoint.physicalScreenState },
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
            wirelessHallCoordinator: screenFirmwareUpdate.hallCoordinator,
            deviceInitializationCoordinator: screenFirmwareUpdate.initializationCoordinator,
            deviceFirmwareWorkflowCoordinator: screenFirmwareUpdate.workflowCoordinator,
            deviceFirmwareUpdateCoordinator: screenFirmwareUpdate.deviceCoordinator,
            screenFirmwareUpdateCoordinator: screenFirmwareUpdate.coordinator,
            screenFirmwareReconnectCoordinator: ScreenFirmwareReconnectCoordinator(
                endpoints: deviceEndpointStore,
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
