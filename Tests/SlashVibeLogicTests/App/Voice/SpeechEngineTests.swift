import Foundation
import Testing
@testable import SlashVibeApplication
import SlashVibeDomain

@Suite("SpeechEngine", .serialized)
@VoiceCaptureActor
struct SpeechEngineTests {
    private static let customSettings = VoiceInputSettings(
        polishEnabled: true, language: nil, sampleRate: 16_000,
        speechEngine: .plugin(id: "example.asr")
    )

    @Test(.bug(id: "recognizer-changed-during-start", "Changing the selection could redirect an in-flight dictation"),
          arguments: [false, true])
    func changingEngineWhileReadingDictionaryKeepsTheOriginalRecipient(retry: Bool) async throws {
        let initial = MockSpeechSessionStarter()
        let other = MockSpeechSessionStarter()
        let caps = MockCapabilitiesProvider(capabilities: TestFixtures.speechCapabilities())
        let engine = LockedEngine(.plugin(id: "first"))
        let fallback = SpeechEngineRoute(starter: other, capabilities: caps)
        let router = SpeechEngineRouter(cloud: fallback) { id, _ in
            id == "first" ? SpeechEngineRoute(starter: initial, capabilities: caps) : fallback
        }
        let settings: @Sendable () -> VoiceInputSettings = {
            VoiceInputSettings(polishEnabled: false, language: "en", sampleRate: 16_000, speechEngine: engine.value)
        }
        let words: @Sendable () async -> [String] = {
            engine.value = .plugin(id: "second")
            return ["private"]
        }
        if retry {
            let retrier = DictationTranscriptionRetryEngine(
                router: router, settingsProvider: settings, hotWordsProvider: words, chunkInterval: nil)
            for client in [initial.client, other.client] {
                client.emit(.final(text: "result", secondPass: nil))
                client.emit(.closed)
            }
            _ = try await retrier.transcribe(pcm: Data([1, 0]), sampleRate: 16_000)
        } else {
            let delegate = MockVoiceSessionRunnerDelegate()
            let runner = VoiceCaptureSessionRunner(
                audioInputSource: MockAudioInputSource(), router: router,
                transcriptPublisher: MockTranscriptPublisher(), transcriptTargetCapturer: nil,
                settingsProvider: settings, hotWordsProvider: words,
                sceneClassifier: DefaultSceneClassifier(rulesProvider: FixedSceneRulesProvider()),
                sleepClock: ManualSleepClock(), delegate: delegate)
            await runner.handleKeyDown(source: .onScreenButton)
            try #require(await eventuallyHolds { await delegate.lastSnapshot?.state == .recording })
            await runner.cancel()
        }
        #expect(engine.value == .plugin(id: "second"))
        #expect(initial.startRequests.count == 1)
        #expect(other.startRequests.isEmpty)
    }

    @Test
    func aLaterGrantCannotWidenTheOriginalContext() {
        var initial = Self.customSettings
        initial.useAXApplicationContext = true
        initial.sendsHotWords = false
        var latest = initial
        latest.sendsHotWords = true
        latest.useScreenOCRContext = true
        #expect(initial.applyingCurrentGrants(latest) ==
            .init(screenContext: true, screenOCR: false, hotwords: false))
        latest.useAXApplicationContext = false
        #expect(initial.applyingCurrentGrants(latest) ==
            .init(screenContext: false, screenOCR: false, hotwords: false))
    }

    @Test(.bug(id: "speech-stale-capabilities", "A request the backend rejected for outdated capabilities was built from the same cached copy until it expired"),
          arguments: [("WS_REFRESH_CAPABILITIES", 2), ("WS_CONFIG_INVALID", 2), ("WS_ASR_UPSTREAM", 1)], [false, true])
    func aRejectedConfigurationMakesTheNextAttemptReadCapabilitiesAgain(
        rejected: (code: String, expectedReads: Int), resolvesWindowText: Bool
    ) async throws {
        let rejection = SpeechSessionStartError.server(code: rejected.code, message: "")
        let capabilities = CachingCapabilitiesSource()
        let route = SpeechEngineRoute(starter: MockSpeechSessionStarter(startError: rejection), capabilities: capabilities)

        _ = try await route.capabilities.load()
        await #expect(throws: rejection) {
            let request = SpeechSessionRequest(model: "", sampleRate: 16_000)
            _ = resolvesWindowText
                ? try await route.start(request, handshakeTimeout: .seconds(1),
                                         context: SpeechStartContext(transportReady: {}, resolve: { nil }))
                : try await route.start(request, handshakeTimeout: .seconds(1))
        }
        _ = try await route.capabilities.load()

        #expect(await capabilities.backendReads == rejected.expectedReads)
    }

    /// The plugin switch can only turn off a context that is globally on, not turn on one that is globally off.
    @Test(arguments: [
        (true, true, SpeechPluginContextSwitches.unrestricted, true, true),
        (true, true, SpeechPluginContextSwitches(screenContext: false, screenOCR: true, hotwords: true), false, true),
        (false, false, SpeechPluginContextSwitches.unrestricted, false, false),
        (true, false, SpeechPluginContextSwitches(screenContext: true, screenOCR: false, hotwords: false), true, false),
    ])
    func pluginSwitchesOnlyNarrowGlobalContext(
        globalAX: Bool, globalOCR: Bool, switches: SpeechPluginContextSwitches, expectedAX: Bool, expectedOCR: Bool
    ) {
        let settings = VoiceInputSettings(
            polishEnabled: false, language: nil, sampleRate: 16_000,
            useAXApplicationContext: globalAX, useScreenOCRContext: globalOCR,
            speechEngine: .plugin(id: "example.asr")
        ).applying(switches)
        #expect(settings.useAXApplicationContext == expectedAX)
        #expect(settings.useScreenOCRContext == expectedOCR)
    }

    /// Login is only a cloud-side precondition: a speech recognition plugin that is not logged in can still start dictation.
    @Test
    func customEngineDoesNotRequireLogin() async throws {
        let auth = MockAuthTokenSource(token: nil, credentialState: .absent)
        let audio = MockAudioInputSource()
        let delegate = MockVoiceSessionRunnerDelegate()
        let runner = makeTestVoiceRunner(
            audioInputSource: audio,
            settings: Self.customSettings,
            authTokenProvider: auth,
            delegate: delegate
        )

        await runner.handleKeyDown(source: .onScreenButton)

        try await eventually { delegate.lastSnapshot?.state == .recording }
        #expect(audio.startCallCount == 1)
        await runner.cancel()
    }

    @Test(arguments: [
        (SpeechPluginErrorCode.unauthorized, "voice.error.customUnauthorized"),
        (SpeechPluginErrorCode.unreachable, "voice.error.customUnreachable"),
        (SpeechPluginErrorCode.networkUnavailable, "voice.error.networkUnavailable"),
        (SpeechPluginErrorCode.commandFailed, "voice.error.customCommandFailed"),
    ])
    func customFailureAfterKeyUpPointsAtWhatToFix(code: String, messageKey: String) async throws {
        let starter = MockSpeechSessionStarter()
        let delegate = MockVoiceSessionRunnerDelegate()
        let runner = makeTestVoiceRunner(starter: starter, settings: Self.customSettings,
                                         minimumRecordingDuration: .zero, delegate: delegate)

        await runner.handleKeyDown(source: .onScreenButton)
        try await eventually { delegate.lastSnapshot?.state == .recording }
        await runner.handleKeyUp()
        starter.client.emit(.error(code: code, message: "HTTP", fatal: true))

        try await eventually { delegate.lastSnapshot?.state == .failed }
        #expect(delegate.lastSnapshot?.userMessage?.key == messageKey)
    }

    /// Failures that happen at press time: pointing to places the user can fix (re-enable the plugin, the adapter self-reports unconfigured).
    @Test(arguments: [
        (SpeechPluginErrorCode.notConfigured, "voice.error.customNotConfigured"),
        (SpeechPluginErrorCode.pluginUnavailable, "voice.error.customPluginUnavailable"),
    ])
    func startFailurePointsAtWhatToFix(code: String, messageKey: String) async throws {
        let starter = MockSpeechSessionStarter(
            startError: SpeechSessionStartError.server(code: code, message: "start")
        )
        let delegate = MockVoiceSessionRunnerDelegate()
        let runner = makeTestVoiceRunner(starter: starter, settings: Self.customSettings, delegate: delegate)

        await runner.handleKeyDown(source: .onScreenButton)
        try await eventually { delegate.lastSnapshot?.state == .connecting }
        await runner.handleKeyUp()

        try await eventually { delegate.lastSnapshot?.state == .failed }
        #expect(delegate.lastSnapshot?.userMessage?.key == messageKey)
    }
}

/// Caches like the cloud client: the backend is read again only after `invalidate`.
private actor CachingCapabilitiesSource: SpeechCapabilitiesSource {
    private(set) var backendReads = 0
    private var isCached = false

    func load() async throws -> SpeechCapabilities {
        if !isCached { backendReads += 1 }
        isCached = true
        return TestFixtures.speechCapabilities()
    }

    func invalidate() async { isCached = false }
}

private final class LockedEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: SpeechEngine

    init(_ engine: SpeechEngine) { self.engine = engine }

    var value: SpeechEngine {
        get { lock.withLock { engine } }
        set { lock.withLock { engine = newValue } }
    }
}

@VoiceCaptureActor
private func eventually(
    timeout: TimeInterval = 2,
    pollInterval: TimeInterval = 0.005,
    condition: @escaping () -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return }
        try await Task.sleep(for: .seconds(pollInterval))
    }
    Issue.record("Condition not met before timeout")
}
