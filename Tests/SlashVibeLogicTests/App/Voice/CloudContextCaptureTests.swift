import Foundation
import os
import Testing
@testable import SlashVibeApplication
import SlashVibeDomain
@testable import SlashVibeInfrastructure

@Suite
@VoiceCaptureActor
struct CloudContextCaptureTests {
    @Test
    func cloudKeepsUniqueNearbyTermsWithinTheProviderBudget() {
        let ax = HostScreenTextContext(lines: ["星禾", "密码 abc", "https://example.com", "林宇彤"])
        let ocr = HostScreenLineSnapshot(lines: ["星 禾\n陆铭\n无法容纳"], capturedAt: Date())
        #expect(HostScreenLineMerger.cloudContext(ax: ax, ocr: ocr, limit: 9) == "星禾\n林宇彤\n陆铭")
        #expect(HostScreenLineMerger.cloudContext(ax: ax, ocr: nil, limit: 1) == nil)
        let rows = HostScreenTextContext(lines: (1...9).map { "term\($0)" })
        #expect(HostScreenLineMerger.cloudContext(ax: rows, ocr: nil, limit: 240)?.split(separator: "\n").count == 6)
    }

    @Test(arguments: ["Password", "Contraseña", "密码", "Mot de passe", "Passwort", "Senha",
                      "パスワード", "비밀 번호", "Codice di verifica", "ПАРОЛЬ", "Wachtwoord"])
    func cloudOmitsCredentialLinesInMixedLanguageWindows(label: String) {
        let sensitive = "\(label) 123456"
        let ax = HostScreenTextContext(lines: [sensitive, "Novera"])
        let ocr = HostScreenLineSnapshot(lines: [sensitive, "東京駅"], capturedAt: Date())
        #expect(HostScreenLineMerger.cloudContext(ax: ax, ocr: ocr, limit: 240) == "Novera\n東京駅")
    }

    @Test
    func cropUsesWindowScaleAndClipsAtDisplayEdges() throws {
        let crop = try #require(VisionHostScreenLineCaptureAdapter.cropRect(
            HostScreenRect(x: -550, y: 170, width: 200, height: 120),
            window: CGRect(x: -500, y: 100, width: 400, height: 180),
            pixels: CGSize(width: 800, height: 360)
        ))
        #expect(crop.pixels == CGRect(x: 0, y: 140, width: 300, height: 220))
        #expect(crop.screen == CGRect(x: -500, y: 170, width: 150, height: 110))
    }

    @Test(arguments: [false, true])
    func inputEndOrConnectedSocketStopsWaitingForLateOCR(transportReady: Bool) async throws {
        let capture = CloudContextCapture()
        let source = WindowFixture(mode: .slowOCR)
        let result = Task {
            await capture.collect(source: source, ocr: source, useAX: false,
                                  deadline: .now.advanced(by: .seconds(3)))
        }
        try #require(await eventuallyHolds { await source.ocrRead })
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        capture.finish(transportReady: transportReady)
        #expect(source.cancellation.snapshot() == ["OCR"])
        #expect(await result.value?.merged(limit: 240) == nil)
        let ended = ContinuousClock.now
        #expect(ended < deadline)
    }

    @Test(.bug(id: "speech-consent-at-focus", "A delayed target capture started reading the window after revocation"),
          arguments: [SpeechEngine.slashVibeCloud, .plugin(id: "speech")])
    func revokingContextWhileWaitingForFocusPreventsWindowReads(engine: SpeechEngine) async throws {
        let source = WindowFixture(mode: .both)
        let consent = OSAllocatedUnfairLock(initialState: true)
        let target = MockTranscriptTargetCapturer { consent.withLock { $0 = false } }
        let starter = MockSpeechSessionStarter()
        let delegate = MockVoiceSessionRunnerDelegate()
        let runner = VoiceCaptureSessionRunner(
            audioInputSource: MockAudioInputSource(),
            router: .init(starter: starter, capabilities: MockCapabilitiesProvider(capabilities: TestFixtures.speechCapabilities())),
            transcriptPublisher: MockTranscriptPublisher(), transcriptTargetCapturer: target,
            settingsProvider: {
                let allowed = consent.withLock { $0 }
                let plugin = engine != .slashVibeCloud
                var settings = VoiceInputSettings(polishEnabled: false, language: "en", sampleRate: 16_000,
                    useAXApplicationContext: plugin && allowed, useScreenOCRContext: plugin && allowed, speechEngine: engine)
                settings.cloudAXEnabled = !plugin && allowed
                return settings
            }, sceneEnvironmentCapturer: source, screenLineCapturer: source,
            sceneClassifier: DefaultSceneClassifier(rulesProvider: FixedSceneRulesProvider()),
            sleepClock: ManualSleepClock(), delegate: delegate)
        await runner.handleKeyDown(source: .onScreenButton)
        try #require(await eventuallyHolds { await delegate.lastSnapshot?.state == .recording })
        #expect(await !source.attempted)
        #expect(starter.startRequests.first?.asrContextPlanned == false)
        await runner.cancel()
    }

    @Test(.bug(id: "cloud-context-mic-start", "Microphone startup used up the window capture budget"))
    func slowMicrophoneKeepsTextCapturedBeforeItWasReady() async throws {
        var caps = TestFixtures.speechCapabilities()
        caps.asrProviders[0].languages = ["zh"]
        caps.asrProviders[0].contextLanguages = ["zh"]
        caps.asrProviders[0].maxContextChars = 240
        let source = WindowFixture(mode: .both)
        let audio = GatedMicrophone()
        let starter = MockSpeechSessionStarter()
        var settings = VoiceInputSettings(polishEnabled: true, language: "zh", sampleRate: 16_000)
        settings.cloudAXEnabled = true
        settings.cloudOCREnabled = true
        let delegate = MockVoiceSessionRunnerDelegate()
        let runner = makeTestVoiceRunner(
            audioInputSource: audio, starter: starter, capabilities: caps, settings: settings,
            sceneCapturer: source, screenLineCapturer: source, delegate: delegate
        )
        let start = Task { await runner.handleKeyDown(source: .onScreenButton) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await source.bothRead) && ContinuousClock.now < deadline { await Task.yield() }
        #expect(await source.bothRead)
        #expect(starter.startRequests.isEmpty)
        audio.gate.continuation.finish()
        await start.value
        while starter.startRequests.isEmpty && ContinuousClock.now < deadline { await Task.yield() }
        #expect(starter.startRequests.first?.asrContext == "林宇彤\n陆铭")
        await runner.cancel()
    }

    private final class GatedMicrophone: MockAudioInputSource, @unchecked Sendable {
        let gate = AsyncStream<Void>.makeStream()
        override func startCapture(sampleRate: Int) async throws -> AsyncThrowingStream<AudioChunk, Error> {
            for await _ in gate.stream {}
            return try await super.startCapture(sampleRate: sampleRate)
        }
    }

    @Test(arguments: [false, true])
    func aStopBeforeFocusIsReadyPreventsAnyWindowRead(transportReady: Bool) async {
        let source = WindowFixture(mode: .both)
        let capture = CloudContextCapture()
        capture.finish(transportReady: transportReady)
        let snapshot = await capture.collect(
            source: source, ocr: source, useAX: true, deadline: .now.advanced(by: .seconds(1))
        )
        #expect(snapshot == nil)
        #expect(await !source.attempted)
    }

    @Test(arguments: ["en-US", "es-ES", "zh-Hans", "fr-FR", "de-DE", "pt-BR",
                      "ja-JP", "ko-KR", "it-IT", "ru-RU", "nl-NL"])
    func systemLanguageKeepsHotWordsAndEligibleWindowText(locale: String) async throws {
        try await checkStart(mode: .both, systemLanguage: locale)
    }

    @Test(arguments: [Mode.delayedOCR, .ocrOnly, .ocrDenied, .slowOCR, .noPermission, .automatic, .legacy, .disabled, .unsupportedContext])
    func recordingStartsWithOnlyAuthorizedReadyText(mode: Mode) async throws {
        try await checkStart(mode: mode)
    }

    private func checkStart(mode: Mode, systemLanguage: String? = nil) async throws {
        var caps = TestFixtures.speechCapabilities()
        let language = systemLanguage.map { String($0.prefix { $0 != "-" }) } ?? "zh"
        caps.asrProviders[0].languages = [language, "id"]
        if mode != .legacy {
            caps.asrProviders[0].contextLanguages = [language]
            caps.asrProviders[0].maxContextChars = 240
        }
        let source = WindowFixture(mode: mode)
        let starter = MockSpeechSessionStarter()
        let delegate = MockVoiceSessionRunnerDelegate()
        let selected = mode == .unsupportedContext ? "id" : language
        let cleanup = mode == .automatic || mode == .both
        var settings = VoiceInputSettings(polishEnabled: cleanup, language: nil, sampleRate: 16_000)
        settings.systemLanguage = systemLanguage
        if systemLanguage == nil && mode != .automatic { settings.language = selected }
        settings.cloudAXEnabled = mode != .disabled && mode != .ocrOnly
        settings.cloudOCREnabled = mode != .disabled
        let runner = makeTestVoiceRunner(
            starter: starter, capabilities: caps, settings: settings, hotWords: ["Cloud"],
            sceneCapturer: source, screenLineCapturer: source, delegate: delegate
        )
        await runner.handleKeyDown(source: .onScreenButton)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while starter.startRequests.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let request = try #require(starter.startRequests.first)
        let expected: String? = switch mode {
        case .both, .delayedOCR, .ocrOnly: "林宇彤\n陆铭"
        case .ocrDenied, .slowOCR: "林宇彤"
        default: nil
        }
        #expect(request.asrContext == expected)
        #expect(request.hotWords == (mode == .automatic ? [] : ["Cloud"]))
        #expect(request.smartCleanup == cleanup)
        let json = try CloudSpeechSessionStarter.startFrame(for: request)
        let frame = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(frame["smartCleanup"] as? Bool == cleanup)
        #expect(frame["language"] as? String == (mode == .automatic ? nil : selected))
        #expect(frame["asrContext"] as? String == expected)
        // Capability negotiation can finish before or after local sampling.
        // Neither an unsupported nor a legacy server may receive text.
        if mode != .legacy && mode != .unsupportedContext {
            #expect(await source.attempted == ![Mode.automatic, .disabled].contains(mode))
        }
        await runner.cancel()
    }

    enum Mode: Sendable { case both, delayedOCR, ocrOnly, ocrDenied, slowOCR, noPermission, automatic, legacy, disabled, unsupportedContext }

    private actor WindowFixture: CloudWindowSource, CloudWindowOCRSource {
        let mode: Mode
        var attempted = false
        var axRead = false
        nonisolated let cancellation = MockInvocationRecorder()
        var ocrRead = false
        var bothRead: Bool { axRead && ocrRead }
        init(mode: Mode) { self.mode = mode }
        func captureAppIdentity(includeBrowserURL: Bool) async -> AppIdentity { AppIdentity(bundleId: "test") }
        func captureScreenContext() async -> HostScreenTextContext? { Issue.record("Unexpected plugin AX read"); return nil }
        func captureLines() async -> HostScreenLinesCaptureResult {
            Issue.record("Unexpected full-window OCR")
            return .unavailable(.featureDisabled)
        }
        func cloudInputRegion() async -> HostScreenRect? {
            attempted = true
            return mode == .noPermission ? nil : HostScreenRect(x: 0, y: 0, width: 400, height: 120)
        }
        func cloudText(in region: HostScreenRect) async -> HostScreenTextContext? {
            axRead = true
            if mode == .ocrOnly { Issue.record("AX text not authorized") }
            return HostScreenTextContext(lines: ["林宇彤"])
        }
        func captureLines(in region: HostScreenRect) async -> HostScreenLinesCaptureResult {
            if mode != .slowOCR { ocrRead = true }
            if mode == .ocrDenied { return .unavailable(.permissionDenied) }
            if mode == .delayedOCR { try? await Task.sleep(for: .milliseconds(400)) }
            if mode == .slowOCR {
                await withTaskCancellationHandler {
                    ocrRead = true
                    try? await Task.sleep(for: .seconds(5))
                } onCancel: {
                    self.cancellation.append("OCR")
                }
            }
            return .captured(HostScreenLineSnapshot(lines: ["林宇彤", "陆铭"], capturedAt: Date()))
        }
    }
}
