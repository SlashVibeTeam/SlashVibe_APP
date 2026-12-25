import Foundation
import Testing
@testable import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceClient
import SlashVibeDeviceProtocols

@MainActor
@Suite(.serialized)
struct ScreenCaptureControlTests {
    enum Finish: CaseIterable, Sendable {
        case heldRelease, tapAgain, cancel, invalidated, disconnected, rebound, freshBaseline, routingStopped, taskDetail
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
            voiceInputHandler: { kind, target, _ in _ = device.handle(kind, target: target) },
            deviceVoice: device,
            keymap: {
                var map = Keymap()
                map.set(.builtin(.windowNext), for: .single(.key2, .double), app: "com.example.editor")
                return map
            },
            frontmostApplication: { "com.example.editor" }
        )
        screen.start()
        let binding = EndpointBindingGeneration(rawValue: 3)
        try #require(await eventuallyHolds { harness.runtime.startCount > 0 })
        let ready = ScreenConnectionState(phase: .ready, deviceInfo: ScreenDeviceInfo(
            deviceID: "SlashVibe-P4", firmwareVersion: "1.2.3", protocolVersion: 4,
            screenWidth: 480, screenHeight: 360, transportKind: .cdc,
            supportsInputReturn: true, supportsSemanticInteraction: true
        ), bindingGeneration: binding)
        harness.runtime.emit(ready)
        try #require(await eventuallyHolds { await screen.connectionState.phase == .ready })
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
            if finish == .tapAgain {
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
            case .invalidated: harness.runtime.emit(.init(event: .inputStateInvalidated, bindingGeneration: binding))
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
        case .invalidated, .disconnected, .rebound: .failed
        }
        try #require(await eventuallyHolds { await voice.snapshot.state == expected && (expected != .idle || device.activeCaptureID == nil) })
        #expect(audio.stopCallCount == 1)
        await voice.cancelCaptureAndWait()
        await screen.stop()
        await client.shutdown()
        await harness.server.stop()
        await clock.advanceAll()
    }
}
