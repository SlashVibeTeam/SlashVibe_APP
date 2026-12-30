import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure
import SwiftUI

/// Night presentation of the existing speech settings and capability-backed options.
/// Persistence and model reconciliation stay in the model and the settings store; permission state comes from the permission monitor.
struct VoicePageView: View {
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var appServices: AppServices
    @ObservedObject private var speechSettings: SpeechSettingsStore
    @ObservedObject private var permissions: OnboardingPermissionMonitor
    @ObservedObject private var pluginStore: DevicePluginStore
    @StateObject private var model: VoicePageModel
    @StateObject private var pluginConfig: SpeechPluginConfigModel
    @AppStorage(AppPreferenceKeys.Dictionary.autoLearnEnabled, store: AppPreferenceStore.current) private var autoLearnEnabled = true

    init(
        usageStatsStore: any UsageStatsStore,
        capabilitiesProvider: any SpeechCapabilitiesSource,
        speechSettings: SpeechSettingsStore,
        permissions: OnboardingPermissionMonitor,
        onboarding: OnboardingStateStore,
        devicePlugins: DevicePluginCoordinator,
        pluginStore: DevicePluginStore
    ) {
        self.speechSettings = speechSettings
        self.permissions = permissions
        self.pluginStore = pluginStore
        _model = StateObject(wrappedValue: VoicePageModel(
            usageStatsStore: usageStatsStore,
            capabilitiesProvider: capabilitiesProvider,
            speechSettings: speechSettings,
            permissions: permissions,
            onboarding: onboarding
        ))
        _pluginConfig = StateObject(wrappedValue: SpeechPluginConfigModel(coordinator: devicePlugins))
    }

    var body: some View {
        let _ = interfaceLocale
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                SVSettingsGroupLabel(L10n.AppVoice.voiceRecognitionSection)
                SVSettingsCard {
                    Group {
                        VStack(spacing: 0) {
                            engineRows
                            #if DEBUG
                            if speechSettings.usesSpeechPluginEngine {
                                pickerRow(L10n.AppVoice.voiceAsrModelTitle,
                                    selection: setting(\.asrModel, update: speechSettings.setAsrModel),
                                    options: modelOptions(model.uiState.caps?.asrProviders.flatMap(\.models) ?? [], stored: speechSettings.asrModel))
                            }
                            #endif
                            SVSettingsRow(title: L10n.AppVoice.voiceLanguageTitle,
                                          hint: speechSettings.snapshot.usesCloudAuto ? L10n.AppVoice.voiceCloudAutoHint : nil,
                                          hintBelow: true) {
                                if speechSettings.speechEngine == .slashVibeCloud && model.uiState.caps == nil {
                                    Text(L10n.AppVoice.voiceLanguagesUnavailable).foregroundStyle(.secondary)
                                } else {
                                    SVSelect(options: languageOptions, selection: Binding(
                                        get: { selectedLanguage }, set: speechSettings.setSpeechLanguage))
                                }
                            }
                            #if DEBUG
                            pickerRow(L10n.AppVoice.voiceSampleRateTitle,
                                selection: setting(\.sampleRate, update: speechSettings.setSampleRate),
                                options: sampleRateOptions)
                            #endif
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if !speechSettings.snapshot.usesCloudAuto,
               speechSettings.usesSpeechPluginEngine || cloudContextAvailable
                || speechSettings.snapshot.cloudAXEnabled || speechSettings.snapshot.cloudOCREnabled {
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    SVSettingsGroupLabel(L10n.AppVoice.voiceScreenContextSection)
                    SVSettingsCard {
                        Group {
                            VStack(spacing: 0) {
                                if speechSettings.usesSpeechPluginEngine {
                                    toggleRow(L10n.AppVoice.voiceAppContextAXTitle, hint: L10n.AppVoice.voiceAppContextAXHint,
                                        selection: setting(\.useAXApplicationContext, update: model.setUseAXContext))
                                    screenTextRow(L10n.AppVoice.voiceAppContextOCRHint,
                                        selection: setting(\.useScreenOCRContext, update: model.setUseOCRContext))
                                } else {
                                    toggleRow(L10n.AppVoice.voiceAppContextAXTitle, hint: L10n.AppVoice.voiceCloudAXHint,
                                        selection: setting(\.snapshot.cloudAXEnabled, update: model.setCloudAX),
                                        disabled: !cloudContextAvailable && !speechSettings.snapshot.cloudAXEnabled)
                                    screenTextRow(L10n.AppVoice.voiceCloudOCRHint,
                                        selection: setting(\.snapshot.cloudOCREnabled, update: model.setCloudOCR),
                                        disabled: !cloudContextAvailable && !speechSettings.snapshot.cloudOCREnabled)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                SVSettingsGroupLabel(AppCopy.voiceWritingGroup)
                SVSettingsCard {
                    Group {
                        VStack(spacing: 0) {
                            toggleRow(L10n.AppVoice.voicePolishTitle, hint: L10n.AppVoice.voicePolishHint,
                                selection: setting(\.polishEnabled, update: speechSettings.setPolishEnabled),
                                disabled: speechSettings.usesSpeechPluginEngine)
                            toggleRow(AppCopy.voiceAutoLearn, hint: AppCopy.voiceAutoLearnHint, selection: $autoLearnEnabled)
                            toggleRow(L10n.AppVoice.voiceClipboardHistoryTitle, hint: L10n.AppVoice.voiceClipboardHistoryHint,
                                selection: setting(\.keepsTranscriptInClipboardHistory, update: speechSettings.setKeepsTranscriptInClipboardHistory))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .task {
            pluginConfig.load()
            await model.load()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { Task { await model.refresh() } }
        }
        .onReceive(appServices.recording.usageDidPersistPublisher) { _ in
            Task { await model.refresh() }
        }
        .debugUIHotReloadable()
    }

    private var cloudContextAvailable: Bool {
        guard let caps = model.uiState.caps, speechSettings.speechEngine == .slashVibeCloud else { return false }
        let settings = speechSettings.voiceInputSettings
        return caps.asrProvider(forModel: settings.asrModel)?.contextLimit(for: settings.recognitionLanguage(using: caps)) != nil
    }

    private func setting<Value>(_ keyPath: KeyPath<SpeechSettingsStore, Value>, update: @escaping (Value) -> Void) -> Binding<Value> {
        Binding(get: { speechSettings[keyPath: keyPath] }, set: { value in
            Task { @MainActor in
                await Task.yield()
                update(value)
            }
        })
    }

    private func pickerRow<Value: Hashable>(_ title: String, selection: Binding<Value>, options: [(Value, String)]) -> some View {
        SVSettingsRow(title: title) {
            SVSelect(values: options, selection: selection)
        }
    }

    private func toggleRow(_ title: String, hint: String, selection: Binding<Bool>, disabled: Bool = false) -> some View {
        SVSettingsRow(title: title, hint: hint, hintBelow: true) {
            SVSwitch(isOn: selection, label: title, disabled: disabled)
        }
    }

    /// While Screen Recording waits for a restart the switch shows off and says so, whatever is saved.
    private func screenTextRow(_ hint: String, selection: Binding<Bool>, disabled: Bool = false) -> some View {
        let waiting = model.screenRecordingNeedsRestart
        let shown = Binding(get: { model.showsScreenTextOn(saved: selection.wrappedValue) },
                            set: { selection.wrappedValue = $0 })
        return toggleRow(L10n.AppVoice.voiceAppContextOCRTitle, hint: waiting ? CreatorCopy.restartHint : hint,
            selection: shown, disabled: waiting || disabled)
    }

    // MARK: - Recognition service (cloud / speech recognition plugin)

    /// Dropdown = SlashVibe Cloud (marked "Sign-in required" when not signed in) + enabled speech recognition plugins; when the selected plugin is disabled or uninstalled
    /// it is still shown and marked "Disabled", dictation reports an error when the key is pressed, and it does not fall back to the cloud.
    @ViewBuilder
    private var engineRows: some View {
        let engine = speechSettings.speechEngine
        SVSettingsRow(title: L10n.AppVoice.voiceEngineTitle, hint: engineHint(engine), hintBelow: true) {
            HStack(spacing: Theme.Spacing.md) {
                if engine == .slashVibeCloud, appServices.credentials.credentialState == .absent { cloudSignInButton }
                SVSelect(values: engineOptions(engine),
                         selection: setting(\.speechEngineID, update: speechSettings.setSpeechEngineID))
            }
        }
        DictationMicrophoneRow(settings: appServices.audioInputSettings)
        if case .plugin(let id) = engine, isEnabledSpeechPlugin(id), let input = pluginConfig.inputs[id] {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(L10n.AppVoice.voiceEnginePluginSettings(input.displayName))
                        .font(Typography.caption(.medium)).foregroundStyle(Theme.Colors.textMuted)
                    Spacer(minLength: 0)
                    SVSmallButton(title: AppCopy.managePlugins) { AppMenuNavigation.shared.open(.page(.plugins)) }
                }
                .padding(.vertical, Theme.Spacing.sm)
                .svSettingsStackRow()
                SpeechPluginContextSwitchRows(pluginID: id, speechSettings: speechSettings,
                                              permissions: permissions, onboarding: appServices.onboarding)
                PluginConfigForm(plugin: input) { key, value in
                    await pluginConfig.setConfigValue(pluginID: id, key: key, value: value)
                }
            }
            .id(id)
        }
    }

    /// Sign-in entry when cloud is selected but not signed in. Grayed out while waiting for the browser; clicking again when the browser did not open reopens the same sign-in link.
    private var cloudSignInButton: some View {
        let credentials = appServices.credentials
        let status = credentials.signIn.status
        return SVSmallButton(title: AppCopy.signIn, disabled: status == .waitingForBrowser) {
            if status == .browserUnavailable { credentials.reopenBrowserSignIn() } else { credentials.beginBrowserSignIn() }
        }
    }

    private func isEnabledSpeechPlugin(_ id: String) -> Bool {
        DevicePluginStatus.speechRecognitionEntries(pluginStore.plugins).contains { $0.manifest.id == id }
    }

    /// Value = `SpeechEngine.storedID`. Cloud is always the first item, marked "Sign-in required" when not signed in.
    private func engineOptions(_ engine: SpeechEngine) -> [(String, String)] {
        var options = [(SpeechSettingsSnapshot.cloudEngineID, appServices.credentials.credentialState != .absent
            ? L10n.AppVoice.voiceEngineCloud : L10n.AppVoice.voiceEngineCloudSignInRequired)]
        let entries = DevicePluginStatus.speechRecognitionEntries(pluginStore.plugins)
        options += entries.map { (SpeechEngine.plugin(id: $0.manifest.id).storedID, $0.manifest.displayName) }
        if case .plugin(let id) = engine, !entries.contains(where: { $0.manifest.id == id }) {
            // A disabled or uninstalled selected item: the plugin name is taken from the snapshot (only the id remains after uninstall).
            let name = pluginStore.status(id)?.manifest.displayName ?? id
            options.append((engine.storedID, L10n.AppVoice.voiceEnginePluginDisabled(name)))
        }
        return options
    }

    private func engineHint(_ engine: SpeechEngine) -> String? {
        switch engine {
        case .slashVibeCloud:
            if appServices.credentials.credentialState == .unavailable { return L10n.AppMain.credentialsUnavailable }
            guard !appServices.credentials.isLoggedIn else { return nil }
            switch appServices.credentials.signIn.status {
            case .idle: return L10n.AppVoice.voiceEngineCloudSignInHint
            case .waitingForBrowser: return L10n.AppVoice.voiceEngineCloudSignInWaiting
            case .browserUnavailable, .failed: return appServices.credentials.signIn.status.copy?.title
            }
        case .plugin(let id):
            return isEnabledSpeechPlugin(id) ? L10n.AppVoice.voiceEngineCustomHint : L10n.AppVoice.voiceEnginePluginUnavailable
        }
    }

    private var selectedLanguage: String {
        speechSettings.voiceInputSettings.recognitionLanguage(using: model.uiState.caps) ?? ""
    }

    /// A stored language missing from the cloud caps is still listed and marked "currently unavailable" (dictation fails
    /// and sends the user here to change it); the app never picks another language for the user.
    /// The caps on this page are the cloud's; a recognition plugin accepts any language, so nothing is marked for it.
    /// The mark goes on the interface-language name: the gloss, or the title when the two names are the same.
    private var languageOptions: [SVSelect.Option] {
        let caps = model.uiState.caps
        let checksCloudLanguages = speechSettings.speechEngine == .slashVibeCloud
        let stored = selectedLanguage
        let languages = unique((caps?.asrProviders.flatMap(\.languages) ?? []) + [stored])
        return [SVSelect.Option(id: "", title: checksCloudLanguages ? L10n.AppVoice.voiceCloudAuto : L10n.AppVoice.voiceLanguageAuto)]
            + RecognitionLanguageName.ordered(languages.filter { !$0.isEmpty }, interfaceLocale: interfaceLocale).map { name in
                let unavailable = checksCloudLanguages && name.code == stored
                    && caps.map { !$0.acceptsLanguage(name.code, model: speechSettings.asrModel) } == true
                guard unavailable else { return SVSelect.Option(id: name.code, title: name.title, gloss: name.gloss) }
                return name.gloss.map { SVSelect.Option(id: name.code, title: name.title, gloss: L10n.AppVoice.voiceLanguageUnavailable($0)) }
                    ?? SVSelect.Option(id: name.code, title: L10n.AppVoice.voiceLanguageUnavailable(name.title))
            }
    }

    private var sampleRateOptions: [(Int, String)] {
        unique((model.uiState.caps?.asrProviders.flatMap(\.sampleRates) ?? []) + [speechSettings.sampleRate])
            .map { ($0, String(format: "%g kHz", Double($0) / 1_000)) }
    }

    private func modelOptions(_ models: [String], stored: String) -> [(String, String)] {
        [("", L10n.AppVoice.voiceModelDefault)] + unique(models + [stored]).filter { !$0.isEmpty }.map { ($0, $0) }
    }

    private func unique<Value: Hashable>(_ values: [Value]) -> [Value] {
        var seen = Set<Value>()
        return values.filter { seen.insert($0).inserted }
    }
}
