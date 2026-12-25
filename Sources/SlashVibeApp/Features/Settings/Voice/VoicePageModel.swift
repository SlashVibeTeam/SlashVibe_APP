import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain
import SlashVibeInfrastructure

struct VoicePageUIState: Equatable {
    enum UsageLoadState: Equatable {
        case loading
        case loaded
        case failed
    }

    var monthlyUsageDuration: TimeInterval
    var hasMonthlyUsage = false
    var usageLoadState: UsageLoadState = .loading
    /// Backend capabilities (option source); nil = not yet loaded successfully, and the UI falls back to stored values
    var caps: SpeechCapabilities?

    static let initial = VoicePageUIState(monthlyUsageDuration: 0, caps: nil)
}

@MainActor
final class VoicePageModel: ObservableObject {
    @Published private(set) var uiState: VoicePageUIState

    private let usageStatsStore: any UsageStatsStore
    private let capabilitiesProvider: any SpeechCapabilitiesSource
    private let speechSettings: SpeechSettingsStore
    private let permissions: OnboardingPermissionMonitor
    private let onboarding: OnboardingStateStore
    private let calendar: Calendar
    private let clock: () -> Date
    private var refreshGeneration = 0
    private var usageMonth: Date?

    init(
        usageStatsStore: any UsageStatsStore,
        capabilitiesProvider: any SpeechCapabilitiesSource,
        speechSettings: SpeechSettingsStore,
        permissions: OnboardingPermissionMonitor,
        onboarding: OnboardingStateStore,
        uiState: VoicePageUIState = .initial,
        calendar: Calendar = .current,
        clock: @escaping () -> Date = { Date() }
    ) {
        self.usageStatsStore = usageStatsStore
        self.capabilitiesProvider = capabilitiesProvider
        self.speechSettings = speechSettings
        self.permissions = permissions
        self.onboarding = onboarding
        self.uiState = uiState
        self.calendar = calendar
        self.clock = clock
    }

    func load() async {
        await refresh()
    }

    var monthlyUsageText: String {
        if uiState.usageLoadState == .loading {
            return CreatorCopy.monthlyUsageLoading
        }
        guard uiState.hasMonthlyUsage else { return CreatorCopy.monthlyUsageUnavailable }
        let duration = VoiceUsageDurationFormatter.formatMonthlyUsage(duration: uiState.monthlyUsageDuration)
        return uiState.usageLoadState == .failed
            ? duration + " · " + CreatorCopy.monthlyUsageNotRefreshed
            : duration
    }

    func refresh() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        let monthStart = calendar.dateInterval(of: .month, for: clock())?.start
        var loadingState = uiState
        if usageMonth != monthStart {
            loadingState.hasMonthlyUsage = false
            loadingState.monthlyUsageDuration = 0
        }
        loadingState.usageLoadState = .loading
        uiState = loadingState

        if let monthStart {
            do {
                let stats = try await usageStatsStore.monthlyStats(at: monthStart)
                guard generation == refreshGeneration else { return }
                usageMonth = monthStart
                var state = uiState
                state.monthlyUsageDuration = stats.voiceTotalDuration
                state.hasMonthlyUsage = true
                state.usageLoadState = .loaded
                uiState = state
            } catch {
                guard generation == refreshGeneration else { return }
                var state = uiState
                state.usageLoadState = .failed
                uiState = state
            }
        } else {
            var state = uiState
            state.usageLoadState = .failed
            uiState = state
        }

        do {
            let caps = try await capabilitiesProvider.load()
            guard generation == refreshGeneration else { return }
            reconcileStoredSelection(against: caps)
            var state = uiState
            state.caps = caps
            uiState = state
        } catch {
            guard generation == refreshGeneration else { return }
            uiState.caps = nil
            SlashVibeLog.log("Speech capabilities unavailable: \(type(of: error))", category: .voice, level: .warning)
        }
    }

    /// After caps load, reconcile the persisted selected values: clear asrModel/polishModel if they are not in caps.
    /// Executed only when caps loaded successfully; when caps are missing the stored values are kept as a fallback (it is unknown what is valid).
    /// The context switches save the user's preference; system permissions are checked by the capture adapter, and refresh does not write them back to off.
    private func reconcileStoredSelection(against caps: SpeechCapabilities) {
        let knownAsrModels = caps.asrProviders.flatMap(\.models)
        let knownPolishModels = caps.polishProviders.flatMap(\.models)
        let storedAsr = speechSettings.asrModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !storedAsr.isEmpty, !knownAsrModels.contains(storedAsr) {
            speechSettings.setAsrModel("")
        }
        let storedPolish = speechSettings.polishModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !storedPolish.isEmpty, !knownPolishModels.contains(storedPolish) {
            speechSettings.setPolishModel("")
        }
    }

    /// A grant made while the app was running reaches screen capture only after a restart.
    var screenRecordingNeedsRestart: Bool {
        onboarding.offersScreenRecordingRestart(for: permissions.screenRecording)
    }

    /// What a screen text switch shows for its saved value: off while capture waits for a restart. The value stays saved.
    func showsScreenTextOn(saved: Bool) -> Bool {
        saved && !screenRecordingNeedsRestart
    }

    func setUseAXContext(_ enabled: Bool) {
        setContextSwitch(enabled, requiring: [.accessibility], save: speechSettings.setUseAXApplicationContext)
    }

    func setCloudAX(_ enabled: Bool) {
        setContextSwitch(enabled, requiring: [.accessibility], save: speechSettings.setCloudAXEnabled)
    }

    func setUseOCRContext(_ enabled: Bool) {
        setContextSwitch(enabled, requiring: [.screen], save: speechSettings.setUseScreenOCRContext)
    }

    func setCloudOCR(_ enabled: Bool) {
        setContextSwitch(enabled, requiring: [.accessibility, .screen], save: speechSettings.setCloudOCREnabled)
    }

    /// Turning a context switch on needs every listed permission. While one is missing nothing is saved, so the switch
    /// stays off, and System Settings opens for the first missing one. A later grant does not turn the switch on.
    /// A Screen Recording grant that still waits for a restart saves nothing either.
    /// Turning it off needs no permission.
    private func setContextSwitch(
        _ enabled: Bool, requiring required: [OnboardingSettingsGuide.Permission], save: (Bool) -> Void
    ) {
        if enabled {
            permissions.poll()
            if let missing = required.first(where: { !permissions.isGranted($0) }) {
                permissions.openSystemSettings(for: missing)
                return
            }
            if required.contains(.screen), screenRecordingNeedsRestart { return }
        }
        save(enabled)
    }
}
