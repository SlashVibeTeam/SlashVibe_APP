import Foundation
import Testing
import SlashVibeDomain
import SlashVibeDeviceProtocols
import SlashVibeDeviceClient

@Suite
@MainActor
struct DeviceRuntimeIPCRecordingStateRelayTests {
    @Test
    func eachRoundSendsOneStartAndOneStopAndRoundsIncrease() async throws {
        let recorder = RecordingStateRecorder()
        let relay = recorder.startRelay()
        defer { relay.stop() }
        try await recorder.connect(7)

        relay.recordingStarted()
        relay.recordingStopped()
        relay.recordingStarted()
        relay.recordingStopped()

        try #require(await eventuallyHolds { await recorder.deliveries.count == 4 })
        #expect(recorder.deliveries.map(\.state) == [
            USBRecordingState(phase: .started, round: 1),
            USBRecordingState(phase: .stopped, round: 1),
            USBRecordingState(phase: .started, round: 2),
            USBRecordingState(phase: .stopped, round: 2),
        ])
        #expect(Set(recorder.deliveries.map(\.generation)) == [EndpointBindingGeneration(rawValue: 7)])
    }

    @Test
    func nothingIsSentWithoutAReadyDeviceAndReadyDoesNotReplay() async throws {
        let recorder = RecordingStateRecorder()
        let relay = recorder.startRelay()
        defer { relay.stop() }

        relay.recordingStarted()
        relay.recordingStopped()
        try await recorder.connect(7)
        relay.recordingStarted()
        relay.recordingStopped()

        try #require(await eventuallyHolds { await recorder.deliveries.last?.state.phase == .stopped })
        #expect(recorder.deliveries.map(\.state) == [
            USBRecordingState(phase: .started, round: 1),
            USBRecordingState(phase: .stopped, round: 1),
        ])
    }

    @Test
    func reconnectDropsQueuedAndOpenRoundsAndRoundsKeepIncreasing() async throws {
        let recorder = RecordingStateRecorder()
        recorder.holdFirstWrite = true
        let relay = recorder.startRelay()
        defer {
            relay.stop()
            recorder.releaseFirstWrite()
        }
        try await recorder.connect(7)

        relay.recordingStopped()
        relay.recordingStarted()
        try #require(await eventuallyHolds { await recorder.firstWriteIsWaiting })
        relay.recordingStopped()
        relay.recordingStarted()

        try await recorder.connect(8)
        relay.recordingStopped()
        relay.recordingStarted()
        relay.recordingStopped()
        recorder.releaseFirstWrite()

        try #require(await eventuallyHolds { await recorder.deliveries.count == 3 })
        #expect(recorder.firstWriteWasCancelled)
        #expect(recorder.deliveries.map(\.state) == [
            USBRecordingState(phase: .started, round: 1),
            USBRecordingState(phase: .started, round: 3),
            USBRecordingState(phase: .stopped, round: 3),
        ])
        #expect(recorder.deliveries.map(\.generation.rawValue) == [7, 8, 8])
    }
}

@MainActor
private final class RecordingStateRecorder {
    struct Delivery {
        let state: USBRecordingState
        let generation: EndpointBindingGeneration
    }

    private let connection = AsyncStream.makeStream(of: ScreenConnectionState.self, bufferingPolicy: .bufferingOldest(0))
    private var firstWrite: CheckedContinuation<Void, Never>?
    var firstWriteIsWaiting: Bool { firstWrite != nil }
    var holdFirstWrite = false
    private(set) var firstWriteWasCancelled = false
    private(set) var deliveries: [Delivery] = []

    func startRelay() -> DeviceRuntimeIPCRecordingStateRelay {
        let relay = DeviceRuntimeIPCRecordingStateRelay(connectionStates: connection.stream) { state, generation in
            await self.send(state, generation: generation)
        }
        relay.start()
        return relay
    }

    func connect(_ generation: UInt64) async throws {
        let ready = ScreenConnectionState(phase: .ready, bindingGeneration: .init(rawValue: generation))
        // A second unbuffered ready confirms the listener processed the previous binding change.
        let input = connection.continuation
        for _ in 0..<2 {
            try #require(await eventuallyHolds {
                if case .enqueued = input.yield(ready) { return true }
                return false
            })
        }
    }

    func releaseFirstWrite() {
        firstWrite?.resume()
        firstWrite = nil
    }

    private func send(_ state: USBRecordingState, generation: EndpointBindingGeneration) async {
        deliveries.append(Delivery(state: state, generation: generation))
        if holdFirstWrite && deliveries.count == 1 {
            await withCheckedContinuation { firstWrite = $0 }
            firstWriteWasCancelled = Task.isCancelled
        }
    }
}
