import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceProtocols
import SlashVibeInfrastructure

@MainActor
enum SpeechComposition {
    struct Result {
        let speechSettingsStore: SpeechSettingsStore
        let capabilitiesClient: SpeechCapabilitiesClient
        let sceneRulesStore: RemoteSceneRulesSource
        let authenticatedSession: AuthenticatedURLSession
        let applicationTracker: FrontmostApplicationTracker
        let windowSwitchOverlayStore: WindowSwitchOverlayStore
        let windowSwitcher: SystemWindowSwitcher
        let focusedTextTranscriptPublisher: FocusedTextTranscriptPublisher
        let authSession: SlashVibeAuthSession
        let history: DictationHistoryCoordinator
        let coordinator: VoiceSessionCoordinator
    }

    static func make(
        physicalControls: PhysicalControlComposition.Result,
        devicePlugins: DevicePluginCoordinator,
        usageStatsStore: any UsageStatsStore,
        records: RecordsComposition.Bundle,
        recordingCue: (any DictationRecordingCuePort)? = nil,
        hotWordsProvider: @escaping @Sendable () async -> [String],
        recordDictionaryUse: @escaping @Sendable (String) async -> Void,
        learnFromCorrection: @escaping @Sendable (DictationCorrection) async -> Void
    ) -> Result {
        let speechSettingsStore = SpeechSettingsStore(defaults: AppPreferenceStore.current)

        let authSession = SlashVibeAuthSession(
            credentials: LocalCredentialStore(
                defaults: AppPreferenceStore.credentials,
                origin: BackendEndpointConfiguration.defaultAuthOrigin,
                keychainService: AppPreferenceStore.credentialScope.keychainService),
            makeAuthClient: { SlashVibeAuthClient() }
        )

        let authenticatedSession = AuthenticatedURLSession(accessTokenProvider: authSession)

        // New backend: capabilities + ASR WS both use Bearer + automatic refresh on 401
        let capabilitiesClient = SpeechCapabilitiesClient(
            endpoint: BackendEndpointConfiguration.Speech.capabilitiesURL(
                from: BackendEndpointConfiguration.defaultSpeechOrigin
            ),
            authenticatedSession: authenticatedSession
        )
        let sceneRulesStore = RemoteSceneRulesSource(
            endpoint: BackendEndpointConfiguration.Speech.sceneRulesURL(
                from: BackendEndpointConfiguration.defaultSpeechOrigin
            ),
            authenticatedSession: authenticatedSession,
            bundleRules: BundleSceneRulesLoader.load()
        )
        let cloudSessionStarter = CloudSpeechSessionStarter(
            endpoint: BackendEndpointConfiguration.Speech.websocketURL(
                fromHTTPOrigin: BackendEndpointConfiguration.defaultSpeechOrigin
            ),
            authenticatedSession: authenticatedSession,
            allowsHotWords: {
                let latest = SpeechSettingsSnapshot.load(from: AppPreferenceStore.current)
                return latest.speechEngine == .slashVibeCloud && latest.sendsHotWords
            }
        )
        // Cloud and the speech recognition plugin coexist: each time dictation starts, one path is chosen by settings (cloud is the default; when signed out, pressing the key prompts to sign in).
        let pluginCapabilities = SpeechPluginCapabilitiesSource()
        let speechEngineRouter = SpeechEngineRouter(
            cloud: SpeechEngineRoute(starter: cloudSessionStarter, capabilities: capabilitiesClient),
            plugin: { pluginID, initial in
                SpeechEngineRoute(
                    starter: SpeechPluginSessionStarter(
                        pluginID: pluginID,
                        launchSource: devicePlugins,
                        isEnabled: devicePlugins.speechAccess(for: pluginID),
                        permissions: {
                            let latest = SpeechSettingsSnapshot.load(from: AppPreferenceStore.current)
                            return initial.applyingCurrentGrants(latest.effectiveVoiceInputSettings)
                        },
                        note: { pluginID, text in Task { await devicePlugins.appendNote(pluginID: pluginID, text: text) } }
                    ),
                    capabilities: pluginCapabilities
                )
            }
        )
        let voiceInputSettings: @Sendable () -> VoiceInputSettings = {
            SpeechSettingsSnapshot.load(from: AppPreferenceStore.current).effectiveVoiceInputSettings
        }

        // Failed-record manual retry: reuses the same WS link and the settings/hot-word resolution rules
        let dictationRetryEngine = DictationTranscriptionRetryEngine(
            router: speechEngineRouter,
            settingsProvider: voiceInputSettings,
            hotWordsProvider: hotWordsProvider,
            logHandler: { message, level in
                SlashVibeLog.log(message, category: .voice, level: level)
            }
        )

        let history = records.makeHistory(retryEngine: dictationRetryEngine)
        let applicationTracker = FrontmostApplicationTracker()
        let windowSwitchOverlayStore = WindowSwitchOverlayStore()
        let windowSwitcher = SystemWindowSwitcher(
            applicationTracker: applicationTracker,
            previewPublisher: windowSwitchOverlayStore
        )
        let focusedTextTranscriptPublisher = FocusedTextTranscriptPublisher(
            applicationTracker: applicationTracker,
            keepsTranscriptInClipboardHistory: {
                SpeechSettingsSnapshot.load(from: AppPreferenceStore.current).keepsTranscriptInClipboardHistory
            }
        )
        let sceneEnvironmentCapturer = SceneEnvironmentCaptureAdapter(
            rulesProvider: sceneRulesStore,
            focusedElementProvider: focusedTextTranscriptPublisher
        )
        let screenLineCapturer = VisionHostScreenLineCaptureAdapter(
            windowProvider: focusedTextTranscriptPublisher
        )
        let sceneClassifier = DefaultSceneClassifier(rulesProvider: sceneRulesStore)

        let autoLearningPublisher = AutoLearningTranscriptPublisher(
            base: focusedTextTranscriptPublisher,
            observer: AXDictationEditObserver(),
            isEnabled: {
                AppPreferenceStore.current.object(forKey: AppPreferenceKeys.Dictionary.autoLearnEnabled) as? Bool ?? true
            },
            isDeliverySuppressed: { focusedTextTranscriptPublisher.isDeliverySuppressed() },
            recordUse: recordDictionaryUse,
            learn: learnFromCorrection)
        let coordinator = VoiceSessionCoordinator(
            physicalControlSource: physicalControls.physicalControlSource,
            audioInputSource: physicalControls.audioInputSource,
            router: speechEngineRouter,
            transcriptPublisher: autoLearningPublisher,
            transcriptTargetCapturer: focusedTextTranscriptPublisher,
            settingsProvider: voiceInputSettings,
            hotWordsProvider: hotWordsProvider,
            sceneEnvironmentCapturer: sceneEnvironmentCapturer,
            screenLineCapturer: screenLineCapturer,
            sceneClassifier: sceneClassifier,
            windowSwitcher: windowSwitcher,
            returnKeyHandler: CGEventInputAdapter.returnKey,
            undoTextInputHandler: CGEventInputAdapter.undoTextInput,
            stopSessionHandler: { Task { await CGEventInputAdapter.stopFocusedAgentTask() } },
            logHandler: { message, level in
                SlashVibeLog.log(message, category: .voice, level: level)
            },
            usageStatsStore: usageStatsStore,
            audioRecorder: records.audioRecorder,
            historyRecorder: history,
            networkInterfaceStatus: NetworkPathMonitorStatusSource(),
            authTokenProvider: authSession,
            recordingCue: recordingCue
        )

        return Result(
            speechSettingsStore: speechSettingsStore,
            capabilitiesClient: capabilitiesClient,
            sceneRulesStore: sceneRulesStore,
            authenticatedSession: authenticatedSession,
            applicationTracker: applicationTracker,
            windowSwitchOverlayStore: windowSwitchOverlayStore,
            windowSwitcher: windowSwitcher,
            focusedTextTranscriptPublisher: focusedTextTranscriptPublisher,
            authSession: authSession,
            history: history,
            coordinator: coordinator
        )
    }
}
