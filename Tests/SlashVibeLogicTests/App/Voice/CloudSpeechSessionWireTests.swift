import Foundation
import Testing
@testable import SlashVibeInfrastructure
import SlashVibeDomain

@Suite
struct CloudSpeechSessionWireTests {
    @Test
    func startFrameUsesCamelCaseFields() throws {
        let request = SpeechSessionRequest(
            model: TestFixtures.Fake.asrModelName,
            sampleRate: 16_000,
            language: "zh",
            hotWords: ["SlashVibe"],
            polish: PolishRequest(provider: TestFixtures.Fake.polishProviderName, model: TestFixtures.Fake.polishModelName)
        )

        let frame = try CloudSpeechSessionStarter.startFrame(for: request)
        let data = try #require(frame.data(using: .utf8))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(object["type"] as? String == "session.start")
        #expect(object["model"] as? String == TestFixtures.Fake.asrModelName)
        #expect(object["sampleRate"] as? Int == 16_000)
        #expect(object["smartCleanup"] as? Bool == true)
        #expect(object["language"] as? String == "zh")
        #expect(object["hotWords"] as? [String] == ["SlashVibe"])
        #expect(object["polish"] == nil)
        #expect(object["sceneContext"] == nil)
        #expect(object["sample_rate"] == nil)
        #expect(object["hot_words"] == nil)
        #expect(object["polish_provider"] == nil)
        #expect(object["polish_model"] == nil)
    }

    @Test
    func startFrameWithoutPolishOmitsPolishKeyEntirely() throws {
        let request = SpeechSessionRequest(
            model: TestFixtures.Fake.asrModelNameB,
            sampleRate: 16_000,
            language: "en",
            hotWords: [],
            smartCleanup: false
        )

        let frame = try CloudSpeechSessionStarter.startFrame(for: request)
        let data = try #require(frame.data(using: .utf8))
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(object["type"] as? String == "session.start")
        #expect(object["model"] as? String == TestFixtures.Fake.asrModelNameB)
        #expect(object["smartCleanup"] as? Bool == false)
        #expect(object["polish"] == nil)
    }

    @Test
    func decodeCamelCaseServerEvents() {
        #expect(CloudSpeechSessionClient.decode(#"{"type":"partial","text":"he"}"#) == .partial(text: "he"))
        // opened.sessionId is kept: the client persists it into DictationRecord for cross-side correlation (grep server logs).
        // opened.model is still trimmed (the echo is redundant).
        #expect(CloudSpeechSessionClient.decode(#"{"type":"opened","sessionId":"s-123","model":"\#(TestFixtures.Fake.asrModelName)"}"#) == .opened(sessionID: "s-123"))
        #expect(CloudSpeechSessionClient.decode(#"{"type":"opened","model":"m"}"#) == .opened(sessionID: nil))
        #expect(CloudSpeechSessionClient.decode(#"{"type":"speechStarted"}"#) == .speechStarted)
        #expect(CloudSpeechSessionClient.decode(#"{"type":"final","text":"hello","model":"m"}"#) == .final(text: "hello", secondPass: nil))
        #expect(CloudSpeechSessionClient.decode(#"{"type":"utteranceEnded"}"#) == .utteranceEnded)
        #expect(CloudSpeechSessionClient.decode(#"{"type":"closed"}"#) == .closed)
    }
}
