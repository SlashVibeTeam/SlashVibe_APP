import Combine
import Foundation
import Testing
@testable import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
@testable import SlashVibeInfrastructure

@Suite(.serialized)
@MainActor
struct VoiceSettlementTests {
    @Test(.bug(id: "voice-shortcut-toggle-out-of-sync", "A shortcut pressed during settlement consumed the first press after it"),
          arguments: [PhysicalControlSourceKind.globalShortcut, .globalRightCommandKey])
    func firstShortcutAfterSettlementStartsTheNextRecording(source: PhysicalControlSourceKind) async throws {
        let audio = StopWitness()
        let speech = TwoTakes()
        let publisher = MockTranscriptPublisher()
        let voice = coordinator(MockPhysicalControlEventSource(), audio, speech, publisher)
        let key = PhysicalControlEvent(source: source, kind: .toggleDictation)
        voice.start()
        await voice.control.routePhysicalInput(key)
        try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        await voice.control.routePhysicalInput(key)
        try #require(await eventuallyHolds { speech.first.finalizeCallCount == 1 })
        await voice.control.routePhysicalInput(key)
        speech.first.emit(.final(text: "first", secondPass: nil))
        speech.first.emit(.closed)
        try #require(await eventuallyHolds { await voice.snapshot.state == .idle })
        #expect(audio.startCallCount == 1)
        #expect(speech.first.finalizeCallCount == 1)

        await voice.control.routePhysicalInput(key)
        try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        await voice.control.routePhysicalInput(key)
        try #require(await eventuallyHolds { speech.second.finalizeCallCount == 1 })
        speech.second.emit(.final(text: "second", secondPass: nil))
        speech.second.emit(.closed)
        try #require(await eventuallyHolds { await voice.snapshot.state == .idle })
        #expect(await publisher.snapshot() == ["first", "second"])
        #expect(audio.startCallCount == 2)
        #expect(audio.stopCallCount == 2)
    }

    @Test
    func aDifferentShortcutCannotStopTheOwnerAndOverlayCancellationLeavesBothReady() async throws {
        let audio = StopWitness()
        let speech = TwoTakes()
        let voice = coordinator(MockPhysicalControlEventSource(), audio, speech, MockTranscriptPublisher())
        let shortcut = PhysicalControlEvent(source: .globalShortcut, kind: .toggleDictation)
        let command = PhysicalControlEvent(source: .globalRightCommandKey, kind: .toggleDictation)
        voice.start()
        voice.routePhysicalControlEvent(shortcut)
        try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        voice.routePhysicalControlEvent(command)
        voice.cancelCaptureFromOverlay()
        await voice.cancelCaptureAndWait()
        #expect(speech.first.finalizeCallCount == 0)
        voice.routePhysicalControlEvent(shortcut)
        try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        voice.routePhysicalControlEvent(command)
        voice.routePhysicalControlEvent(shortcut)
        try #require(await eventuallyHolds { speech.second.finalizeCallCount == 1 })
        #expect(audio.startCallCount == 2)
        await voice.cancelCaptureAndWait()
    }

    @Test(.bug(id: "voice-next-take-waits-for-ui", "A completed take could consume the next press while its presentation was queued"))
    func nextPressOpensTheMicrophoneWhilePresentationIsBusy() async throws {
        let controls = MockPhysicalControlEventSource()
        let audio = StopWitness()
        let speech = TwoTakes()
        let publisher = MockTranscriptPublisher()
        let voice = coordinator(controls, audio, speech, publisher)
        var completions: [String] = []
        let observation = voice.completionPublisher.sink { completions.append($0.result?.polished ?? "") }
        defer { observation.cancel() }
        voice.start()
        voice.routePhysicalControlEvent(.init(source: .globalShortcut, kind: .pushToTalkPressed))
        let first = try #require(voice.control.active?.id)
        try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        try #require(audio.startedWhilePresentationWasBusy())
        voice.endCapture(id: first)
        try #require(await eventuallyHolds { speech.first.finalizeCallCount == 1 })
        #expect(throws: VoiceCaptureStartError.busy) {
            try voice.control.begin(source: .globalShortcut, delivery: .focusedInput) { _ in }
        }

        speech.first.emit(.final(text: "one", secondPass: nil))
        speech.first.emit(.closed)
        let next = Task.detached {
            guard await eventuallyHolds("first take released", timeout: .seconds(2), {
                voice.control.active == nil
            }) else { return }
            controls.send(PhysicalControlEvent(source: .globalShortcut, kind: .pushToTalkPressed))
        }
        let reopened = audio.startedWhilePresentationWasBusy()
        #expect(completions.isEmpty)
        await next.value
        try #require(reopened)
        try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        #expect(completions == ["one"])
        voice.cancelCapture(id: first)
        controls.send(PhysicalControlEvent(source: .globalShortcut, kind: .pushToTalkReleased))
        try #require(await eventuallyHolds { speech.second.finalizeCallCount == 1 })
        speech.second.emit(.final(text: "two", secondPass: nil))
        speech.second.emit(.closed)
        try #require(await eventuallyHolds { await voice.snapshot.state == .idle })
        #expect(completions == ["one", "two"])
        #expect(await publisher.snapshot() == ["one", "two"])
        #expect(audio.startCallCount == 2)
        #expect(audio.stopCallCount == 2)
    }

    @Test(.bug(id: "voice-history-waits-for-ui", "An interrupted recording could be unavailable to history until the UI caught up"))
    func interruptedAudioIsRecoverableWhilePresentationIsBusy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try AppSQLiteDatabase(databaseURL: root.appendingPathComponent("records.sqlite"))
        let store = SQLiteDictationRecordStore(database: database, audioDirectoryURL: root)
        let history = DictationHistoryCoordinator(store: store)
        let audio = StopWitness()
        let speech = TwoTakes()
        let publisher = MockTranscriptPublisher()
        let voice = coordinator(MockPhysicalControlEventSource(), audio, speech, publisher,
                                recorder: WAVDictationAudioRecorder(directoryURL: root), history: history)
        voice.start()
        voice.routePhysicalControlEvent(.init(source: .globalShortcut, kind: .pushToTalkPressed))
        let first = try #require(voice.control.active?.id)
        try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        let pcm = Data(repeating: 0x31, count: 3_200)
        audio.emit(AudioChunk(data: pcm, format: .deepgramLinear16, sequenceNumber: 0))
        try #require(await eventuallyHolds { speech.first.sentPCM == [pcm] })

        voice.control.send(.interrupt, id: first)
        let recovered = DispatchSemaphore(value: 0)
        let lookup = Task.detached {
            if await eventuallyHolds("interrupted take in SQLite", timeout: .seconds(2), {
                guard let record = try? await store.latestRecords().first,
                      await history.hasSavedRecording(record),
                      let name = record.audioFileName, let url = await store.audioFileURL(forFileName: name),
                      let wav = try? Data(contentsOf: url) else { return false }
                return wav.dropFirst(DictationAudioFile.wavHeaderByteCount) == pcm
            }) { recovered.signal() }
        }
        func canReadBeforeResuming() -> Bool { recovered.wait(timeout: .now() + 1) == .success }
        let available = canReadBeforeResuming()
        await lookup.value
        #expect(available)
        try #require(await eventuallyHolds { await voice.snapshot.state == .failed })
        #expect(history.snapshot.records.count == 1)
        #expect(try await store.latestRecords().count == 1)
        #expect(await publisher.snapshot().isEmpty)
        await voice.cancelCaptureAndWait()
    }

    @Test
    func ownerCanCancelAndReopenBeforePresentationHandlesEitherTake() async throws {
        let audio = StopWitness()
        let voice = coordinator(MockPhysicalControlEventSource(), audio, TwoTakes(), MockTranscriptPublisher())
        let control = voice.control
        var presented: [VoiceSessionCompletion.Kind] = []
        let observation = voice.completionPublisher.sink { presented.append($0.kind) }
        defer { observation.cancel() }
        voice.start()
        let cancelled = DispatchSemaphore(value: 0)
        func settled() -> Bool { cancelled.wait(timeout: .now() + 2) == .success }
        let first = try control.begin(source: .globalShortcut, delivery: .focusedInput) { completion in
            #expect(completion.kind == .cancelled)
            #expect(!voice.isBusyForDeviceMaintenance)
            cancelled.signal()
        }
        try #require(audio.startedWhilePresentationWasBusy())
        control.send(.cancel, id: first)
        try #require(settled())
        let second = try control.begin(source: .screen, delivery: .screenOther) { completion in
            #expect(completion.kind == .cancelled)
            cancelled.signal()
        }
        control.send(.end, id: first)
        control.send(.cancel, id: first)
        try #require(audio.startedWhilePresentationWasBusy())
        #expect(voice.isBusyForDeviceMaintenance)
        control.send(.cancel, id: second)
        try #require(settled())
        #expect(presented.isEmpty)
        await voice.cancelCaptureAndWait()
        #expect(presented == [.cancelled])
        #expect(audio.startCallCount == 2)
    }

    enum PracticeExit: CaseIterable { case reserved, recording, stopped }

    @Test(arguments: PracticeExit.allCases)
    func leavingPracticeWaitsForItsOwnCancellationBeforeTheNextDictation(_ exit: PracticeExit) async throws {
        let audio = StopWitness()
        let voice = coordinator(MockPhysicalControlEventSource(), audio, TwoTakes(), MockTranscriptPublisher())
        var outcomes: [VoiceSessionCompletion.Kind] = []
        var ordinary = 0
        let observation = voice.completionPublisher.sink { _ in ordinary += 1 }
        defer { observation.cancel() }
        voice.start()
        let device = ScreenVoiceInputCoordinator(capture: voice, voiceState: voice)
        let capture = device.reserveInput(delivery: .tutorialPreview) { _, _, completion in
            outcomes.append(completion.kind)
        }
        voice.scheduleStart(id: try #require(capture))
        if exit != .reserved {
            try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        }
        if exit == .stopped {
            voice.cancelCaptureFromOverlay()
            try #require(audio.stoppedWhilePresentationWasBusy())
            #expect(outcomes.isEmpty)
        }
        await voice.cancelCaptureAndWait()
        #expect(!voice.isBusyForDeviceMaintenance)
        #expect(audio.startCallCount == (exit == .reserved ? 0 : 1))
        #expect(outcomes == [.cancelled])
        #expect(ordinary == 0)
        voice.routeScreenInput(.pushToTalkPressed, target: .focusedInput, from: device)
        try #require(device.activeCaptureID != nil)
        try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        await voice.cancelCaptureAndWait()
        #expect(ordinary == 1)
        #expect(outcomes == [.cancelled])
    }

    private func coordinator(
        _ controls: MockPhysicalControlEventSource, _ audio: StopWitness, _ speech: TwoTakes,
        _ publisher: MockTranscriptPublisher, recorder: WAVDictationAudioRecorder? = nil,
        history: DictationHistoryCoordinator? = nil
    ) -> VoiceSessionCoordinator {
        VoiceSessionCoordinator(
            physicalControlSource: controls, audioInputSource: audio, speechSessionStarter: speech,
            capabilitiesProvider: MockCapabilitiesProvider(capabilities: TestFixtures.speechCapabilities()),
            transcriptPublisher: publisher,
            settingsProvider: { VoiceInputSettings(polishEnabled: true, language: nil, sampleRate: 16_000) },
            sceneClassifier: DefaultSceneClassifier(rulesProvider: FixedSceneRulesProvider()),
            usageStatsStore: TestUsageStatsStore(), audioRecorder: recorder, historyRecorder: history,
            sleepClock: ManualSleepClock(), minimumRecordingDuration: .zero
        )
    }
}

private actor TwoTakes: SpeechSessionStarter {
    let first = MockSpeechSessionClient()
    let second = MockSpeechSessionClient()
    private var started = false

    func start(_ request: SpeechSessionRequest, handshakeTimeout: Duration) async throws -> any SpeechSessionClient {
        defer { started = true }
        return started ? second : first
    }
}
