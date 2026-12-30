import Combine
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceProtocols
import SlashVibeInfrastructure

/// Entry point for lazily activating the voice pipeline in the guided trial-speech step (implementation injected by RuntimeActivationGate).
struct OnboardingVoicePreview {
    let begin: @MainActor () -> Void
    let end: @MainActor () -> Void
    var prepareTutorial: @MainActor (DeviceTutorialCoordinator) async -> Void = { _ in }
    /// `completing`: onboarding is being marked complete right after, so full activation takes over the running runtime.
    var finishTutorial: @MainActor (_ completing: Bool) async -> Void = { _ in }
    var pollTutorialDevice: @MainActor () async -> Void = {}
    var cancelTutorialVoice: @MainActor () -> Void = {}

}

@MainActor
final class AppServices: ObservableObject {
    let recording: RecordingStore
    let credentials: BrowserSignInStore
    let speechSettings: SpeechSettingsStore
    let capabilitiesProvider: any SpeechCapabilitiesSource
    let userDictionary: UserDictionaryCoordinator
    let usageStatsStore: any UsageStatsStore
    let homeStats: HomeStatsStore
    let dictationHistory: DictationHistoryCoordinator
    let recordsPageModel: RecordsPageModel
    let audioInputSettings: AudioInputSettingsStore
    let audioInputRoutingDiagnostics: AudioInputRoutingDiagnosticsStore
    let screenCoordinator: ScreenCoordinator
    let screenPresentation: ScreenPresentationModel
    let screenSettingsCoordinator: ScreenSettingsCoordinator
    let txPowerCoordinator: TXPowerModel
    let screenBoardLEDCoordinator: ScreenLEDCoordinator
    let wirelessHallCoordinator: WirelessHallCalibrationCoordinator
    let deviceInitializationCoordinator: DeviceInitializationCoordinator
    let deviceFirmwareWorkflowCoordinator: DeviceFirmwareWorkflowCoordinator
    let deviceFirmwareUpdateCoordinator: DeviceFirmwareUpdateCoordinator
    let screenFirmwareUpdateCoordinator: ScreenFirmwareUpdateCoordinator
    let screenFirmwareImageInspector: any ScreenFirmwareImageInspector
    let softwareUpdateCoordinator: SoftwareUpdateCoordinator
    let deviceFirmwareRemoteUpdateFlow: DeviceFirmwareRemoteUpdateFlow
    let updateBadgeStore: UpdateBadgeStore
    /// Third-party plugin coordinator: Settings "Plugins" area pulls it scoped, not broadcast through AppServices.
    let devicePlugins: DevicePluginCoordinator
    /// Source of truth for microphone subscription admission: the plugin page's listener list is observed scoped, not broadcast through AppServices.
    let deviceMicAccess: DeviceMicAccessCoordinator
    /// Screen service: the plugin management page and the simulated device use it to request previews and sync the simulated device's presence and channel.
    let devicePluginDisplay: DevicePluginDisplayCoordinator
    /// Plugin process resource differ: driven per tick while the plugin management page is visible; readings are not broadcast through AppServices.
    let devicePluginResources: DevicePluginResourceUsageTracker
    /// "Restart now" entry (AppDependencies wires it after ApplicationShell is created; wrapped by AppRelauncher).
    var requestRelaunch: (() -> Void)?
    let onboarding: OnboardingStateStore
    let permissions = OnboardingPermissionMonitor()
    let hookIntegration: HookIntegrationStore
    let onboardingVoicePreview: OnboardingVoicePreview
    /// Plugin host: app-level lifecycle (closing and reopening the window does not restart plugin processes). High-frequency changes go through page-level observation, not forwarded by AppServices.
    /// Plugin state read by the sidebar and plugin pages (device plugin coordinator snapshot).
    let devicePluginStore: DevicePluginStore
    /// Key mapping (`keymap.json`). Settings › Keys edits it; device input reads it.
    let keymap: KeymapCoordinator
    /// Launch at login (system login item). Settings › General reads and writes it.
    let loginItem: LoginItemController
    /// Settings › Buttons records a shortcut through it: keys reach the recorder before other apps' shortcuts, and the right Command
    /// dictation key is paused meanwhile, so recording "Right ⌘" does not start dictation.
    let keymapRecordingShield: KeymapRecordingShield
    /// Account, quota and payment (`/app/v1/account/*`). The sidebar, overlays and settings chapters each observe it,
    /// not forwarded by AppServices.
    let account: AccountStore
    /// Makes the model of one opening of the problem report dialog; nil in a build without problem reports, which is
    /// the only thing the entry points check.
    let makeProblemReportModel: (@MainActor () -> ProblemReportModel)?
    /// Error floating window (global errors and event notices other than the recording capsule). The main window and the menu bar each observe it, not forwarded by AppServices.
    let notices = NoticeCenter()
    /// Subscription for plugin errors into the floating window; lives as long as AppServices.
    private(set) var pluginNoticeFeed: PluginNoticeFeed?
    /// Subscriptions that refresh the account on sign-in, voice usage and the quota gate; lives as long as AppServices.
    private(set) var accountActivity: AccountActivityBinding?

    private var cancellables = Set<AnyCancellable>()

    init(
        recording: RecordingStore,
        credentials: BrowserSignInStore,
        speechSettings: SpeechSettingsStore,
        capabilitiesProvider: any SpeechCapabilitiesSource,
        userDictionary: UserDictionaryCoordinator,
        usageStatsStore: any UsageStatsStore,
        homeStats: HomeStatsStore,
        dictationHistory: DictationHistoryCoordinator,
        recordsPageModel: RecordsPageModel,
        audioInputSettings: AudioInputSettingsStore,
        audioInputRoutingDiagnostics: AudioInputRoutingDiagnosticsStore,
        screenCoordinator: ScreenCoordinator,
        screenPresentation: ScreenPresentationModel,
        screenSettingsCoordinator: ScreenSettingsCoordinator,
        txPowerCoordinator: TXPowerModel,
        screenBoardLEDCoordinator: ScreenLEDCoordinator,
        wirelessHallCoordinator: WirelessHallCalibrationCoordinator,
        deviceInitializationCoordinator: DeviceInitializationCoordinator,
        deviceFirmwareWorkflowCoordinator: DeviceFirmwareWorkflowCoordinator,
        deviceFirmwareUpdateCoordinator: DeviceFirmwareUpdateCoordinator,
        screenFirmwareUpdateCoordinator: ScreenFirmwareUpdateCoordinator,
        screenFirmwareImageInspector: any ScreenFirmwareImageInspector,
        softwareUpdateCoordinator: SoftwareUpdateCoordinator,
        deviceFirmwareRemoteUpdateFlow: DeviceFirmwareRemoteUpdateFlow,
        updateBadgeStore: UpdateBadgeStore,
        devicePlugins: DevicePluginCoordinator,
        deviceMicAccess: DeviceMicAccessCoordinator,
        devicePluginDisplay: DevicePluginDisplayCoordinator,
        devicePluginResources: DevicePluginResourceUsageTracker,
        onboarding: OnboardingStateStore,
        hookIntegration: HookIntegrationStore,
        onboardingVoicePreview: OnboardingVoicePreview,
        devicePluginStore: DevicePluginStore,
        keymap: KeymapCoordinator,
        loginItem: LoginItemController,
        keymapRecordingShield: KeymapRecordingShield,
        account: AccountCoordinator,
        makeProblemReportModel: (@MainActor () -> ProblemReportModel)?
    ) {
        self.recording = recording
        self.credentials = credentials
        self.speechSettings = speechSettings
        self.capabilitiesProvider = capabilitiesProvider
        self.userDictionary = userDictionary
        self.usageStatsStore = usageStatsStore
        self.homeStats = homeStats
        self.dictationHistory = dictationHistory
        self.recordsPageModel = recordsPageModel
        self.audioInputSettings = audioInputSettings
        self.audioInputRoutingDiagnostics = audioInputRoutingDiagnostics
        self.screenCoordinator = screenCoordinator
        self.screenPresentation = screenPresentation
        self.screenSettingsCoordinator = screenSettingsCoordinator
        self.txPowerCoordinator = txPowerCoordinator
        self.screenBoardLEDCoordinator = screenBoardLEDCoordinator
        self.wirelessHallCoordinator = wirelessHallCoordinator
        self.deviceInitializationCoordinator = deviceInitializationCoordinator
        self.deviceFirmwareWorkflowCoordinator = deviceFirmwareWorkflowCoordinator
        self.deviceFirmwareUpdateCoordinator = deviceFirmwareUpdateCoordinator
        self.screenFirmwareUpdateCoordinator = screenFirmwareUpdateCoordinator
        self.screenFirmwareImageInspector = screenFirmwareImageInspector
        self.softwareUpdateCoordinator = softwareUpdateCoordinator
        self.deviceFirmwareRemoteUpdateFlow = deviceFirmwareRemoteUpdateFlow
        self.updateBadgeStore = updateBadgeStore
        self.devicePlugins = devicePlugins
        self.deviceMicAccess = deviceMicAccess
        self.devicePluginDisplay = devicePluginDisplay
        self.devicePluginResources = devicePluginResources
        self.onboarding = onboarding
        self.hookIntegration = hookIntegration
        self.onboardingVoicePreview = onboardingVoicePreview
        self.devicePluginStore = devicePluginStore
        self.keymap = keymap
        self.loginItem = loginItem
        self.keymapRecordingShield = keymapRecordingShield
        self.account = AccountStore(coordinator: account, signedIn: credentials.isLoggedIn)
        self.makeProblemReportModel = makeProblemReportModel
        self.pluginNoticeFeed = PluginNoticeFeed(center: notices, coordinator: devicePlugins)
        self.accountActivity = AccountActivityBinding(account: self.account, credentials: credentials, recording: recording)
        hookIntegration.notices = notices

        forwardChanges(from: recording)
        forwardChanges(from: credentials)
        forwardChanges(from: speechSettings)
        // Badge changes are low-frequency (phase transitions); broadcast through AppServices to drive a sidebar re-render.
        forwardChanges(from: updateBadgeStore)
        // diagnostics / usageStatsStore / userDictionary / dictationHistory /
        // recordsPageModel:
        // scoped in feature screens;
        // do not broadcast through AppServices (avoids parent+sheet dual relayout).
    }

    private func forwardChanges(from object: some ObservableObject) {
        object.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }
}
