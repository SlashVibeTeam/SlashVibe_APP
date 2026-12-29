import Foundation
import Testing
@testable import SlashVibeApplication
import SlashVibeDeviceClient
import SlashVibeDeviceProtocols
import SlashVibeDomain

@Suite
struct VoiceSettlementRecordingCueTests {
    @Test(.bug(id: "voice-cue-ui-stall", "Screen microphone capture waited for presentation to enqueue its cues"))
    @MainActor
    func consecutiveCapturesQueuePairedCuesWhilePresentationIsBusy() async throws {
        let connection = AsyncStream.makeStream(of: ScreenConnectionState.self, bufferingPolicy: .bufferingOldest(0))
        let ready = ScreenConnectionState(phase: .ready, bindingGeneration: .init(rawValue: 7))
        let writer = CueWriter()
        let relay = DeviceRuntimeIPCRecordingStateRelay(connectionStates: connection.stream) { state, generation in
            #expect(generation == ready.bindingGeneration)
            await writer.write(state)
        }
        relay.start()
        defer {
            relay.stop()
            connection.continuation.finish()
        }
        // With zero buffering the second ready can be accepted only after the first has been consumed.
        for _ in 0..<2 {
            try #require(await eventuallyHolds {
                if case .enqueued = connection.continuation.yield(ready) { return true }
                return false
            })
        }

        let finished = DispatchSemaphore(value: 0)
        let captures = Task { @VoiceCaptureActor in
            let audio = MockRoutableAudioInputSource()
            audio.capturesFromDeviceMicrophone = true
            let line = DictationCaptureLine(
                audioInputSource: audio, audioRecorder: nil, sleepClock: ImmediateSleepClock(),
                recordingCue: relay, logHandler: { _, _ in })
            for _ in 0..<2 {
                line.resetForNewSession()
                let outcome = await line.begin(
                    source: .screen, recordAudio: false, sampleRate: 16_000, shouldContinue: { true })
                #expect(outcome == .started)
                await line.drainRecording()
            }
            #expect(audio.stopCallCount == 2)
            finished.signal()
        }

        // Keep presentation busy through both captures and release the first IPC write only after they stop.
        func completedBeforeResuming(_ signal: DispatchSemaphore) -> Bool {
            signal.wait(timeout: .now() + 2) == .success
        }
        let closed = completedBeforeResuming(finished) && completedBeforeResuming(writer.entered)
        writer.resume.continuation.finish()
        let delivered = closed && completedBeforeResuming(writer.delivered)
        await captures.value
        try #require(closed && delivered)
        #expect(await writer.states == [
            .init(phase: .started, round: 1), .init(phase: .stopped, round: 1),
            .init(phase: .started, round: 2), .init(phase: .stopped, round: 2),
        ])
    }
}

private actor CueWriter {
    let resume = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    let entered = DispatchSemaphore(value: 0)
    let delivered = DispatchSemaphore(value: 0)
    private(set) var states: [USBRecordingState] = []

    func write(_ state: USBRecordingState) async {
        if state == USBRecordingState(phase: .started, round: 1) {
            entered.signal()
            for await _ in resume.stream { break }
        }
        states.append(state)
        if states.count == 4 { delivered.signal() }
    }
}
