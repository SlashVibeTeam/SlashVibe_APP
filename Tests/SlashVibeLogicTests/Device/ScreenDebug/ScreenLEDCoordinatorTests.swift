import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols
@testable import SlashVibeApplication
import Testing

@Suite
@MainActor
struct ScreenLEDCoordinatorTests {
    @Test
    func switchingBeforeAQueuedWriteStartsOnlyReadsTheNewDevice() async throws {
        let port = LEDPortDouble()
        let endpoints = readyLEDStore()
        let coordinator = ScreenLEDCoordinator(port: port, endpoints: endpoints)
        coordinator.appear()
        try await ledCoordinatorEventually { await port.requests.count == 1 }
        await port.complete(.success(.init(enabled: false, bindingGeneration: .init(rawValue: 1))))
        try await ledCoordinatorEventually { coordinator.snapshot.state == .available }
        coordinator.setEnabled(true)
        endpoints.set(generation: 2)
        #expect(coordinator.snapshot.enabled == nil)
        try await ledCoordinatorEventually { await port.requests.count >= 2 }
        await port.complete(.success(.init(enabled: false, bindingGeneration: .init(rawValue: 2))))
        try await ledCoordinatorEventually { coordinator.snapshot.state == .available }
        #expect(await port.requests == [nil, nil])
        coordinator.disappear()
    }

    @Test
    nonisolated func aWriteCannotBeConfirmedByAnotherBindingOrAnOppositeValue() async throws {
        let port = LEDPortDouble()
        let endpoints = readyLEDStore()
        let request = ScreenLEDRequest(binding: .init(rawValue: 1), enabled: true)
        let stale = Task { await request.readback(port: port, endpoints: endpoints) }
        try #require(await eventuallyHolds { await port.requests.count == 1 })
        await port.complete(.success(.init(enabled: true, bindingGeneration: .init(rawValue: 2))))
        #expect(await stale.value == ScreenLEDSnapshot(state: .disconnected))

        let mismatch = Task { await request.readback(port: port, endpoints: endpoints) }
        try #require(await eventuallyHolds { await port.requests.count == 2 })
        await port.complete(.success(.init(enabled: false, bindingGeneration: .init(rawValue: 1))))
        #expect(await mismatch.value == ScreenLEDSnapshot(state: .failed, failure: .invalidResponse))
    }

    @Test func failedSetClearsConfirmedValueWithoutOptimisticSuccess() async throws {
        let port = LEDPortDouble()
        let coordinator = ScreenLEDCoordinator(port: port, endpoints: readyLEDStore())
        coordinator.appear()
        try await ledCoordinatorEventually { await port.requests.count == 1 }
        await port.complete(.success(.init(enabled: false, bindingGeneration: .init(rawValue: 1))))
        try await ledCoordinatorEventually { coordinator.snapshot.state == .available }
        coordinator.setEnabled(true)
        try await ledCoordinatorEventually { await port.requests.count == 2 }
        #expect(coordinator.snapshot.state == .working)
        #expect(coordinator.snapshot.enabled == false)
        coordinator.setEnabled(false)
        #expect(await port.requests.count == 2)
        await port.complete(.failure(.timeout))
        try await ledCoordinatorEventually { coordinator.snapshot.state == .failed }
        #expect(coordinator.snapshot.enabled == nil)
        #expect(coordinator.snapshot.failure == .timeout)
        coordinator.disappear()
    }

    @Test func reconnectWhileVisibleReadsNewDeviceAndLeavingCancelsLateCommit() async throws {
        let port = LEDPortDouble()
        let endpoints = readyLEDStore()
        let coordinator = ScreenLEDCoordinator(port: port, endpoints: endpoints)
        coordinator.appear()
        try await ledCoordinatorEventually { await port.requests.count == 1 }
        await port.complete(.success(.init(enabled: true, bindingGeneration: .init(rawValue: 1))))
        try await ledCoordinatorEventually { coordinator.snapshot.state == .available }
        endpoints.set(status: .disconnected)
        #expect(coordinator.snapshot.enabled == nil)
        endpoints.set(generation: 2)
        try await ledCoordinatorEventually { await port.requests.count == 2 }
        await port.complete(.success(.init(enabled: false, bindingGeneration: .init(rawValue: 2))))
        try await ledCoordinatorEventually { coordinator.snapshot.state == .available }
        #expect(coordinator.snapshot.enabled == false)
        coordinator.refresh()
        try await ledCoordinatorEventually { await port.requests.count == 3 }
        coordinator.disappear()
        await port.complete(.success(.init(enabled: true, bindingGeneration: .init(rawValue: 2))))
        try await ledCoordinatorEventually { await port.returnedAfterCancellation }
        #expect(coordinator.snapshot.enabled != true)

        // A reply from another binding generation must not overwrite the state.
        let stalePort = LEDPortDouble()
        let staleEndpoints = readyLEDStore()
        let staleCoordinator = ScreenLEDCoordinator(port: stalePort, endpoints: staleEndpoints)
        staleCoordinator.appear()
        try await ledCoordinatorEventually { await stalePort.requests.count == 1 }
        staleEndpoints.set(generation: 2)
        try await ledCoordinatorEventually { await stalePort.requests.count == 2 }
        await stalePort.complete(.success(.init(enabled: false, bindingGeneration: .init(rawValue: 2))), at: 1)
        try await ledCoordinatorEventually {
            staleCoordinator.snapshot.state == .available && staleCoordinator.snapshot.enabled == false
        }
        await stalePort.complete(.success(.init(enabled: true, bindingGeneration: .init(rawValue: 1))))

        try await ledCoordinatorEventually { await stalePort.returnedAfterCancellation }
        #expect(staleCoordinator.snapshot.enabled == false)
        #expect(staleCoordinator.snapshot.state == .available)
        staleCoordinator.disappear()
    }

    @Test(arguments: [ScreenLEDError.busy, .unsupported, .disconnected, .deviceFailure("ESP_FAIL")])
    func errorsExposeUnavailableStateAndNoValue(error: ScreenLEDError) async throws {
        let port = LEDPortDouble()
        let coordinator = ScreenLEDCoordinator(port: port, endpoints: readyLEDStore())
        coordinator.appear()
        try await ledCoordinatorEventually { await port.requests.count == 1 }
        await port.complete(.failure(error))
        try await ledCoordinatorEventually { coordinator.snapshot.failure == error }
        #expect(coordinator.snapshot.failure == error)
        #expect(coordinator.snapshot.enabled == nil)
        #expect(coordinator.snapshot.state != .available)
        coordinator.disappear()
    }
}

actor LEDPortDouble: ScreenLEDPort {
    private(set) var requests: [Bool?] = []
    private(set) var returnedAfterCancellation = false
    private var continuations: [CheckedContinuation<ScreenLEDObservation, Error>] = []

    func requestLED(enabled: Bool?) async throws -> ScreenLEDObservation {
        requests.append(enabled)
        let value = try await withCheckedThrowingContinuation { continuations.append($0) }
        if Task.isCancelled { returnedAfterCancellation = true }
        return value
    }

    func complete(_ result: Result<ScreenLEDObservation, ScreenLEDError>, at index: Int = 0) {
        let continuation = continuations.remove(at: index)
        continuation.resume(with: result)
    }
}

private func readyLEDStore() -> DeviceEndpointStore {
    let store = DeviceEndpointStore()
    store.set()
    return store
}

private extension DeviceEndpointStore {
    func set(status: ScreenConnectionPhase = .ready, generation: UInt64 = 1) {
        ingestScreenConnectionState(.init(phase: status, deviceInfo: .init(firmwareVersion: "test"),
                                          bindingGeneration: .init(rawValue: generation)))
    }
}

@MainActor
private func ledCoordinatorEventually(
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @escaping @MainActor () async -> Bool
) async throws {
    guard await eventuallyHolds(sourceLocation: sourceLocation, { await condition() }) else {
        throw ScreenLEDError.timeout
    }
}
