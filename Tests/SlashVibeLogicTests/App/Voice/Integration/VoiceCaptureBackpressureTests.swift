import Foundation
import Testing
@testable import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure

@Suite
@VoiceCaptureActor
struct VoiceCaptureBackpressureTests {
    enum Outcome: CaseIterable, Sendable {
        case resumed, rejected, closed, timedOut, diskUnavailable, overflow
    }

    @Test(arguments: Outcome.allCases)
    func pendingUploadPreservesEveryRecordedFrameAndOnlyCompleteSpeechCanBeDelivered(_ outcome: Outcome) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        if outcome == .diskUnavailable {
            // A file where the recording directory belongs also fails for a privileged test host.
            try Data().write(to: directory)
        }
        let audio = MockAudioInputSource()
        let service = PausedSpeechService()
        let delegate = MockVoiceSessionRunnerDelegate()
        let publisher = MockTranscriptPublisher()
        let clock = ManualSleepClock()
        let logs = LogCapture()
        let runner = VoiceCaptureSessionRunner(
            audioInputSource: audio, speechSessionStarter: service,
            capabilitiesProvider: MockCapabilitiesProvider(capabilities: TestFixtures.speechCapabilities()),
            transcriptPublisher: publisher, transcriptTargetCapturer: nil,
            settingsProvider: { VoiceInputSettings(polishEnabled: false, language: nil, sampleRate: 16_000) },
            sceneClassifier: DefaultSceneClassifier(rulesProvider: FixedSceneRulesProvider()),
            sleepClock: clock, minimumRecordingDuration: .zero, logHandler: logs.handler,
            audioRecorder: WAVDictationAudioRecorder(directoryURL: directory), delegate: delegate
        )
        await runner.handleKeyDown(source: .globalShortcut)
        try #require(await eventuallyHolds { await delegate.lastSnapshot?.state == .recording })
        let frames = (0..<(outcome == .overflow ? 1_100 : 8)).map {
            Data(repeating: UInt8(truncatingIfNeeded: $0), count: 4_096)
        }
        for (sequence, data) in frames.enumerated() {
            audio.emit(AudioChunk(data: data, format: .deepgramLinear16, sequenceNumber: Int64(sequence)))
            if sequence == 0 { try #require(await eventuallyHolds { await service.isSending }) }
        }
        if outcome == .overflow {
            try #require(await eventuallyHolds { logs.messages().contains { $0.contains("upload buffer exhausted") } })
            #expect(delegate.lastSnapshot?.state == .recording)
        }
        let stop = Task { await runner.handleKeyUp() }
        try #require(await eventuallyHolds { audio.stopCallCount == 1 })
        #expect(await service.finalizations.isEmpty)
        switch outcome {
        case .resumed:
            await service.resume()
            try #require(await eventuallyHolds { await service.finalizations.count == 1 })
            #expect(await service.finalizations == [frames])
            service.emit(.final(text: "complete", secondPass: nil))
            service.emit(.closed)
        case .rejected, .diskUnavailable:
            await service.resume(failing: true)
        case .closed:
            service.emit(.final(text: "first part", secondPass: nil))
            service.emit(.closed)
        case .timedOut:
            try #require(await eventuallyHolds { await clock.requestedDurations.contains(.seconds(50)) })
            await clock.advance(duration: .seconds(50))
        case .overflow:
            await service.resume()
        }
        // A blocked network write can ignore cancellation. The local outcome must come first.
        try #require(await eventuallyHolds { await delegate.completions.count == 1 })
        await stop.value
        await service.resume()
        let completion = try #require(delegate.completions.first)
        if outcome == .diskUnavailable {
            #expect(completion.audio == nil)
            #expect(delegate.lastSnapshot?.userMessage?.key == "voice.error.internal")
        } else {
            let wav = try #require(completion.audio)
            let contents = try Data(contentsOf: directory.appendingPathComponent(wav.fileName))
            let expected = frames.reduce(into: Data()) { $0.append($1) }
            #expect(contents.dropFirst(DictationAudioFile.wavHeaderByteCount) == expected)
            #expect(contents.count == wav.byteCount)
        }
        if outcome == .resumed {
            #expect(await publisher.snapshot() == ["complete"])
        } else {
            #expect(await service.finalizations.isEmpty)
            #expect(await publisher.snapshot().isEmpty)
            if outcome == .closed {
                guard case .recognitionInterrupted(let partial) = completion.kind else {
                    Issue.record("A close while draining must preserve the interrupted transcript")
                    return
                }
                #expect(partial?.original == "first part")
            } else {
                #expect(completion.failure == .connectionFailed)
            }
        }
        await runner.cancel()
        await clock.advanceAll()
    }
}

/// The first write suspends until explicitly released, even after the caller cancels or closes the client.
private actor PausedSpeechService: SpeechSessionStarter, SpeechSessionClient {
    private nonisolated let channel = AsyncStream<SpeechEvent>.makeStream()
    nonisolated var events: AsyncStream<SpeechEvent> { channel.stream }
    private var blocked: CheckedContinuation<Void, Error>?
    private var sent: [Data] = []
    private(set) var finalizations: [[Data]] = []
    var isSending: Bool { blocked != nil }

    func start(_ request: SpeechSessionRequest, handshakeTimeout: Duration) async throws -> any SpeechSessionClient { self }
    func send(pcm: Data) async throws {
        if sent.isEmpty {
            try await withCheckedThrowingContinuation { blocked = $0 }
        }
        sent.append(pcm)
    }

    func resume(failing: Bool = false) {
        if failing { blocked?.resume(throwing: SpeechSessionStartError.connectionLost) }
        else { blocked?.resume() }
        blocked = nil
    }

    nonisolated func emit(_ event: SpeechEvent) { channel.continuation.yield(event) }
    func finalize() async throws { finalizations.append(sent) }
    func replaceSceneContext(with context: SceneContextPayload) async throws {}
    func sendASRContext(lines: [String]) async throws {}
    func close() async { channel.continuation.finish() }
    func serverSessionID() async -> String? { nil }
}
