import SlashVibeDomain
import Testing

/// The language check follows the server's session.start rule: for a language it does not accept the server answers
/// WS_REFRESH_CAPABILITIES or WS_CONFIG_INVALID and closes the session, so the client must catch it first.
@Suite
struct SpeechCapabilitiesLanguageTests {
    private func makeCaps(languages: [String]) -> SpeechCapabilities {
        SpeechCapabilities(
            asrProviders: [
                ASRProviderCapability(
                    name: TestFixtures.Fake.asrProviderName,
                    models: [TestFixtures.Fake.asrModelName],
                    languages: languages,
                    maxHotWords: 0,
                    maxHotWordItemChars: 0,
                    maxHotWordChars: 0,
                    sampleRates: [16_000],
                    maxSessionSeconds: 300
                )
            ],
            polishProviders: [],
            timeouts: TestFixtures.defaultTimeouts
        )
    }

    @Test(arguments: [
        ("it", true), ("IT", true), ("it-IT", true), (" it ", true),
        ("zh-TW", true), ("zh-hk", true), ("fil", true), ("yue", true),
        ("xx", false), ("", false), ("-it", false),
    ])
    func matchesByPrimarySubtagIgnoringCase(language: String, accepted: Bool) {
        let caps = makeCaps(languages: ["zh", "en", "zh-TW", "it", "fil", "yue"])
        #expect(caps.acceptsLanguage(language, model: nil) == accepted)
    }

    /// An empty list accepts anything (the production provider configures no languages; recognition plugins report none).
    @Test
    func emptyLanguageListAcceptsAnything() {
        #expect(makeCaps(languages: []).acceptsLanguage("it", model: TestFixtures.Fake.asrModelName))
    }
}
