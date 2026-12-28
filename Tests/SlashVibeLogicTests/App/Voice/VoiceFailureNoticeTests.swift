import Foundation
import Testing
@testable import SlashVibeApplication
import SlashVibeDomain

@Suite("VoiceFailureNotice")
@VoiceCaptureActor
struct VoiceFailureNoticeTests {
    @Test(arguments: [URLError.Code.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost], [false, true])
    func localOfflineEvidenceIsSeparateFromConnectionFailure(code: URLError.Code, saved: Bool) async throws {
        let audio = MockAudioInputSource()
        let recorder = MockDictationAudioRecorder()
        let delegate = MockVoiceSessionRunnerDelegate()
        delegate.recordingSaved = saved
        let logs = LogCapture()
        let runner = makeTestVoiceRunner(audioInputSource: audio, capabilitiesError: URLError(code),
            audioRecorder: recorder, delegate: delegate, logHandler: logs.handler)
        await runner.handleKeyDown(source: .onScreenButton)
        try await wait { logs.messages().contains { $0.contains("connection failure marked") } }
        audio.emit(AudioChunk(data: Data(repeating: 0x33, count: 320), format: .deepgramLinear16, sequenceNumber: 0))
        #expect(delegate.completions.isEmpty)
        #expect(delegate.lastSnapshot?.userMessage == nil)
        await runner.requestEnd()
        let expectedKey = code == .notConnectedToInternet
            ? (saved ? "voice.error.networkUnavailableSaved" : "voice.error.networkUnavailable")
            : (saved ? "voice.error.recordingSaved" : "voice.error.internal")
        #expect(delegate.lastSnapshot?.userMessage?.key == expectedKey)
        #expect(delegate.completions.last?.audio?.byteCount == 364)
        let failure = delegate.completions.last?.failure
        #expect(failure == (code == .notConnectedToInternet || code == .networkConnectionLost ? .networkUnavailable : .connectionFailed))
        await runner.cancel()
    }

    /// Source: docs/modules/VoiceInput/voice-session-state.md, failure table, the language row: a language in Settings
    /// that caps do not list fails at once without connecting and points to Settings; the app never picks another one.
    @Test
    func unsupportedLanguageFailsBeforeConnectingAndPointsToSettings() async throws {
        let starter = MockSpeechSessionStarter()
        let delegate = MockVoiceSessionRunnerDelegate()
        let runner = makeTestVoiceRunner(starter: starter,
            settings: VoiceInputSettings(polishEnabled: false, language: "it", sampleRate: 16_000),
            delegate: delegate)
        await runner.handleKeyDown(source: .onScreenButton)
        try await wait { delegate.lastSnapshot?.state == .failed }
        #expect(starter.startRequests.isEmpty)
        #expect(delegate.lastSnapshot?.userMessage?.key == "voice.error.languageUnsupported")
        #expect(delegate.completions.last?.failure == .languageUnsupported(language: "it"))
        await runner.cancel()
    }

    /// Capabilities can take seconds to arrive, by which time a short sentence has been spoken and is still unsent.
    @Test(.bug(id: "voice-unsupported-language-loses-recording", "Speech already recorded when the language was rejected was dropped, leaving nothing to retry"))
    func speechRecordedBeforeAnUnsupportedLanguageFailsIsKeptForRetry() async throws {
        let delegate = MockVoiceSessionRunnerDelegate()
        let runner = makeTestVoiceRunner(audioInputSource: AlreadySpeakingAudioInputSource(),
            settings: VoiceInputSettings(polishEnabled: false, language: "it", sampleRate: 16_000),
            audioRecorder: MockDictationAudioRecorder(), delegate: delegate)
        await runner.handleKeyDown(source: .onScreenButton)
        try await wait { delegate.lastSnapshot?.userMessage != nil }
        #expect(delegate.completions.last?.failure == .languageUnsupported(language: "it"))
        #expect(delegate.completions.last?.audio?.byteCount == DictationAudioFile.wavHeaderByteCount + 320)
        #expect(delegate.lastSnapshot?.userMessage?.key == "voice.error.languageUnsupported")
        await runner.cancel()
    }

    @Test(.bug(id: "voice-ended-session-no-sign-in", "A session the backend ended for another sign-in or a disabled account showed the generic recognition failure"),
          arguments: ["AUTH_SIGNED_IN_ELSEWHERE", "AUTH_ACCOUNT_DISABLED", "AUTH_ACCOUNT_NOT_ALLOWED"])
    func aSessionTheBackendEndedAsksToSignInAgain(code: String) async throws {
        let delegate = MockVoiceSessionRunnerDelegate()
        let runner = makeTestVoiceRunner(capabilitiesError: AuthTokenError.sessionInvalidated(code: code), delegate: delegate)
        await runner.handleKeyDown(source: .onScreenButton)
        try await wait { delegate.lastSnapshot?.state == .preparing }
        await runner.handleKeyUp()
        try await wait { delegate.lastSnapshot?.state == .failed }
        #expect(delegate.lastSnapshot?.userMessage?.key == "voice.error.requiresLogin")
        await runner.cancel()
    }

    private func wait(_ predicate: @VoiceCaptureActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Capture that already holds one chunk of speech when it opens.
private final class AlreadySpeakingAudioInputSource: MockAudioInputSource, @unchecked Sendable {
    override func startCapture(sampleRate: Int) async throws -> AsyncThrowingStream<AudioChunk, Error> {
        let stream = try await super.startCapture(sampleRate: sampleRate)
        emit(AudioChunk(data: Data(repeating: 0x33, count: 320), format: .deepgramLinear16, sequenceNumber: 0))
        return stream
    }
}
