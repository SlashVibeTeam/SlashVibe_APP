import Foundation
import Testing
import SlashVibeDomain
import SlashVibeDeviceProtocols
@testable import SlashVibeDeviceClient

@Suite
@MainActor
struct DeviceRuntimeIPCHostStateRelayTests {
    @Test(.bug(id: "host-display-reconnect-ui-stall", "A reconnected Screen waited for the UI to receive the Mac's display state"))
    func reconnectGetsTheLatestPowerStateWhilePresentationIsBusy() throws {
        let connection = AsyncStream.makeStream(of: ScreenConnectionState.self, bufferingPolicy: .bufferingNewest(1))
        let firstWrite = DispatchSemaphore(value: 0)
        let resynchronized = DispatchSemaphore(value: 0)
        let held = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let relay = DeviceRuntimeIPCHostStateRelay(connectionStates: connection.stream) { state, generation in
            if generation.rawValue == 1 {
                #expect(state == .awake)
                firstWrite.signal()
                for await _ in held.stream { break }
                #expect(Task.isCancelled)
                // A late success belongs to the old connection.
                return
            }
            #expect(state == .asleep)
            #expect(generation.rawValue == 2)
            resynchronized.signal()
        }
        defer {
            relay.stop()
            held.continuation.finish()
            connection.continuation.finish()
        }
        relay.start()
        relay.update(.awake)
        connection.continuation.yield(ready(1))
        // Do not let presentation resume until the slow write is cancelled and the new Screen catches up.
        try #require(firstWrite.wait(timeout: .now() + 2) == .success)
        relay.update(.asleep)
        relay.update(.awake)
        relay.update(.asleep)
        connection.continuation.yield(.disconnected)
        connection.continuation.yield(ready(2))
        #expect(resynchronized.wait(timeout: .now() + 2) == .success)
    }

    @Test
    func onlyLatestStateIsSentWhenConnectionBecomesReady() async throws {
        let (states, continuation) = AsyncStream.makeStream(
            of: ScreenConnectionState.self, bufferingPolicy: .bufferingNewest(1))
        let recorder = HostDisplayStateRecorder()
        let relay = DeviceRuntimeIPCHostStateRelay(connectionStates: states) { try await recorder.send($0, $1) }
        defer { relay.stop(); continuation.finish() }
        relay.start()
        relay.update(.awake)
        relay.update(.asleep)
        relay.update(.awake)
        continuation.yield(ready(1))
        try #require(await eventuallyHolds { await recorder.deliveries.count == 1 })
        relay.update(.awake)
        relay.update(.asleep)
        try #require(await eventuallyHolds { await recorder.deliveries.count == 2 })
        continuation.yield(.disconnected)
        continuation.yield(ready(2))
        try #require(await eventuallyHolds { await recorder.deliveries.count == 3 })
        #expect(recorder.deliveries.map(\.state) == [.awake, .asleep, .asleep])
        #expect(recorder.deliveries.map(\.generation.rawValue) == [1, 1, 2])
    }

    @Test
    func inFlightChangesAreCoalescedAndNeverSentConcurrently() async throws {
        let (states, continuation) = AsyncStream.makeStream(
            of: ScreenConnectionState.self, bufferingPolicy: .bufferingNewest(1))
        let recorder = HostDisplayStateRecorder()
        recorder.holdAttempt = 1
        let relay = DeviceRuntimeIPCHostStateRelay(connectionStates: states) { try await recorder.send($0, $1) }
        defer { relay.stop(); recorder.releaseWrite(); continuation.finish() }
        relay.start()
        relay.update(.awake)
        continuation.yield(ready(1))
        try #require(await eventuallyHolds { await recorder.isWriting })
        relay.update(.asleep)
        relay.update(.awake)
        relay.update(.asleep)
        recorder.releaseWrite()
        try #require(await eventuallyHolds { await recorder.deliveries.count == 2 })
        #expect(recorder.deliveries.map(\.state) == [.awake, .asleep])
        #expect(recorder.maximumConcurrent == 1)
    }

    @Test
    func aLateSuccessCannotConfirmAReconnectedScreenWithTheSameGeneration() async throws {
        let (states, continuation) = AsyncStream.makeStream(
            of: ScreenConnectionState.self, bufferingPolicy: .bufferingOldest(0))
        let recorder = HostDisplayStateRecorder()
        recorder.holdAttempt = 1
        let relay = DeviceRuntimeIPCHostStateRelay(connectionStates: states) { try await recorder.send($0, $1) }
        defer { relay.stop(); recorder.releaseWrite(); continuation.finish() }
        func deliver(_ state: ScreenConnectionState) async throws {
            try #require(await eventuallyHolds {
                if case .enqueued = continuation.yield(state) { return true }
                return false
            })
        }
        relay.start()
        relay.update(.awake)
        try await deliver(ready(1))
        try #require(await eventuallyHolds { await recorder.isWriting })
        try await deliver(.disconnected)
        try await deliver(ready(1))
        // This unbuffered handoff confirms recovery was consumed before the stale success returns.
        try await deliver(ready(1))
        recorder.releaseWrite()
        try #require(await eventuallyHolds { await recorder.deliveries.count == 2 })
        #expect(recorder.deliveries.map(\.state) == [.awake, .awake])
        #expect(recorder.maximumConcurrent == 1)
    }

    @Test
    func stoppingWhileAWakeIsInFlightDiscardsThePendingSleep() async throws {
        let (states, continuation) = AsyncStream.makeStream(
            of: ScreenConnectionState.self, bufferingPolicy: .bufferingNewest(1))
        let recorder = HostDisplayStateRecorder()
        recorder.holdAttempt = 1
        let relay = DeviceRuntimeIPCHostStateRelay(connectionStates: states) { try await recorder.send($0, $1) }
        defer { relay.stop(); recorder.releaseWrite(); continuation.finish() }
        relay.start()
        relay.update(.awake)
        continuation.yield(ready(1))
        try #require(await eventuallyHolds { await recorder.isWriting })
        relay.update(.asleep)
        relay.stop()
        relay.start()
        relay.update(.asleep)
        continuation.yield(ready(2))
        recorder.releaseWrite()
        try #require(await eventuallyHolds { await recorder.cancelledWriteReturned })
        #expect(recorder.deliveries.map(\.state) == [.awake])
    }

    @Test(arguments: [HostDisplayPowerState.awake, .asleep])
    func aLateWriteFailureCannotSuppressAFreshPowerChange(_ latest: HostDisplayPowerState) async throws {
        let (states, continuation) = AsyncStream.makeStream(
            of: ScreenConnectionState.self, bufferingPolicy: .bufferingNewest(1))
        let recorder = HostDisplayStateRecorder()
        recorder.holdAttempt = 2
        let relay = DeviceRuntimeIPCHostStateRelay(
            connectionStates: states, sleepClock: ManualSleepClock(), retryDelays: []
        ) { try await recorder.send($0, $1) }
        defer { relay.stop(); recorder.releaseWrite(); continuation.finish() }
        relay.start()
        relay.update(.awake)
        continuation.yield(ready(1))
        try #require(await eventuallyHolds { await recorder.deliveries.count == 1 })

        recorder.applyBeforeFailure = true
        recorder.failures = [.timeout]
        relay.update(.asleep)
        try #require(await eventuallyHolds { await recorder.isWriting })
        #expect(recorder.deviceState == .asleep)
        relay.update(.awake)
        if latest == .asleep { relay.update(.asleep) }
        recorder.releaseWrite()

        // An older wake confirmation and an exhausted sleep attempt both predate the new observation.
        try #require(await eventuallyHolds { await recorder.deliveries.count == 3 })
        #expect(recorder.deviceState == latest)
        #expect(recorder.deliveries.map(\.state) == [.awake, .asleep, latest])
    }

    @Test
    func changingPowerDuringBackoffPreservesTheNewStatesRetryBudget() async throws {
        let (states, continuation) = AsyncStream.makeStream(
            of: ScreenConnectionState.self, bufferingPolicy: .bufferingNewest(1))
        let recorder = HostDisplayStateRecorder()
        recorder.failures = [.timeout, .timeout]
        let clock = ManualSleepClock()
        let relay = DeviceRuntimeIPCHostStateRelay(
            connectionStates: states, sleepClock: clock, retryDelays: [.seconds(1)]
        ) { try await recorder.send($0, $1) }
        defer { relay.stop(); continuation.finish(); Task { await clock.advanceAll() } }
        relay.start()
        relay.update(.awake)
        continuation.yield(ready(1))
        try #require(await eventuallyHolds { await clock.requestedDurations.count == 1 })
        relay.update(.asleep)
        try #require(await eventuallyHolds { await clock.requestedDurations.count == 2 })
        // This clock wakes cancelled sleepers too. Only the new target can retry.
        await clock.advanceAll()
        try #require(await eventuallyHolds { await recorder.deviceState == .asleep })
        #expect(recorder.deliveries.map(\.state) == [.awake, .asleep, .asleep])
    }

    @Test
    func retryBudgetIsBoundedAndFreshReadyCanResynchronizeTheSameGeneration() async throws {
        let (states, continuation) = AsyncStream.makeStream(
            of: ScreenConnectionState.self, bufferingPolicy: .bufferingNewest(1))
        let recorder = HostDisplayStateRecorder()
        recorder.deviceState = .asleep
        recorder.error = .ipc(code: "domainError", domainTag: "runtimeSuspended", detail: "runtimeSuspended")
        let clock = ManualSleepClock()
        let relay = DeviceRuntimeIPCHostStateRelay(
            connectionStates: states, sleepClock: clock, retryDelays: [.seconds(1), .seconds(2)]
        ) { try await recorder.send($0, $1) }
        defer { relay.stop(); continuation.finish(); Task { await clock.advanceAll() } }
        relay.start()
        relay.update(.awake)
        continuation.yield(ready(1))
        for count in 1...2 {
            try #require(await eventuallyHolds { await clock.requestedDurations.count == count })
            await clock.advanceFirst()
        }
        try #require(await eventuallyHolds { await recorder.deliveries.count == 3 })
        #expect(await clock.requestedDurations == [.seconds(1), .seconds(2)])
        #expect(recorder.deviceState == .asleep)
        recorder.error = nil
        continuation.yield(ready(1))
        try #require(await eventuallyHolds { await recorder.deviceState == .awake })
        #expect(recorder.deliveries.count == 4)
    }

    @Test
    func failureOutsideTheRetryWindowBlocksUntilTheSessionIsReadyAgain() async throws {
        let (states, continuation) = AsyncStream.makeStream(
            of: ScreenConnectionState.self, bufferingPolicy: .bufferingNewest(1))
        let recorder = HostDisplayStateRecorder()
        recorder.error = .connectFailed(ENOENT)
        let clock = ManualSleepClock()
        let relay = DeviceRuntimeIPCHostStateRelay(
            connectionStates: states, sleepClock: clock, retryDelays: [.seconds(1)]
        ) { try await recorder.send($0, $1) }
        defer { relay.stop(); continuation.finish(); Task { await clock.advanceAll() } }
        relay.start()
        relay.update(.awake)
        continuation.yield(ready(1))
        try #require(await eventuallyHolds { await recorder.deliveries.count == 1 })
        #expect(await clock.requestedDurations.isEmpty)
        recorder.error = nil
        continuation.yield(ready(1))
        try #require(await eventuallyHolds { await recorder.deliveries.count == 2 })
        #expect(recorder.deliveries.map(\.state) == [.awake, .awake])
    }

    private func ready(_ generation: UInt64) -> ScreenConnectionState {
        ScreenConnectionState(phase: .ready,
            bindingGeneration: EndpointBindingGeneration(rawValue: generation))
    }
}

@MainActor
private final class HostDisplayStateRecorder {
    struct Delivery { let state: HostDisplayPowerState; let generation: EndpointBindingGeneration }
    var deliveries: [Delivery] = []
    var error: DeviceRuntimeIPCConnectionError?
    var failures: [DeviceRuntimeIPCConnectionError] = []
    var deviceState: HostDisplayPowerState = .awake
    var applyBeforeFailure = false
    var holdAttempt: Int?
    private var resumeSend: CheckedContinuation<Void, Never>?
    var isWriting: Bool { resumeSend != nil }
    private(set) var cancelledWriteReturned = false
    var concurrent = 0
    var maximumConcurrent = 0

    func releaseWrite() {
        resumeSend?.resume()
        resumeSend = nil
    }

    func send(_ state: HostDisplayPowerState, _ generation: EndpointBindingGeneration) async throws {
        deliveries.append(Delivery(state: state, generation: generation))
        concurrent += 1
        maximumConcurrent = max(maximumConcurrent, concurrent)
        defer { concurrent -= 1 }
        if applyBeforeFailure { deviceState = state }
        if holdAttempt == deliveries.count {
            await withCheckedContinuation { resumeSend = $0 }
            cancelledWriteReturned = Task.isCancelled
        }
        if !failures.isEmpty { throw failures.removeFirst() }
        if let error { throw error }
        deviceState = state
    }
}
