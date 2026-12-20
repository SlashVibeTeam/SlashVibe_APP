import Foundation
import SlashVibeDeviceProtocols
import Testing
@testable import SlashVibeApp
import SlashVibeDomain

@Suite("VoicePageModel")
struct VoicePageModelTests {
    @Test
    @MainActor
    func refreshLoadsCapabilitiesForOptions() async {
        let model = VoicePageModel(
            usageStatsStore: TestUsageStatsStore(
                monthly: MonthlyUsageStats(voiceTotalDuration: 0)
            ),
            capabilitiesProvider: MockCapabilitiesProvider(
                capabilities: TestFixtures.speechCapabilities()
            ),
            speechSettings: makeIsolatedSpeechSettingsStore(),
            calendar: .current,
            clock: { Date() }
        )

        await model.refresh()

        let caps = TestFixtures.speechCapabilities()
        #expect(model.uiState.caps?.asrProviders.first?.models == caps.asrProviders.first?.models)
        #expect(model.uiState.caps?.polishProviders.first?.models == caps.polishProviders.first?.models)
    }

    /// The cloud language row shows this line in place of the picker when the language list cannot be read; it must say
    /// so rather than repeat the row title.
    @Test(.bug(id: "languages-unavailable-shows-row-title",
               "With no cloud language list the language row read \"Recognition language\" twice instead of saying the list is unavailable"))
    func languagesUnavailableLineSaysTheListIsUnavailable() {
        let saved = UserDefaults.standard.object(forKey: AppLocale.preferenceKey)
        defer { UserDefaults.standard.set(saved, forKey: AppLocale.preferenceKey) }
        // Chinese (Simplified) expected copy: "Languages unavailable right now".
        for (language, expected) in [
            ("en", "Languages unavailable right now"),
            ("zh-Hans", "\u{6682}\u{65F6}\u{65E0}\u{6CD5}\u{83B7}\u{53D6}\u{8BED}\u{8A00}")
        ] {
            UserDefaults.standard.set(language, forKey: AppLocale.preferenceKey)
            #expect(L10n.AppVoice.voiceLanguagesUnavailable == expected)
            #expect(L10n.AppVoice.voiceLanguagesUnavailable != L10n.AppVoice.voiceLanguageTitle)
        }
    }

    @Test
    @MainActor
    func failedRefreshMarksLanguagesUnavailableAndPreservesTheUserChoice() async {
        let settings = makeIsolatedSpeechSettingsStore()
        settings.setSpeechLanguage("ja")
        let caps = TestFixtures.speechCapabilities()
        let model = VoicePageModel(
            usageStatsStore: TestUsageStatsStore(monthly: MonthlyUsageStats(voiceTotalDuration: 0)),
            capabilitiesProvider: MockCapabilitiesProvider(capabilities: caps, error: SpeechCapabilitiesError.invalidResponse),
            speechSettings: settings,
            uiState: VoicePageUIState(monthlyUsageDuration: 0, caps: caps)
        )
        await model.refresh()
        #expect(model.uiState.caps == nil)
        #expect(settings.voiceInputSettings.language == "ja")
    }

    @Test
    @MainActor
    func refreshClearsStoredSelectionsMissingFromCapabilities() async {
        let store = makeIsolatedSpeechSettingsStore()
        let caps = TestFixtures.speechCapabilities()
        // A delisted ASR model: not in caps → should be cleared (falling back to the backend default)
        store.setAsrModel("removed-asr-model")
        // A polish model still in caps: should be kept (reconciliation must not wrongly hit a valid selection)
        let validPolishModel = caps.polishProviders.first!.models.first!
        store.setPolishModel(validPolishModel)

        let model = VoicePageModel(
            usageStatsStore: TestUsageStatsStore(
                monthly: MonthlyUsageStats(voiceTotalDuration: 0)
            ),
            capabilitiesProvider: MockCapabilitiesProvider(
                capabilities: caps
            ),
            speechSettings: store,
            calendar: .current,
            clock: { Date() }
        )

        await model.refresh()

        #expect(store.asrModel == "")
        #expect(store.polishModel == validPolishModel)
    }

    /// Dictation polishes only with the first polish provider, so a stored model of any later provider would never take
    /// effect; refresh clears it back to the backend default.
    @Test(.bug(id: "polish-model-of-unused-provider",
               "The debug polish model list offered models of a second provider that dictation never uses"))
    @MainActor
    func refreshClearsAPolishModelOfAProviderDictationDoesNotUse() async {
        let store = makeIsolatedSpeechSettingsStore()
        var caps = TestFixtures.speechCapabilities()
        caps.polishProviders.append(PolishProviderCapability(name: "polish-second", models: ["second-model"]))
        store.setPolishModel("second-model")
        let model = VoicePageModel(
            usageStatsStore: TestUsageStatsStore(monthly: MonthlyUsageStats(voiceTotalDuration: 0)),
            capabilitiesProvider: MockCapabilitiesProvider(capabilities: caps),
            speechSettings: store,
            calendar: .current,
            clock: { Date() }
        )

        await model.refresh()

        #expect(store.polishModel == "")
    }

    @Test(arguments: [true, false])
    @MainActor
    func refreshingCapabilitiesPreservesContextPreferences(enabled: Bool) async {
        let store = makeIsolatedSpeechSettingsStore()
        store.setUseAXApplicationContext(enabled)
        store.setUseScreenOCRContext(enabled)
        let model = VoicePageModel(
            usageStatsStore: TestUsageStatsStore(monthly: MonthlyUsageStats(voiceTotalDuration: 0)),
            capabilitiesProvider: MockCapabilitiesProvider(capabilities: TestFixtures.speechCapabilities()),
            speechSettings: store
        )

        await model.refresh()

        #expect(store.useAXApplicationContext == enabled)
        #expect(store.useScreenOCRContext == enabled)
    }

    /// An isolated UserDefaults suite, to avoid polluting .standard and other tests.
    @MainActor
    private func makeIsolatedSpeechSettingsStore() -> SpeechSettingsStore {
        let defaults = UserDefaults(suiteName: "VoicePageModelTests-\(UUID().uuidString)")!
        return SpeechSettingsStore(defaults: defaults)
    }
}

/// Usage duration formatting. Before asserting, pin the persisted language choice to English —
/// `AppLocale` gives the user's choice priority over the declared language, and when the host machine stores a Chinese choice,
/// not pinning would yield a Chinese string.
@Suite("VoiceUsageDurationFormatter")
struct VoiceUsageDurationFormattingTests {

    /// Executed while pinned; `AppLocale` gives the user's choice priority over the declared language, and without pinning it would produce a Chinese string from the host machine's persisted choice.
    private func pinnedEnglish<T>(_ body: () throws -> T) rethrows -> T {
        UserDefaults.standard.set("en", forKey: AppPreferenceKeys.Locale.selection)
        defer { UserDefaults.standard.removeObject(forKey: AppPreferenceKeys.Locale.selection) }
        return try body()
    }

    @Test(arguments: [(45 * 60, "45 min"), ((2 * 60 + 15) * 60, "2 hr 15 min")])
    func formatsMonthlyUsage(seconds: Int, expected: String) {
        let formatted = pinnedEnglish { VoiceUsageDurationFormatter.formatMonthlyUsage(duration: TimeInterval(seconds)) }
        #expect(formatted == expected)
    }
}
