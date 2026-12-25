import Combine
import Foundation
import os
import Testing
@testable import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure

@Suite("VoiceSessionCoordinator", .serialized)
@MainActor
struct VoiceSessionCoordinatorTests {
    // MARK: - PTT main path

    @Test
    func pushToTalkPressReleaseDeliversTranscript() async throws {
        let physicalControls = MockPhysicalControlEventSource()
        let audio = MockAudioInputSource()
        let starter = MockSpeechSessionStarter()
        let publisher = MockTranscriptPublisher()
        let usageStats = TestUsageStatsStore()

        let coordinator = makeTestVoiceCoordinator(
            physicalControlSource: physicalControls,
            audioInputSource: audio,
            starter: starter,
            publisher: publisher,
            usageStats: usageStats,
            minimumRecordingDuration: .zero
        )
        coordinator.start()

        physicalControls.send(PhysicalControlEvent(source: .onScreenButton, kind: .pushToTalkPressed))
        try await eventually { coordinator.snapshot.state == .recording }

        physicalControls.send(PhysicalControlEvent(source: .onScreenButton, kind: .pushToTalkReleased))
        try #require(await eventuallyHolds { starter.client.finalizeCallCount == 1 })
        #expect(coordinator.snapshot.state == .finalizing)

        starter.client.emit(.final(text: "hello world", secondPass: nil))
        starter.client.emit(.closed)
        try await eventually { coordinator.snapshot.state == .idle }

        let published = await publisher.snapshot()
        #expect(published == ["hello world"])
        #expect(coordinator.snapshot.userMessage?.key == "voice.outcome.pasted")
        let stats = await usageStats.voiceSessions
        #expect(stats.count == 1)
        #expect(stats.first?.wordCount == 2)
    }

    @Test
    func repeatedPressWhileRecordingDoesNotStartSecondSession() async throws {
        let physicalControls = MockPhysicalControlEventSource()
        let starter = MockSpeechSessionStarter()
        let coordinator = makeTestVoiceCoordinator(
            physicalControlSource: physicalControls,
            audioInputSource: MockAudioInputSource(),
            starter: starter
        )
        coordinator.start()

        physicalControls.send(PhysicalControlEvent(source: .onScreenButton, kind: .pushToTalkPressed))
        try await eventually { coordinator.snapshot.state == .recording }

        // macOS source repeated press: debounce, do not open a new session
        physicalControls.send(PhysicalControlEvent(source: .onScreenButton, kind: .pushToTalkPressed))
        try await Task.sleep(for: .milliseconds(50))

        #expect(starter.startRequests.count == 1)
        #expect(coordinator.snapshot.state == .recording)
    }

    @Test(.bug(id: "voice-pending-press-dismiss", "Cancelling a queued microphone start sent Stop to the focused app and left the recording open"))
    func dismissBeforeStartupCancelsOnlyThePendingRecording() async throws {
        let audio = MockAudioInputSource()
        let stop = MockReturnKeyPressCounter()
        let coordinator = makeTestVoiceCoordinator(audioInputSource: audio, stopSessionHandler: { stop.press() })
        coordinator.start()
        var completions: [VoiceSessionCompletion.Kind] = []
        let subscription = coordinator.completionPublisher.sink { completions.append($0.kind) }
        defer { subscription.cancel() }
        coordinator.routePhysicalControlEvent(.init(source: .globalShortcut, kind: .pushToTalkPressed))
        coordinator.routePhysicalControlEvent(.init(source: .globalShortcut, kind: .dismissSelected))
        // The microphone is released before its completion reaches the UI queue.
        try await eventually { !completions.isEmpty }
        #expect(!coordinator.isBusyForDeviceMaintenance)
        #expect(completions == [.cancelled])
        #expect(stop.snapshot() == 0)
        #expect(audio.startCallCount == 0)
    }

    @Test
    func queuedScreenAnswerSurvivesAnExpiredReleaseAndReturnsOnlyToItsOwner() async throws {
        let audio = MockAudioInputSource()
        let starter = MockSpeechSessionStarter()
        let publisher = MockTranscriptPublisher()
        let usage = TestUsageStatsStore()
        let recorder = MockDictationAudioRecorder()
        let coordinator = VoiceSessionCoordinator(
            physicalControlSource: MockPhysicalControlEventSource(), audioInputSource: audio,
            speechSessionStarter: starter,
            capabilitiesProvider: MockCapabilitiesProvider(capabilities: TestFixtures.speechCapabilities()),
            transcriptPublisher: publisher,
            settingsProvider: { VoiceInputSettings(polishEnabled: true, language: nil, sampleRate: 16_000) },
            sceneClassifier: DefaultSceneClassifier(rulesProvider: FixedSceneRulesProvider()),
            usageStatsStore: usage, audioRecorder: recorder, sleepClock: ManualSleepClock(),
            minimumRecordingDuration: .zero
        )
        coordinator.start()
        let device = ScreenVoiceInputCoordinator(capture: coordinator, voiceState: coordinator)
        var publicCompletions: [VoiceSessionCompletion] = []
        let subscription = coordinator.completionPublisher.sink { publicCompletions.append($0) }
        defer { subscription.cancel() }
        coordinator.routeScreenInput(.pushToTalkPressed, target: .focusedInput, from: device)
        let first = try #require(device.activeCaptureID)
        coordinator.cancelCapture(id: first)
        await coordinator.cancelCaptureAndWait()
        #expect(publicCompletions.map(\.kind) == [.cancelled])
        #expect(audio.startCallCount == 0)
        publicCompletions.removeAll()

        let replies = OSAllocatedUnfairLock(initialState: [VoiceSessionCompletion]())
        let start = try device.beginScreenOtherDictation { completion in
            replies.withLock { $0.append(completion) }
        }
        guard case .started(let second) = start else {
            Issue.record("Expected a new Other answer")
            return
        }
        coordinator.cancelCapture(id: first)
        coordinator.endCapture(id: first)
        coordinator.control.send(.release, id: second)
        try #require(await eventuallyHolds { await coordinator.snapshot.state == .recording })
        try #require(await eventuallyHolds { await coordinator.snapshot.pushToTalkMode == .tap })
        #expect(starter.startRequests.count == 1)
        #expect(starter.startRequests.first?.polish == nil)
        coordinator.control.send(.press, id: second)
        try #require(await eventuallyHolds { starter.client.finalizeCallCount == 1 })
        starter.client.emit(.final(text: "my answer", secondPass: nil))
        starter.client.emit(.closed)
        try #require(await eventuallyHolds { !coordinator.isBusyForDeviceMaintenance })
        try #require(await eventuallyHolds { replies.withLock { !$0.isEmpty } })
        let replySnapshot = replies.withLock { $0 }
        #expect(replySnapshot.count == 1)
        #expect(replySnapshot.first?.result?.original == "my answer")
        #expect(replySnapshot.first?.audio == nil)
        #expect(publicCompletions.isEmpty)
        #expect(await publisher.snapshot().isEmpty)
        #expect(await usage.voiceSessions.isEmpty)
        #expect(recorder.lastSession == nil)
    }

    // MARK: - Cancel / undo

    @Test
    func dismissSelectedCancelsActiveSession() async throws {
        let physicalControls = MockPhysicalControlEventSource()
        let starter = MockSpeechSessionStarter()
        let publisher = MockTranscriptPublisher()
        let coordinator = makeTestVoiceCoordinator(
            physicalControlSource: physicalControls,
            audioInputSource: MockAudioInputSource(),
            starter: starter,
            publisher: publisher
        )
        coordinator.start()

        physicalControls.send(PhysicalControlEvent(source: .screen, kind: .pushToTalkPressed))
        try await eventually { coordinator.snapshot.state == .recording }

        physicalControls.send(PhysicalControlEvent(source: .screen, kind: .dismissSelected))
        try await eventually { coordinator.snapshot.state == .idle }

        let published = await publisher.snapshot()
        #expect(published.isEmpty)
    }

    // MARK: - Window switch / Return / interception

    @Test
    func switchBoardEventsTriggerWindowSwitching() async throws {
        let physicalControls = MockPhysicalControlEventSource()
        let windowSwitcher = MockWindowSwitcher()
        let coordinator = makeTestVoiceCoordinator(
            physicalControlSource: physicalControls,
            windowSwitcher: windowSwitcher
        )
        coordinator.start()

        physicalControls.send(PhysicalControlEvent(source: .keyboardRotaryTest, kind: .rotaryClockwise))
        physicalControls.send(PhysicalControlEvent(source: .keyboardRotaryTest, kind: .rotaryCounterClockwise))
        try await Task.sleep(for: .milliseconds(50))

        let directions = await windowSwitcher.snapshot()
        #expect(directions == [.next, .previous])
    }

    @Test
    func pressPrimaryTriggersReturnKeyHandler() async throws {
        let physicalControls = MockPhysicalControlEventSource()
        let returnCounter = MockReturnKeyPressCounter()
        let coordinator = makeTestVoiceCoordinator(
            physicalControlSource: physicalControls,
            returnKeyHandler: { returnCounter.press() }
        )
        coordinator.start()

        physicalControls.send(PhysicalControlEvent(source: .keyboardRotaryTest, kind: .pressPrimary))
        try await Task.sleep(for: .milliseconds(30))

        #expect(returnCounter.snapshot() == 1)
    }

    @Test
    func pressSecondaryFinalizesActiveScreenSession() async throws {
        let physicalControls = MockPhysicalControlEventSource()
        let starter = MockSpeechSessionStarter()
        let coordinator = makeTestVoiceCoordinator(
            physicalControlSource: physicalControls,
            starter: starter,
            minimumRecordingDuration: .zero
        )
        coordinator.start()

        physicalControls.send(PhysicalControlEvent(source: .screen, kind: .pushToTalkPressed))
        try await eventually { coordinator.snapshot.state == .recording }

        physicalControls.send(PhysicalControlEvent(source: .screen, kind: .pressSecondary))

        try #require(await eventuallyHolds { starter.client.finalizeCallCount == 1 })
        #expect(coordinator.snapshot.state == .finalizing)
    }

    @Test
    func receivedMacShortcutControlsItsMicrophoneWhilePresentationIsBusy() async throws {
        let controls = MockPhysicalControlEventSource()
        let audio = StopWitness()
        let switcher = MockWindowSwitcher()
        let voice = makeTestVoiceCoordinator(physicalControlSource: controls, audioInputSource: audio,
                                             windowSwitcher: switcher)
        voice.start()
        controls.send(.init(source: .globalShortcut, kind: .toggleDictation))
        #expect(audio.startedWhilePresentationWasBusy())
        try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        controls.send(.init(source: .keyboardRotaryTest, kind: .rotaryClockwise))
        controls.send(.init(source: .globalRightCommandKey, kind: .toggleDictation))
        controls.send(.init(source: .globalShortcut, kind: .toggleDictation))
        #expect(audio.stoppedWhilePresentationWasBusy())
        try #require(await eventuallyHolds { await voice.snapshot.state == .finalizing })
        #expect(audio.stopCallCount == 1)
        try #require(await eventuallyHolds { await switcher.snapshot() == [.next] })
        await voice.cancelCaptureAndWait()
    }

    @Test
    func aFinishRequestStopsTheActiveMicrophoneBeforeTheNextRedraw() async throws {
        let controls = MockPhysicalControlEventSource()
        let audio = StopWitness()
        let voice = makeTestVoiceCoordinator(physicalControlSource: controls, audioInputSource: audio)
        voice.start()
        controls.send(.init(source: .globalShortcut, kind: .toggleDictation))
        try #require(audio.startedWhilePresentationWasBusy())
        let finish = Task.detached { voice.finalizeCaptureFromOverlay() }
        #expect(audio.stoppedWhilePresentationWasBusy())
        await finish.value
        #expect(audio.stopCallCount == 1)
        await voice.cancelCaptureAndWait()
    }

    @Test
    func updateIsRefusedDuringCaptureEvenBeforeTheRecordingUIResponds() async throws {
        let controls = MockPhysicalControlEventSource()
        let audio = StopWitness()
        let voice = makeTestVoiceCoordinator(physicalControlSource: controls, audioInputSource: audio)
        let updates = UpdateActivityRegistry { voice.isBusyForDeviceMaintenance }
        voice.start()
        controls.send(.init(source: .globalShortcut, kind: .toggleDictation))
        try #require(audio.startedWhilePresentationWasBusy())
        let done = DispatchSemaphore(value: 0)
        let check = Task.detached {
            defer { done.signal() }
            try await updates.begin(.deviceFirmware)
        }
        #expect(answeredBeforeRedraw(done))
        await #expect(throws: UpdateActivityConflictError.voiceBusy) { try await check.value }
        await voice.cancelCaptureAndWait()
        try await updates.begin(.deviceFirmware)
        await updates.end(.deviceFirmware)
    }

    private func answeredBeforeRedraw(_ signal: DispatchSemaphore) -> Bool {
        signal.wait(timeout: .now() + 2) == .success
    }

    @Test
    func tutorialCanConsumeBothEdgesBeforeTheMicrophoneOpens() async throws {
        let controls = MockPhysicalControlEventSource()
        let audio = MockAudioInputSource()
        let voice = makeTestVoiceCoordinator(physicalControlSource: controls, audioInputSource: audio)
        let counter = MockReturnKeyPressCounter()
        voice.setPhysicalControlEventInterceptor { _ in counter.press(); return true }
        voice.start()
        controls.send(.init(source: .globalShortcut, kind: .pushToTalkPressed))
        controls.send(.init(source: .globalShortcut, kind: .pushToTalkReleased))
        try #require(await eventuallyHolds { counter.snapshot() == 2 })
        #expect(audio.startCallCount == 0)
    }

    // MARK: - Gate start/stop

    @Test
    func disposingTheOwnerEndsTheResidentListenersEvenWhenInputStaysOpen() async throws {
        let controls = MockPhysicalControlEventSource()
        let counter = MockReturnKeyPressCounter()
        weak var released: VoiceSessionCoordinator?
        do {
            let owner = makeTestVoiceCoordinator(physicalControlSource: controls, returnKeyHandler: { counter.press() })
            released = owner
            owner.start()
            controls.send(PhysicalControlEvent(source: .onScreenButton, kind: .pressPrimary))
            try await eventually { counter.snapshot() == 1 }
            owner.stop()
        }
        #expect(released == nil)
    }

    /// Regression: stop() cancelling the consumer task makes the underlying AsyncStream terminate permanently (guided trial dictation endVoicePreview →
    /// after formal activation the hotkey stops working, and after logout/login all physical-control events stop working). Start/stop may only touch the routing gate.
    @Test
    func restartAfterStopStillRoutesPhysicalControlEvents() async throws {
        let physicalControls = MockPhysicalControlEventSource()
        let returnCounter = MockReturnKeyPressCounter()
        let coordinator = makeTestVoiceCoordinator(
            physicalControlSource: physicalControls,
            returnKeyHandler: { returnCounter.press() }
        )
        coordinator.start()
        physicalControls.send(PhysicalControlEvent(source: .onScreenButton, kind: .pressPrimary))
        try await eventually { returnCounter.snapshot() == 1 }

        // Gate disabled: events are no longer routed
        coordinator.stop()
        physicalControls.send(PhysicalControlEvent(source: .onScreenButton, kind: .pressPrimary))
        try await Task.sleep(for: .milliseconds(50))
        #expect(returnCounter.snapshot() == 1)

        // Re-activated: events resume routing (when routing is not restored, all later events are lost)
        coordinator.start()
        physicalControls.send(PhysicalControlEvent(source: .onScreenButton, kind: .pressPrimary))
        try await eventually { returnCounter.snapshot() == 2 }
    }

}

@MainActor
private func eventually(
    timeout: TimeInterval = 2,
    pollInterval: TimeInterval = 0.01,
    condition: @escaping () -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() {
            return
        }
        try await Task.sleep(for: .seconds(pollInterval))
    }
    Issue.record("Condition not met before timeout")
}
