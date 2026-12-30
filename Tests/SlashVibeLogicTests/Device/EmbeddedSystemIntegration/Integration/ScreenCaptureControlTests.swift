import Combine
import Foundation
import os
import Testing
@testable import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceClient
import SlashVibeDeviceProtocols

@MainActor
@Suite(.serialized)
struct ScreenCaptureControlTests {
    private let binding = EndpointBindingGeneration(rawValue: 3)
    private var ready: ScreenConnectionState {
        .init(phase: .ready, deviceInfo: ScreenDeviceInfo(
            deviceID: "SlashVibe-P4", firmwareVersion: "1.2.3", protocolVersion: 4,
            screenWidth: 480, screenHeight: 360, transportKind: .cdc,
            supportsInputReturn: true, supportsSemanticInteraction: true
        ), bindingGeneration: binding)
    }

    enum Finish: CaseIterable, Sendable {
        case heldRelease, tapAgain, tapInvalidated, cancel, invalidated, disconnected, rebound, freshBaseline, routingStopped, taskDetail
    }

    @Test(.bug(id: "voice-screen-release-ui-stall", "A busy UI kept a held Screen microphone open after release"), arguments: Finish.allCases)
    func screenControlStopsTheMicrophoneBeforePresentationResumes(_ finish: Finish) async throws {
        let harness = DeviceRuntimeIPCContractHarness()
        defer { harness.cleanup() }
        try await harness.start()
        let client = DeviceRuntimeIPCClient()
        try await client.connect(socketPath: harness.socketPath)
        let audio = StopWitness()
        let clock = ManualSleepClock()
        let voice = makeTestVoiceCoordinator(audioInputSource: audio, sleepClock: clock)
        voice.start()
        let device = ScreenVoiceInputCoordinator(capture: voice, voiceState: voice)
        let publisher = EndpointProjectionPublisherDouble()
        let screen = ScreenCoordinator(
            voiceCoordinator: device, transport: client.runtime,
            projectionPublisher: publisher, endpointStore: DeviceEndpointStore(),
            voiceInputHandler: { voice.routeScreenInput($0, target: $1, from: device) },
            deviceVoice: device,
            keymap: {
                var map = Keymap()
                map.set(.builtin(.windowNext), for: .single(.key2, .double), app: "com.example.editor")
                return map
            },
            frontmostApplication: { "com.example.editor" }
        )
        await screen.start()
        try #require(await eventuallyHolds { harness.runtime.startCount > 0 })
        harness.runtime.emit(ready)
        try #require(await eventuallyHolds { screen.snapshot.connectionState.phase == .ready })
        if finish == .heldRelease {
            try #require(await eventuallyHolds { publisher.lastSnapshot != nil })
        }
        if finish == .freshBaseline {
            harness.runtime.emit(.init(event: .inputStateInvalidated, bindingGeneration: binding))
        }
        harness.runtime.emit(.init(event: .physicalInput(.init(
            kind: .key1Down, sequence: 1, sampleMilliseconds: 0,
            target: finish == .taskDetail ? .init(taskID: 42, snapshotNumber: 1) : nil)), bindingGeneration: binding))
        #expect(audio.startedWhilePresentationWasBusy())
        #expect(device.voiceActivity != .idle)
        if finish == .heldRelease {
            #expect(publisher.sentRecordingWhilePresentationWasBusy())
        }
        #expect(voice.snapshot.state == .idle)
        if finish == .routingStopped {
            voice.stop()
        } else {
            try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
            try #require(await eventuallyHolds { await clock.requestedDurations.contains(.milliseconds(400)) })
            func send(_ kind: ScreenPhysicalInputKind, _ sequence: UInt8) {
                harness.runtime.emit(.init(event: .physicalInput(.init(
                    kind: kind, sequence: sequence, sampleMilliseconds: UInt32(sequence) * 100)), bindingGeneration: binding))
            }
            if finish == .tapAgain || finish == .tapInvalidated {
                send(.key1Up, 2)
                try #require(await eventuallyHolds { await voice.snapshot.pushToTalkMode == .tap })
            } else {
                await clock.advance(duration: .milliseconds(400))
                try #require(await eventuallyHolds { await voice.snapshot.pushToTalkMode == .hold })
            }

            switch finish {
            case .routingStopped: Issue.record("Routing already stopped")
            case .heldRelease, .freshBaseline, .taskDetail:
                harness.runtime.emit(.init(phase: .disconnected, bindingGeneration: .init(rawValue: 2)))
                harness.runtime.emit(.init(event: .inputStateInvalidated, bindingGeneration: .init(rawValue: 2)))
                send(.key1Up, 6)
            case .tapAgain: send(.key1Down, 6)
            case .cancel:
                send(.key3Down, 6)
                send(.key3Up, 7)
            case .invalidated, .tapInvalidated:
                harness.runtime.emit(.init(event: .inputStateInvalidated, bindingGeneration: binding))
            case .disconnected:
                harness.runtime.emit(ready)
                harness.runtime.emit(.init(phase: .disconnected, bindingGeneration: binding))
            case .rebound: harness.runtime.emit(.init(phase: .connecting, bindingGeneration: .init(rawValue: 4)))
            }
        }
        #expect(audio.stoppedWhilePresentationWasBusy())
        let expected: VoiceSessionState = switch finish {
        case .heldRelease, .tapAgain, .freshBaseline, .taskDetail: .finalizing
        case .cancel, .routingStopped: .idle
        case .invalidated, .tapInvalidated, .disconnected, .rebound: .failed
        }
        try #require(await eventuallyHolds { await voice.snapshot.state == expected && (expected != .idle || device.activeCaptureID == nil) })
        #expect(audio.stopCallCount == 1)
        await voice.cancelCaptureAndWait()
        await screen.stop()
        await client.shutdown()
        await harness.server.stop()
        await clock.advanceAll()
    }

    @Test
    func aResolvedCancelBeforePracticeAdmissionNeverOpensTheMicrophone() {
        let voice = makeTestVoiceCoordinator()
        voice.start()
        let device = ScreenVoiceInputCoordinator(capture: voice, voiceState: voice)
        let press = ScreenVoiceInputCoordinator.Press(
            voice: device, down: .init(kind: .key1Down, sequence: 1, sampleMilliseconds: 1), mappedMode: nil)
        press.cancel()
        press.release(at: 200)
        _ = press.admit(while: { true }) { device.reserveInput(delivery: .tutorialPreview, press: press) }
        #expect(device.activeCaptureID == nil)
        voice.stop()
    }

    @Test(arguments: [true, false])
    func revokingAReservedPressReleasesTheMicrophoneWithoutOpeningIt(lostGrant: Bool) async throws {
        let audio = StopWitness()
        let voice = makeTestVoiceCoordinator(audioInputSource: audio)
        voice.start()
        let device = ScreenVoiceInputCoordinator(capture: voice, voiceState: voice)
        let press = ScreenVoiceInputCoordinator.Press(
            voice: device, down: .init(kind: .key1Down, sequence: 1, sampleMilliseconds: 1), mappedMode: nil)
        var outcomes: [VoiceSessionCompletion.Kind] = []
        let observation = voice.completionPublisher.sink { outcomes.append($0.kind) }
        defer { observation.cancel() }
        await Task { @VoiceCaptureActor in
            press.admitFocusedInput(while: {
                guard device.activeCaptureID != nil else { return true }
                if lostGrant { return false }
                press.cancel()
                return true
            })
        }.value
        try #require(await eventuallyHolds { !voice.isBusyForDeviceMaintenance })
        await voice.cancelCaptureAndWait()
        #expect(outcomes == [.cancelled])
        #expect(audio.startCallCount == 0)
        voice.routeScreenInput(.pushToTalkPressed, target: .focusedInput, from: device)
        try #require(device.activeCaptureID != nil)
        try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        await voice.cancelCaptureAndWait()
        #expect(audio.startCallCount == 1)
        #expect(outcomes == [.cancelled, .cancelled])
    }

    enum PracticeGesture: CaseIterable, Sendable {
        case queuedHold, boundaryHold, tap, repeatDuringAdmission, invalidated, lostFocus, refocused, exited, released, cancelled
    }

    @Test(.bug(id: "tutorial-screen-release-ui-stall", "An entire hold queued behind the practice editor could latch the microphone"),
          .bug(id: "tutorial-tap-order", "The second press overtook a queued release and the practice draft was lost"),
          arguments: PracticeGesture.allCases)
    func practiceUsesDeviceTimeEvenWhenPresentationIsBlocked(_ gesture: PracticeGesture) async throws {
        let transport = FakeRuntimePort()
        let audio = StopWitness()
        let clock = ManualSleepClock()
        let speech = MockSpeechSessionStarter()
        let voice = makeTestVoiceCoordinator(audioInputSource: audio, starter: speech, sleepClock: clock,
                                             minimumRecordingDuration: .zero)
        voice.start()
        let device = ScreenVoiceInputCoordinator(capture: voice, voiceState: voice)
        let publisher = EndpointProjectionPublisherDouble()
        let ingested = DispatchSemaphore(value: 0)
        let screen = ScreenCoordinator(
            voiceCoordinator: device, transport: transport, projectionPublisher: publisher,
            endpointStore: DeviceEndpointStore(),
            voiceInputHandler: { kind, _ in voice.routePhysicalControlEvent(.init(source: .screen, kind: kind)) },
            deviceVoice: device, txBatteryHandler: { _, _ in ingested.signal() }
        )
        try await start(screen, on: transport)
        let tutorial = DeviceTutorialCoordinator()
        tutorial.practiceTargetIsFocused = { true }
        tutorial.boardIsAcknowledged = { screen.practice.tutorialBoardAcknowledged }
        tutorial.setPracticeHandlers { screen.setTutorialBoard($0) }
        screen.practice.tutorial = tutorial
        voice.setPhysicalControlEventInterceptor { screen.practice.routePhysicalControlEventForTutorial($0) }
        tutorial.start()
        var saved = tutorial.snapshot
        saved.step = .voice
        tutorial.restore(saved)
        tutorial.setReady(true)
        try #require(await eventuallyHolds {
            if let board = publisher.lastEnvelope, board.snapshot.taskBoard != nil { publisher.commit(board) }
            return await screen.practice.tutorialBoardAcknowledged
        })
        func key(_ kind: ScreenPhysicalInputKind, _ sequence: UInt8, _ sample: UInt32) {
            transport.emit(.init(event: .physicalInput(.init(
                kind: kind, sequence: sequence, sampleMilliseconds: sample)), bindingGeneration: binding))
        }
        // Practice publishes its admission synchronously after reserving the microphone.
        // Let the reader process the second press before that publication returns.
        var admission: AnyCancellable?
        if gesture == .repeatDuringAdmission {
            admission = tutorial.$snapshot.dropFirst().filter { _ in device.activeCaptureID != nil }.prefix(1).sink { _ in
                key(.key1Down, 3, 1200)
                #expect(readerCaughtUp(transport, marker: ingested))
            }
        }
        defer { admission?.cancel() }
        key(.key1Down, 1, 100)
        if gesture == .released || gesture == .cancelled {
            try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
            #expect(voice.control.active?.delivery == .tutorialPreview)
        }
        if gesture == .invalidated {
            transport.emit(.init(event: .inputStateInvalidated, bindingGeneration: binding))
        } else if gesture == .cancelled {
            key(.key3Down, 2, 200)
            key(.key3Up, 3, 220)
        } else {
            key(.key1Up, 2, gesture == .boundaryHold ? 500 : gesture == .queuedHold || gesture == .released ? 900 : 499)
        }
        try #require(readerCaughtUp(transport, marker: ingested))
        if gesture == .lostFocus { tutorial.practiceTargetIsFocused = { false } }
        if gesture == .refocused { tutorial.practiceFocusLost() }
        if gesture == .exited {
            screen.practice.tutorial = nil
            screen.practice.tutorial = tutorial
        }
        if gesture == .tap {
            try #require(await eventuallyHolds { await voice.snapshot.pushToTalkMode == .tap })
            key(.key1Down, 3, 1200)
        }
        let tapped = gesture == .tap || gesture == .repeatDuringAdmission
        if gesture == .repeatDuringAdmission {
            try #require(await eventuallyHolds { speech.client.finalizeCallCount == 1 })
        }
        if gesture == .released || gesture == .cancelled || tapped {
            #expect(audio.stoppedWhilePresentationWasBusy())
            if gesture == .cancelled {
                try #require(await eventuallyHolds { await tutorial.evidence.cancelled })
            } else {
                try #require(await eventuallyHolds { speech.client.finalizeCallCount == 1 })
                speech.client.emit(.final(text: "practice", secondPass: nil))
                speech.client.emit(.closed)
                try #require(await eventuallyHolds {
                    await MainActor.run { tutorial.snapshot.failure || tutorial.snapshot.draft == "practice" }
                })
                #expect(tutorial.snapshot.draft == "practice")
                #expect(audio.startCallCount == 1)
                #expect(!tutorial.evidence.tapped && !tutorial.evidence.held)
                tutorial.presentedDraft("practice")
                #expect(tutorial.evidence.tapped == tapped)
                #expect(tutorial.evidence.held == (gesture == .released))
            }
        } else {
            await drainPresentation()
            #expect(device.activeCaptureID == nil)
            #expect(audio.startCallCount == 0)
        }
        await voice.cancelCaptureAndWait()
        tutorial.stop()
        screen.practice.tutorial = nil
        voice.setPhysicalControlEventInterceptor(nil)
        await screen.stop()
        await clock.advanceAll()
    }

    enum Destination: CaseIterable, Sendable {
        case unchanged, anotherApp, missingApp, newTranscript
    }

    @Test(.bug(id: "screen-queued-key-changed-target", "Queued Enter, cancel and undo reached a different app or a later transcript"),
          arguments: Destination.allCases)
    func queuedSystemKeysBelongToTheOriginalAppAndTake(_ destination: Destination) async throws {
        let transport = FakeRuntimePort()
        let foreground = OSAllocatedUnfairLock(initialState: pid_t?(42))
        let enter = MockReturnKeyPressCounter()
        let cancel = MockReturnKeyPressCounter()
        let undo = MockReturnKeyPressCounter()
        let voice = makeTestVoiceCoordinator(
            returnKeyHandler: { enter.press() },
            undoTextInputHandler: { undo.press() },
            stopSessionHandler: { cancel.press() }
        )
        voice.start()
        let device = ScreenVoiceInputCoordinator(
            capture: voice, voiceState: voice, foregroundPID: { foreground.withLock { $0 } })
        let processed = DispatchSemaphore(value: 0)
        let screen = ScreenCoordinator(
            voiceCoordinator: device, transport: transport,
            projectionPublisher: EndpointProjectionPublisherDouble(), endpointStore: DeviceEndpointStore(),
            voiceInputHandler: { voice.routeScreenInput($0, target: $1, from: device) },
            undoCurrentInputHandler: { voice.undoCurrentInput() },
            deviceVoice: device, txBatteryHandler: { _, _ in processed.signal() },
            keymap: {
                var map = Keymap()
                map.set(.builtin(.none), for: .single(.key3, .double), app: nil)
                map.set(.builtin(.undo), for: .single(.key1, .tap), app: nil)
                return map
            }
        )
        try await start(screen, on: transport)
        let keys: [ScreenPhysicalInputKind] = destination == .newTranscript
            ? [.key2Down, .key2Up] : [.key2Down, .key2Up, .key3Down, .key3Up, .key1Down, .key1Up]
        for (index, key) in keys.enumerated() {
            transport.emit(.init(event: .physicalInput(.init(
                kind: key, sequence: UInt8(index), sampleMilliseconds: UInt32(index) * 20)), bindingGeneration: binding))
        }
        try #require(readerCaughtUp(transport, marker: processed))
        switch destination {
        case .unchanged: break
        case .anotherApp: foreground.withLock { $0 = 43 }
        case .missingApp: foreground.withLock { $0 = nil }
        case .newTranscript:
            _ = try voice.control.reserve(source: .globalShortcut, delivery: .focusedInput)
            Task { @VoiceCaptureActor [control = voice.control] in
                control.captureRunnerDidComplete(.init(
                    kind: .delivered(result: .init(original: "new", polished: "new"), outcome: .pasted),
                    startedAt: Date(), sessionDuration: 1, audio: nil))
                processed.signal()
            }
            try #require(processedWhileBlocked(processed))
        }
        await drainPresentation()
        let expected = destination == .unchanged ? 1 : 0
        #expect(enter.snapshot() == expected)
        #expect(cancel.snapshot() == expected)
        #expect(undo.snapshot() == expected)
        if destination == .newTranscript {
            voice.routeScreenInput(.pressSecondary, target: .unresolvedDetail, from: device)
            #expect(enter.snapshot() == 1)
        }
        await screen.stop()
    }

    enum DelayedCancel: CaseIterable, Sendable { case defaultClick, mappedClick, mappedHold, switchedApp }

    @Test(.bug(id: "voice-cancel-crossed-takes", "A delayed mapped cancel stopped the next dictation"),
          arguments: DelayedCancel.allCases)
    func aDelayedCancelCannotStopANewTakeOrEscapeInAnotherApp(_ scenario: DelayedCancel) async throws {
        let transport = FakeRuntimePort()
        let escape = MockReturnKeyPressCounter()
        let discarded = MockReturnKeyPressCounter()
        let foreground = OSAllocatedUnfairLock(initialState: pid_t(42))
        let clock = ManualSleepClock()
        let voice = makeTestVoiceCoordinator(stopSessionHandler: { escape.press() })
        voice.start()
        let device = ScreenVoiceInputCoordinator(
            capture: voice, voiceState: voice, foregroundPID: { foreground.withLock { $0 } })
        let screen = ScreenCoordinator(
            voiceCoordinator: device, transport: transport,
            projectionPublisher: EndpointProjectionPublisherDouble(), endpointStore: DeviceEndpointStore(),
            voiceInputHandler: { voice.routeScreenInput($0, target: $1, from: device) },
            deviceVoice: device,
            logHandler: { message, _ in
                if message.contains("Discarded queued Screen key") { discarded.press() }
            },
            keymap: {
                var map = Keymap()
                if scenario == .mappedHold {
                    map.set(.builtin(.cancel), for: .single(.key3, .hold), app: nil)
                } else if scenario != .defaultClick {
                    map.set(.builtin(.windowNext), for: .single(.key3, .hold), app: nil)
                }
                return map
            },
            keymapClock: clock
        )
        try await start(screen, on: transport)
        func send(_ kind: ScreenPhysicalInputKind, _ sequence: UInt8) {
            transport.emit(.init(event: .physicalInput(.init(
                kind: kind, sequence: sequence, sampleMilliseconds: UInt32(sequence) * 20)), bindingGeneration: binding))
        }
        send(.key3Down, 1)
        if scenario != .mappedHold { send(.key3Up, 2) }
        let delay: Duration = switch scenario {
        case .defaultClick: .milliseconds(350)
        case .mappedClick, .switchedApp: .milliseconds(300)
        case .mappedHold: .milliseconds(400)
        }
        try #require(await eventuallyHolds { await clock.requestedDurations.contains(delay) })
        if scenario == .switchedApp {
            foreground.withLock { $0 = 43 }
        } else {
            // No intervening physical key tells the recognizer that a new take began.
            voice.routeScreenInput(.pushToTalkPressed, target: .focusedInput, from: device)
            try #require(device.activeCaptureID != nil)
            try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        }
        let original = device.activeCaptureID
        await clock.advance(duration: delay)
        // Wait for the decision itself so a check before the timer runs cannot pass.
        try #require(await eventuallyHolds { discarded.snapshot() == 1 })
        #expect(device.activeCaptureID == original)
        #expect(escape.snapshot() == 0)
        await voice.cancelCaptureAndWait()
        await screen.stop()
        await clock.advanceAll()
    }

    @Test
    func aFailedConnectionIsLoggedWithoutTheSerialDevicePath() async throws {
        let transport = FakeRuntimePort()
        let logs = LogCapture()
        let screen = ScreenCoordinator(
            voiceCoordinator: IdleVoiceState(), transport: transport,
            projectionPublisher: EndpointProjectionPublisherDouble(), endpointStore: DeviceEndpointStore(),
            logHandler: logs.handler)
        await screen.start()

        transport.emit(ScreenConnectionState(phase: .failed, reason: "Cannot open /dev/cu.usbmodemPRIVATE1"))

        try #require(await eventuallyHolds {
            logs.messages().contains { $0.contains("connection state changed phase=failed") }
        })
        #expect(!logs.messages().contains { $0.contains("PRIVATE") })
        await screen.stop()
    }

    enum Gesture: CaseIterable, Sendable {
        case mappedHold, queuedHold, queuedTap, admittedHold, queuedCancel, unrelatedRecording
    }

    enum FollowingPress: CaseIterable, Sendable { case stop, cancel, delayedCancel }

    @Test(.bug(id: "screen-other-press-order", "A second press could open foreground dictation or send Escape while Other was starting"),
          arguments: FollowingPress.allCases)
    func aKeyBehindOtherAdmissionControlsOnlyThatAnswer(_ key: FollowingPress) async throws {
        let cancel = key != .stop
        let transport = FakeRuntimePort()
        let publisher = EndpointProjectionPublisherDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let enter = MockReturnKeyPressCounter()
        let escape = MockReturnKeyPressCounter()
        let clock = ManualSleepClock()
        let voice = makeTestVoiceCoordinator(
            returnKeyHandler: { enter.press() }, stopSessionHandler: { escape.press() }, sleepClock: clock)
        voice.start()
        let device = ScreenVoiceInputCoordinator(capture: voice, voiceState: voice)
        let other = PausedOtherAdmission(device)
        defer { other.resume.signal() }
        let ingested = DispatchSemaphore(value: 0)
        let screen = ScreenCoordinator(
            voiceCoordinator: device, taskObservation: observation, transport: transport,
            projectionPublisher: publisher, endpointStore: DeviceEndpointStore(),
            voiceInputHandler: { voice.routeScreenInput($0, target: $1, from: device) },
            screenOtherDictation: other, deviceVoice: device, txBatteryHandler: { _, _ in ingested.signal() },
            keymap: {
                var map = Keymap()
                if key == .cancel { map.set(.builtin(.none), for: .single(.key3, .double), app: nil) }
                return map
            },
            keymapClock: clock
        )
        try await start(screen, on: transport)
        func send(_ input: ScreenInputEvent) {
            transport.emit(.init(event: .physicalInput(input), bindingGeneration: binding))
        }
        send(try await otherPress(on: screen, observation: observation, publisher: publisher))
        try #require(processedWhileBlocked(other.entered))
        send(.init(kind: .key1Up, sequence: 2, sampleMilliseconds: 60))
        send(.init(kind: .key2Down, sequence: 3, sampleMilliseconds: 70))
        send(.init(kind: .key2Up, sequence: 4, sampleMilliseconds: 90))
        send(.init(kind: cancel ? .key3Down : .key1Down, sequence: 5, sampleMilliseconds: 100))
        send(.init(kind: cancel ? .key3Up : .key1Up, sequence: 6, sampleMilliseconds: 160))
        try #require(readerCaughtUp(transport, marker: ingested))
        await drainPresentation()
        #expect(device.activeCaptureID == nil)
        #expect(enter.snapshot() == 0)
        #expect(escape.snapshot() == 0)
        other.resume.signal()
        try #require(processedWhileBlocked(other.started))
        if key == .delayedCancel {
            try #require(await eventuallyHolds { await clock.requestedDurations.contains(.milliseconds(350)) })
            await clock.advance(duration: .milliseconds(350))
        }
        if cancel {
            try #require(await eventuallyHolds { device.activeCaptureID == nil })
        } else {
            try #require(await eventuallyHolds { await voice.snapshot.state == .finalizing })
        }
        await voice.cancelCaptureAndWait()
        await screen.stop()
        await clock.advanceAll()
    }

    @Test(.bug(id: "voice-delayed-press", "A delayed Screen hold could open or latch the microphone after release"),
          arguments: Gesture.allCases)
    func aDelayedVoiceStartKeepsTheOriginalGesture(_ gesture: Gesture) async throws {
        let transport = FakeRuntimePort()
        let audio = StopWitness()
        let publisher = EndpointProjectionPublisherDouble()
        let observation = AgentMonitorSnapshotObservationDouble()
        let other = PausedOtherAdmission(nil)
        defer { other.resume.signal() }
        let clock = ManualSleepClock()
        let voice = makeTestVoiceCoordinator(audioInputSource: audio, sleepClock: clock)
        voice.start()
        let device = ScreenVoiceInputCoordinator(capture: voice, voiceState: voice)
        let ingested = DispatchSemaphore(value: 0)
        let screen = ScreenCoordinator(
            voiceCoordinator: device, taskObservation: observation, transport: transport,
            projectionPublisher: publisher, endpointStore: DeviceEndpointStore(),
            voiceInputHandler: { voice.routeScreenInput($0, target: $1, from: device) },
            screenOtherDictation: other, deviceVoice: device,
            txBatteryHandler: { _, _ in ingested.signal() },
            keymap: {
                var map = Keymap()
                if gesture == .mappedHold {
                    map.set(.builtin(.windowNext), for: .single(.key1, .double), app: nil)
                } else if gesture == .queuedCancel || gesture == .unrelatedRecording {
                    map.set(.builtin(.none), for: .single(.key3, .double), app: nil)
                }
                return map
            },
            keymapClock: clock
        )
        try await start(screen, on: transport)
        func send(_ event: ScreenInboundEvent) {
            transport.emit(.init(event: event, bindingGeneration: binding))
        }
        let candidate = gesture == .mappedHold ? nil : try await otherPress(
            on: screen, observation: observation, publisher: publisher)
        if let candidate {
            // A slow rejection must leave the following ordinary press intact.
            send(.physicalInput(candidate))
            try #require(processedWhileBlocked(other.entered))
            send(.physicalInput(.init(kind: .key1Up, sequence: 2, sampleMilliseconds: 60)))
        }
        send(.physicalInput(.init(kind: .key1Down, sequence: 3, sampleMilliseconds: 100)))
        if gesture == .mappedHold {
            try #require(await eventuallyHolds { await clock.requestedDurations.contains(.milliseconds(400)) })
            await clock.advance(duration: .milliseconds(400))
        }
        let admitted = gesture == .mappedHold || gesture == .admittedHold
        if admitted {
            other.resume.signal()
            try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
        }
        let held = admitted || gesture == .queuedHold
        send(.physicalInput(.init(kind: .key1Up, sequence: 4, sampleMilliseconds: held ? 700 : 180)))
        if gesture == .queuedCancel || gesture == .unrelatedRecording {
            send(.physicalInput(.init(kind: .key3Down, sequence: 5, sampleMilliseconds: 190)))
            send(.physicalInput(.init(kind: .key3Up, sequence: 6, sampleMilliseconds: 200)))
        }
        if admitted {
            // The device has already measured a hold. A second 400 ms timer must not be required.
            #expect(audio.stoppedWhilePresentationWasBusy())
        } else {
            try #require(readerCaughtUp(transport, marker: ingested))
            if gesture == .unrelatedRecording {
                voice.routeScreenInput(.pushToTalkPressed, target: .focusedInput, from: device)
            }
            other.resume.signal()
            if gesture == .queuedTap {
                try #require(await eventuallyHolds { await voice.snapshot.pushToTalkMode == .tap })
                #expect(audio.startCallCount == 1)
            } else if gesture == .unrelatedRecording {
                try #require(await eventuallyHolds { await voice.snapshot.state == .recording })
                #expect(audio.stopCallCount == 0)
            } else {
                // Wait for a later admission so a premature idle observation cannot pass.
                let next = try #require(candidate)
                send(.physicalInput(.init(kind: .key1Down, sequence: 7, sampleMilliseconds: 800,
                    target: next.target, otherCandidate: next.otherCandidate)))
                try #require(processedWhileBlocked(other.entered))
                other.resume.signal()
                #expect(!voice.isBusyForDeviceMaintenance)
                #expect(audio.startCallCount == 0)
            }
        }
        await voice.cancelCaptureAndWait()
        await screen.stop()
        await clock.advanceAll()
    }

    private func otherPress(on screen: ScreenCoordinator, observation: AgentMonitorSnapshotObservationDouble,
                            publisher: EndpointProjectionPublisherDouble) async throws -> ScreenInputEvent {
        let presence = DeviceEndpointStoreTests().writableQuestionPresence(sessionKey: "voice-order", includesCustom: true)
        observation.emit(.init(presences: [presence.id: presence]))
        try #require(await eventuallyHolds { publisher.lastSnapshot?.taskBoard?.cards.first?.interaction != nil })
        let board = try #require(publisher.lastEnvelope)
        let card = try #require(board.snapshot.taskBoard?.cards.first)
        let interaction = try #require(card.interaction)
        let option = try #require(interaction.options.first { $0.kind == .other })
        publisher.commit(board)
        try #require(await eventuallyHolds { screen.snapshot.lastAppliedSequence == board.snapshot.sequence })
        return .init(kind: .key1Down, sequence: 1, sampleMilliseconds: 10,
            target: .init(taskID: TaskCardInteractionIdentifiers.taskID(for: card.id), snapshotNumber: board.snapshot.sequence),
            otherCandidate: .init(waitingID: interaction.waitingID, optionID: option.id, round: 1))
    }

    private func start(_ screen: ScreenCoordinator, on transport: FakeRuntimePort) async throws {
        await screen.start()
        transport.emit(ready)
        try #require(await eventuallyHolds { screen.snapshot.connectionState.phase == .ready })
    }

    // This marker runs on the reader after all prior keys while MainActor is still blocked.
    private func readerCaughtUp(_ transport: FakeRuntimePort, marker: DispatchSemaphore) -> Bool {
        transport.emit(.init(event: .txBattery(.init(freshness: .fresh, isValid: true, percent: 55,
            isCharging: false, hasExternalPower: false, ageMilliseconds: 0)), bindingGeneration: binding))
        return processedWhileBlocked(marker)
    }

    private func processedWhileBlocked(_ signal: DispatchSemaphore) -> Bool {
        signal.wait(timeout: .now() + 1) == .success
    }

    private func drainPresentation() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

/// Hold only the synchronous destination check. The real capture still owns the microphone and controls.
private final class PausedOtherAdmission: ScreenOtherDictationPort {
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    let started = DispatchSemaphore(value: 0)
    private let voice: ScreenVoiceInputCoordinator?

    init(_ voice: ScreenVoiceInputCoordinator?) { self.voice = voice }

    func beginScreenOtherDictation(
        completion: @escaping @Sendable (VoiceSessionCompletion) -> Void
    ) throws(VoiceCaptureStartError) -> ScreenOtherStart {
        entered.signal()
        guard resume.wait(timeout: .now() + 3) == .success, let voice else { throw .inactive }
        let result = try voice.beginScreenOtherDictation(completion: completion)
        if case .started = result { started.signal() }
        return result
    }
}
