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
            voiceInputHandler: { kind, target in _ = device.handle(kind, target: target) },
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
            voiceInputHandler: { kind, target in
                if let event = device.handle(kind, target: target) { voice.routePhysicalControlEvent(event) }
            },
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
            #expect(device.handle(.pressSecondary, target: .unresolvedDetail)?.kind == .pressSecondary)
        }
        await screen.stop()
    }

    enum Gesture: CaseIterable, Sendable {
        case mappedHold, queuedHold, queuedTap, admittedHold, queuedCancel, unrelatedRecording
    }

    @Test(.bug(id: "screen-other-press-order", "A second press could open foreground dictation or send Escape while Other was starting"),
          arguments: [false, true])
    func aKeyBehindOtherAdmissionControlsOnlyThatAnswer(cancel: Bool) async throws {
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
            voiceInputHandler: { kind, target in
                if let event = device.handle(kind, target: target) { voice.routePhysicalControlEvent(event) }
            },
            screenOtherDictation: other, deviceVoice: device, txBatteryHandler: { _, _ in ingested.signal() },
            keymap: {
                var map = Keymap()
                map.set(.builtin(.none), for: .single(.key3, .double), app: nil)
                return map
            }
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
            voiceInputHandler: { kind, target in _ = device.handle(kind, target: target) },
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
            if gesture == .unrelatedRecording { device.beginOrdinaryInput() }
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
