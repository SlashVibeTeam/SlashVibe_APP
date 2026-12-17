import Foundation
import SlashVibeDomain
import Testing

/// session.start request construction: up-front validation of the hot-word triple limit (count / per-item chars / total chars),
/// aligned with the strict validation of backend caps.SupportsHotWords (exceeding the limit fails the whole session with WS_CONFIG_INVALID).
@Suite
struct SpeechSessionRequestBuilderTests {
    struct Row: Sendable {
        let maxHotWords: Int
        let maxHotWordItemChars: Int
        let maxHotWordChars: Int
        let hotWords: [String]
        let expected: [String]
    }

    private func makeCaps(
        maxHotWords: Int,
        maxHotWordItemChars: Int,
        maxHotWordChars: Int
    ) -> SpeechCapabilities {
        SpeechCapabilities(
            asrProviders: [
                ASRProviderCapability(
                    name: TestFixtures.Fake.asrProviderName,
                    models: [TestFixtures.Fake.asrModelName],
                    languages: [],
                    maxHotWords: maxHotWords,
                    maxHotWordItemChars: maxHotWordItemChars,
                    maxHotWordChars: maxHotWordChars,
                    sampleRates: [16_000],
                    maxSessionSeconds: 300
                )
            ],
            polishProviders: [],
            timeouts: TestFixtures.defaultTimeouts
        )
    }

    private func makeHotWordsRequest(
        caps: SpeechCapabilities,
        hotWords: [String]
    ) throws -> SpeechSessionRequest {
        try SpeechSessionRequestBuilder.makeRequest(
            caps: caps,
            settings: VoiceInputSettings(polishEnabled: false, language: "en", sampleRate: 16_000),
            hotWords: hotWords
        )
    }

    @Test
    func onlySystemDefaultsFallBackAndOnlyCloudAutoOmitsHotWords() throws {
        var caps = makeCaps(maxHotWords: 10, maxHotWordItemChars: 30, maxHotWordChars: 100)
        caps.asrProviders[0].languages = ["zh", "en", "ja"]
        var settings = VoiceInputSettings(polishEnabled: false, language: nil, systemLanguage: "ja-JP", sampleRate: 16_000)
        func request() throws -> SpeechSessionRequest {
            try SpeechSessionRequestBuilder.makeRequest(caps: caps, settings: settings, hotWords: ["SlashVibe"])
        }
        #expect(try request().language == "ja")
        #expect(try request().smartCleanup == false)
        settings.systemLanguage = "zh-Hant-TW"
        #expect(try request().language == "zh")
        settings.systemLanguage = "sv-SE"
        #expect(try request().language == "en")
        #expect(try request().hotWords == ["SlashVibe"])
        settings.language = "ko"
        #expect(throws: SpeechFailure.languageUnsupported(language: "ko")) { try request() }
        settings.language = nil
        settings.systemLanguage = nil
        #expect(try request().language == nil)
        #expect(try request().hotWords.isEmpty)
        settings.speechEngine = .plugin(id: "test.asr")
        #expect(try request().hotWords == ["SlashVibe"])
    }

    /// Triple-limit matrix: stop appending when the total character count exceeds the limit, unlimited when the total is 0, a single over-limit word only drops that word.
    @Test(arguments: [
        Row(maxHotWords: 10, maxHotWordItemChars: 30, maxHotWordChars: 5,
            hotWords: ["abcd", "efgh", "ij"], expected: ["abcd"]),
        Row(maxHotWords: 10, maxHotWordItemChars: 30, maxHotWordChars: 0,
            hotWords: ["abcd", "efgh", "ijk"], expected: ["abcd", "efgh", "ijk"]),
        Row(maxHotWords: 10, maxHotWordItemChars: 2, maxHotWordChars: 10_000,
            hotWords: ["abc", "de", "fg"], expected: ["de", "fg"]),
    ])
    func hotWordLimitsTruncate(_ row: Row) throws {
        let request = try makeHotWordsRequest(
            caps: makeCaps(
                maxHotWords: row.maxHotWords,
                maxHotWordItemChars: row.maxHotWordItemChars,
                maxHotWordChars: row.maxHotWordChars
            ),
            hotWords: row.hotWords
        )
        #expect(request.hotWords == row.expected)
    }

    /// Character counting is by Unicode scalar (= the server's rune convention): the combining sequence "e" + U+0301 is
    /// 1 grapheme but 2 scalars; the scalar convention catches it, while the grapheme convention would let it through.
    @Test
    func itemCharsCountUnicodeScalarsNotGraphemes() throws {
        let request = try makeHotWordsRequest(
            caps: makeCaps(maxHotWords: 10, maxHotWordItemChars: 1, maxHotWordChars: 0),
            hotWords: ["e\u{0301}"]
        )
        #expect(request.hotWords == [])
    }
}
