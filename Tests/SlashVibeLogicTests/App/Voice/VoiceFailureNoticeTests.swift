import Foundation
import Testing
@testable import SlashVibeApplication
import SlashVibeDomain

@Suite("VoiceFailureNotice")
@MainActor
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

    private func wait(_ predicate: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
