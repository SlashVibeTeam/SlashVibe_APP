import Foundation
@testable import SlashVibeApplication
import SlashVibeDeviceProtocols
import Testing

/// The coordinator talks only to the "current device endpoint": the real device and the simulated device are routed through `ActiveDeviceEndpoint`, and which one owns the endpoint is
/// decided by the device availability observer (ADR 0008 "device endpoint mutual exclusion" decision). Binding generations are issued uniformly here.
@MainActor
@Suite
struct ActiveDeviceEndpointTests {
    @Test(.bug(id: "simulated-endpoint-generation-blocks-real-device-rebind",
               "after the simulated device took over, the real device came back with a smaller generation from its runtime counter and was treated as stale by the endpoint registry and could not bind"))
    func realDeviceBindsAgainAfterTheSimulatedDeviceYields() async throws {
        let real = RuntimeTransportDouble()
        let simulated = SimulatedEndpointDouble()
        let endpoint = ActiveDeviceEndpoint(
            transport: real, projectionPublisher: ProjectionPortDouble(), diagnostics: real, pluginInput: real,
            simulated: simulated)
        let arbitration = AsyncStream<DeviceServiceAvailabilityObserver.Endpoint?>.makeStream()
        endpoint.follow(arbitration.stream)
        let states = StreamCollector(endpoint.connectionStates)
        let store = DeviceEndpointStore()

        real.connections.continuation.yield(readyState(1))
        try await eventually { states.values.count == 1 }
        real.connections.continuation.yield(ScreenConnectionState(
            phase: .disconnected, bindingGeneration: generation(1)))
        try await eventually { states.values.count == 2 }

        arbitration.continuation.yield(.simulator)
        try await eventually { states.values.count == 3 }
        #expect(states.values.last?.deviceInfo?.transportKind == .loopback)

        // While the simulated device holds the endpoint, the real device becomes ready with the next number in its runtime counter: do not forward yet, wait for the arbitration switch.
        real.connections.continuation.yield(readyState(2))
        await states.waitUntilQuiet()
        #expect(states.values.count == 3)

        arbitration.continuation.yield(.physicalDevice)
        try await eventually { states.values.count == 5 }

        // The endpoint registry receives each state the coordinator sees: the generation must increase strictly across endpoints so the real device can rebind.
        var accepted: [Bool] = []
        for state in states.values {
            accepted.append(store.ingestScreenConnectionState(state).accepted)
        }
        #expect(accepted == [true, true, true, true, true])
        let screen = store.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]
        #expect(screen?.status == .ready)
        #expect(screen?.bindingGeneration == generation(4))
        #expect(simulated.bindingGeneration == nil)
    }

    @Test
    func trafficFollowsTheEndpointThatOwnsTheBindingGeneration() async throws {
        let real = RuntimeTransportDouble()
        let realPublisher = ProjectionPortDouble()
        let simulated = SimulatedEndpointDouble()
        let endpoint = ActiveDeviceEndpoint(
            transport: real, projectionPublisher: realPublisher, diagnostics: real, pluginInput: real,
            simulated: simulated)
        let arbitration = AsyncStream<DeviceServiceAvailabilityObserver.Endpoint?>.makeStream()
        endpoint.follow(arbitration.stream)
        let inbound = StreamCollector(endpoint.inboundEvents)
        let commits = StreamCollector(endpoint.commits)
        let states = StreamCollector(endpoint.connectionStates)

        real.connections.continuation.yield(readyState(1))
        // The state stream keeps only its newest element: a second state sent before the first is read replaces it.
        try await eventually { states.values.count == 1 }
        real.connections.continuation.yield(ScreenConnectionState(
            phase: .disconnected, bindingGeneration: generation(1)))
        // The streams are independent. Generation 2 requires the real disconnect to be observed first.
        try await eventually { states.values.last?.phase == .disconnected && states.values.count == 2 }
        arbitration.continuation.yield(.simulator)
        try await eventually { simulated.bindingGeneration == generation(2) }

        // The simulated device is the endpoint: publishes are handed to it by generation, the commit receipts of both ends are merged, and the real device's upstream events are not forwarded.
        #expect(await endpoint.publish(envelope(2)) == .submitted)
        #expect(simulated.published.map(\.bindingGeneration) == [generation(2)])
        #expect(realPublisher.generations.isEmpty)
        simulated.commitSource.continuation.yield(.applied(snapshotNumber: 9, snapshot: snapshot(9)))
        real.inbound.continuation.yield(ScreenInboundObservation(
            event: .physicalInput(keyEdge(.key2Down, sequence: 1)), bindingGeneration: generation(2)))
        try await eventually { commits.values.count == 1 }
        await inbound.waitUntilQuiet()
        #expect(inbound.values.isEmpty)

        // The real device is the endpoint: the generation of upstream events is shifted up, and snapshots and operation results sent back to the real device are converted back to the runtime's own numbers.
        arbitration.continuation.yield(.physicalDevice)
        try await eventually { simulated.bindingGeneration == nil }
        real.inbound.continuation.yield(ScreenInboundObservation(
            event: .physicalInput(keyEdge(.key2Up, sequence: 2)), bindingGeneration: generation(2)))
        try await eventually { inbound.values.count == 1 }
        #expect(inbound.values.first?.bindingGeneration == generation(4))
        _ = await endpoint.publish(envelope(4))
        try await endpoint.sendUserActionResult(userActionResult, expectedGeneration: generation(4))
        #expect(realPublisher.generations == [2])
        #expect(real.userActionGenerations == [generation(2)])
    }

    @Test(.bug(id: "real-input-diagnostics-rejected-after-simulated-takeover",
               "after the simulated device yielded, the real device input diagnostics still carried the runtime original generation and were rejected by the coordinator generation gate"))
    func realInputDiagnosticsCarryTheGenerationTheCoordinatorSees() async throws {
        let real = RuntimeTransportDouble()
        let simulated = SimulatedEndpointDouble()
        let endpoint = ActiveDeviceEndpoint(
            transport: real, projectionPublisher: ProjectionPortDouble(), diagnostics: real, pluginInput: real,
            simulated: simulated)
        let arbitration = AsyncStream<DeviceServiceAvailabilityObserver.Endpoint?>.makeStream()
        endpoint.follow(arbitration.stream)
        let diagnostics = StreamCollector(endpoint.inputDiagnostics)
        let report = ScreenDebugInputDiagnostics(
            ready: true, depth: 0, submitted: 3, consumed: 3, rejectedNotReady: 0, rejectedFull: 0,
            discardedStale: 0, resets: 0, lastSubmitted: 2, lastConsumed: 2)
        let observation = ScreenDebugInputDiagnosticsObservation(
            diagnostics: report, bindingGeneration: generation(1))

        // The simulated device is the endpoint: requests are forwarded to it and its diagnostics pass through unchanged; the real device's diagnostics are not forwarded.
        arbitration.continuation.yield(.simulator)
        try await eventually { simulated.bindingGeneration == generation(1) }
        try await endpoint.requestInputDiagnostics()
        real.diagnostics.continuation.yield(observation)
        simulated.diagnostics.continuation.yield(
            ScreenDebugInputDiagnosticsObservation(diagnostics: report, bindingGeneration: generation(1)))
        try await eventually { diagnostics.values.count == 1 }
        await diagnostics.waitUntilQuiet()
        #expect(real.diagnosticRequests == 0)
        #expect(simulated.diagnosticRequests == 1)
        #expect(diagnostics.values.first?.bindingGeneration == generation(1))
        diagnostics.discardAll()

        // The real device is the endpoint: the generation arrives shifted up by one, matching the connection generation the coordinator sees.
        arbitration.continuation.yield(.physicalDevice)
        try await eventually { simulated.bindingGeneration == nil }
        try await endpoint.requestInputDiagnostics()
        real.diagnostics.continuation.yield(
            ScreenDebugInputDiagnosticsObservation(diagnostics: report, bindingGeneration: generation(1)))
        try await eventually { diagnostics.values.count == 1 }
        #expect(real.diagnosticRequests == 1)
        #expect(diagnostics.values.first == ScreenDebugInputDiagnosticsObservation(
            diagnostics: report, bindingGeneration: generation(2)))
    }

    @Test(.bug(id: "simulated-device-plugin-input-never-multiplexed",
               "plugin input is taken only from the real-device runtime: key presses in the window cannot reach the plugin in the slot while the simulated device holds the endpoint"))
    func pluginInputFollowsTheEndpointThatOwnsTheBindingGeneration() async throws {
        let real = RuntimeTransportDouble()
        let simulated = SimulatedEndpointDouble()
        let endpoint = ActiveDeviceEndpoint(
            transport: real, projectionPublisher: ProjectionPortDouble(), diagnostics: real, pluginInput: real,
            simulated: simulated)
        let arbitration = AsyncStream<DeviceServiceAvailabilityObserver.Endpoint?>.makeStream()
        endpoint.follow(arbitration.stream)
        let pluginInput = StreamCollector(endpoint.pluginInputEvents)
        let event = DevicePluginDisplayInputEvent(
            kind: .joystickDirection, eventID: 1, sampledMilliseconds: 1, element: 0, value: 1, inputGeneration: 0)

        // The simulated device is the endpoint: its plugin input passes through unchanged and the real device's is not forwarded.
        arbitration.continuation.yield(.simulator)
        try await eventually { simulated.bindingGeneration == generation(1) }
        simulated.pluginInput.continuation.yield(event)
        real.pluginInput.continuation.yield(event)
        try await eventually { pluginInput.values == [event] }
        await pluginInput.waitUntilQuiet()
        #expect(pluginInput.values == [event])

        // The real device is the endpoint: the real device's plugin input passes through.
        arbitration.continuation.yield(.physicalDevice)
        try await eventually { simulated.bindingGeneration == nil }
        real.pluginInput.continuation.yield(event)
        try await eventually { pluginInput.values.count == 2 }
    }

    @Test(.bug(id: "restarted-runtime-generation-rejected",
               "a restarted runtime counts bindings from zero again, so the Screen stayed on its old binding until the app was relaunched"))
    func screenBindsAgainAfterTheRuntimeRestartsCountingFromOne() async throws {
        let bench = EndpointBench()
        try await bench.arrive(readyState(3))
        try await bench.arrive(.disconnected)
        #expect(bench.screen?.status == .disconnected)

        try await bench.arrive(readyState(1))
        #expect(bench.screen?.status == .ready)
        #expect(bench.screen?.bindingGeneration == generation(4))

        // A result for the binding from before the restart has no device; one for the new binding goes back in the runtime's numbering.
        try await bench.endpoint.sendUserActionResult(userActionResult, expectedGeneration: generation(3))
        try await bench.endpoint.sendUserActionResult(userActionResult, expectedGeneration: generation(4))
        #expect(bench.real.userActionGenerations == [generation(1)])
    }

    @Test(.bug(id: "restarted-runtime-under-simulated-device",
               "the runtime restarted while the simulated device held the endpoint, and the Screen could not bind again"))
    func screenBindsAgainWhenTheRuntimeRestartsWhileTheSimulatedDeviceHolds() async throws {
        let bench = EndpointBench()
        try await bench.arrive(readyState(3))
        try await bench.arrive(ScreenConnectionState(phase: .disconnected, bindingGeneration: generation(3)))
        try await bench.switchTo(.simulator, expecting: 1)

        try await bench.arriveUnforwarded([.disconnected, readyState(1)])
        try await bench.switchTo(.physicalDevice, expecting: 2)

        #expect(bench.screen?.status == .ready)
        #expect(bench.screen?.bindingGeneration == generation(5))
    }

    @Test(.bug(id: "same-generation-after-simulated-takeover",
               "the Screen came back on the generation it left with, was renumbered onto the simulated device's and was rejected"))
    func screenBindsAgainOnAnUnchangedRuntimeGenerationAfterTheSimulatedDevice() async throws {
        let bench = EndpointBench()
        try await bench.arrive(readyState(1))
        try await bench.arrive(ScreenConnectionState(phase: .degraded, bindingGeneration: generation(1)))
        try await bench.switchTo(.simulator, expecting: 1)

        try await bench.arriveUnforwarded([readyState(1)])
        try await bench.switchTo(.physicalDevice, expecting: 2)

        #expect(bench.screen?.status == .ready)
        #expect(bench.screen?.bindingGeneration == generation(3))
        try await bench.endpoint.sendUserActionResult(userActionResult, expectedGeneration: generation(3))
        #expect(bench.real.userActionGenerations == [generation(1)])
    }

    /// The runtime also reports a disconnect without a generation when it finds no serial port, and then goes on counting:
    /// its numbers stay the ones the other readers of the runtime see.
    @Test
    func anUnplugReportedWithoutAGenerationDoesNotRenumberTheScreen() async throws {
        let bench = EndpointBench()
        try await bench.arrive(.disconnected)
        try await bench.arrive(readyState(1))
        try await bench.arrive(ScreenConnectionState(phase: .disconnected, bindingGeneration: generation(1)))
        try await bench.arrive(.disconnected)
        try await bench.arrive(readyState(2))

        #expect(bench.screen?.status == .ready)
        #expect(bench.screen?.bindingGeneration == generation(2))
        try await bench.endpoint.sendUserActionResult(userActionResult, expectedGeneration: generation(2))
        #expect(bench.real.userActionGenerations == [generation(2)])
    }
}

/// The endpoint and the registry fed with what it forwards, one state at a time.
@MainActor
private final class EndpointBench {
    let real = RuntimeTransportDouble()
    let endpoint: ActiveDeviceEndpoint
    private let arbitration = AsyncStream<DeviceServiceAvailabilityObserver.Endpoint?>.makeStream()
    private let states: StreamCollector<ScreenConnectionState>
    private let store = DeviceEndpointStore()
    private var sent = 0
    private var ingested = 0

    var screen: DeviceEndpointSnapshot? { store.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID] }

    init() {
        endpoint = ActiveDeviceEndpoint(
            transport: real, projectionPublisher: ProjectionPortDouble(), diagnostics: real, pluginInput: real,
            simulated: SimulatedEndpointDouble())
        endpoint.follow(arbitration.stream)
        states = StreamCollector(endpoint.connectionStates)
    }

    func arrive(_ state: ScreenConnectionState) async throws {
        send(state)
        try await ingest(1)
    }

    /// States of the real device while the simulated device holds the endpoint: stored, not forwarded.
    func arriveUnforwarded(_ held: [ScreenConnectionState]) async throws {
        for state in held { send(state) }
        try await eventually { self.real.handledConnectionStates == self.sent }
    }

    private func send(_ state: ScreenConnectionState) {
        real.connections.continuation.yield(state)
        sent += 1
    }

    func switchTo(_ next: DeviceServiceAvailabilityObserver.Endpoint, expecting count: Int) async throws {
        arbitration.continuation.yield(next)
        try await ingest(count)
    }

    private func ingest(_ count: Int) async throws {
        let expected = ingested + count
        try await eventually { self.states.values.count >= expected }
        for state in states.values[ingested...] {
            store.ingestScreenConnectionState(state)
        }
        ingested = states.values.count
    }
}

// MARK: - Helpers

@MainActor
private func eventually(
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @escaping @MainActor () -> Bool
) async throws {
    await eventuallyHolds(sourceLocation: sourceLocation) { await MainActor.run { condition() } }
}

private func generation(_ rawValue: UInt64) -> EndpointBindingGeneration {
    EndpointBindingGeneration(rawValue: rawValue)
}

private func readyState(_ rawGeneration: UInt64) -> ScreenConnectionState {
    ScreenConnectionState(
        phase: .ready,
        deviceInfo: ScreenDeviceInfo(
            deviceID: "SlashVibe-P4", firmwareVersion: "1.2.3", taskCapacity: 16,
            supportsInputReturn: true),
        bindingGeneration: generation(rawGeneration),
        updatedAt: Date(timeIntervalSinceReferenceDate: 0))
}

private func keyEdge(_ kind: ScreenPhysicalInputKind, sequence: UInt8) -> ScreenInputEvent {
    ScreenInputEvent(kind: kind, sequence: sequence, sampleMilliseconds: 1)
}

private func snapshot(_ sequence: UInt64) -> DisplaySnapshot {
    DisplaySnapshot(sequence: sequence, mode: .multiTaskBoard)
}

private func envelope(_ rawGeneration: UInt64) -> DisplayProjectionEnvelope {
    DisplayProjectionEnvelope(
        target: LogicalEndpointID(rawValue: "primary-screen"),
        bindingGeneration: generation(rawGeneration),
        snapshot: snapshot(1))
}

private let userActionResult = USBUserActionResult(
    kind: .openHostSession, operationNumber: 1, taskID: 1007, outcome: .succeeded)

/// Collect a stream's arrivals for polling assertions.
private final class StreamCollector<Element: Sendable>: @unchecked Sendable {
    private final class Buffer: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Element] = []
        func append(_ element: Element) { lock.withLock { stored.append(element) } }
        var values: [Element] { lock.withLock { stored } }
        func removeAll() { lock.withLock { stored.removeAll() } }
    }

    private let buffer: Buffer
    private let task: Task<Void, Never>

    init(_ stream: AsyncStream<Element>) {
        let buffer = Buffer()
        self.buffer = buffer
        task = Task {
            for await element in stream {
                buffer.append(element)
            }
        }
    }

    deinit { task.cancel() }

    var values: [Element] { buffer.values }
    func discardAll() { buffer.removeAll() }

    func waitUntilQuiet(quietMilliseconds: Int = 50) async {
        let initial = values.count
        // wait-exempt: a quiet period: no element has arrived for `quietMilliseconds`.
        for _ in 0..<quietMilliseconds where values.count == initial {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}
