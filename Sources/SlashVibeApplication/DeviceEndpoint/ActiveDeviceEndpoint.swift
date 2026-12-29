import Foundation
import SlashVibeDeviceProtocols

/// Simulated device endpoint: besides the four ports of transport, projection publishing, input diagnostics and plugin input, it adds one more takeover and yield driven by endpoint arbitration.
public protocol SimulatedEndpointLifecycle:
    ScreenRuntimeTransport, DisplayProjectionPort, ScreenInputDiagnosticsPort,
    DevicePluginInputSource, AnyObject, Sendable {
    /// Device facts of this endpoint; handed to the coordinator with the "ready" connection state on takeover.
    var deviceInfo: ScreenDeviceInfo { get }
    /// Becomes the current device endpoint. `bindingGeneration` is the binding generation of this takeover; all later upstream events carry it.
    func activate(bindingGeneration: EndpointBindingGeneration) async
    /// Yields the device service: later upstream events are dropped.
    func deactivate() async
}

/// The current device endpoint as the coordinator sees it. Which endpoint owns it is arbitrated by the device availability observer (ADR 0008 "device endpoint mutual exclusion"
/// decision); here we only forward according to the ruling: connection state, upstream events, input diagnostics and plugin input pass only for the current endpoint, downstream snapshots,
/// results written back to the device and diagnostic requests are routed to the current endpoint, and the commit receipts of both ends are merged. When the simulated device has never taken over, the real device's state,
/// events and generations pass through unchanged.
///
/// The real runtime does not see simulator takeovers. Reserve their numbers here so both
/// directions use one increasing sequence, including diagnostic and acknowledgement traffic.
public final class ActiveDeviceEndpoint:
    ScreenRuntimeTransport, DisplayProjectionPort, ScreenInputDiagnosticsPort,
    @unchecked Sendable
{
    public typealias Endpoint = DeviceServiceAvailabilityObserver.Endpoint

    public var inboundEvents: AsyncStream<ScreenInboundObservation> {
        inboundHub.subscribe(.bufferingOldest(1024))
    }

    public var connectionStates: AsyncStream<ScreenConnectionState> {
        connectionHub.subscribe(.bufferingNewest(1))
    }

    public var commits: AsyncStream<DisplayProjectionCommit> {
        commitHub.subscribe(.unbounded)
    }

    public var inputDiagnostics: AsyncStream<ScreenDebugInputDiagnosticsObservation> {
        diagnosticsHub.subscribe(.bufferingOldest(256))
    }

    public var pluginInputEvents: AsyncStream<DevicePluginDisplayInputEvent> {
        pluginInputHub.subscribe(.bufferingOldest(256))
    }

    public let supportsFragmentation: Bool
    public let supportsBidirectionalEvents: Bool

    private let real: any ScreenRuntimeTransport
    private let realPublisher: any DisplayProjectionPort
    private let realDiagnostics: any ScreenInputDiagnosticsPort
    private let route: EndpointRoute
    private let inboundHub = AsyncStreamFanout<ScreenInboundObservation>()
    private let connectionHub = AsyncStreamFanout<ScreenConnectionState>(retainsLatest: true)
    private let commitHub = AsyncStreamFanout<DisplayProjectionCommit>()
    private let diagnosticsHub = AsyncStreamFanout<ScreenDebugInputDiagnosticsObservation>()
    private let pluginInputHub = AsyncStreamFanout<DevicePluginDisplayInputEvent>()

    /// - Parameters:
    ///   - diagnostics: Source of the real device's input diagnostics.
    ///   - pluginInput: Source of the real device's plugin input; event numbers and input generations are already assigned by the device runtime.
    ///   - simulated: Simulated device endpoint; nil when the host does not provide a simulated device.
    public init(
        transport: any ScreenRuntimeTransport,
        projectionPublisher: any DisplayProjectionPort,
        diagnostics: any ScreenInputDiagnosticsPort,
        pluginInput: any DevicePluginInputSource,
        simulated: (any SimulatedEndpointLifecycle)? = nil
    ) {
        real = transport
        realPublisher = projectionPublisher
        realDiagnostics = diagnostics
        supportsFragmentation = transport.supportsFragmentation
        supportsBidirectionalEvents = transport.supportsBidirectionalEvents
        let inboundHub = inboundHub
        let connectionHub = connectionHub
        let commitHub = commitHub
        let diagnosticsHub = diagnosticsHub
        let pluginInputHub = pluginInputHub
        route = EndpointRoute(
            simulated: simulated, connections: connectionHub, inbound: inboundHub, diagnostics: diagnosticsHub,
            pluginInput: pluginInputHub)

        // Forwarding tasks are long-lived: the real device's streams stay alive across runtime restarts and only end on explicit close.
        // The simulated device's connection state is not forwarded from here; EndpointRoute emits it in order when endpoints switch.
        Task {
            for await state in transport.connectionStates {
                await route.realStateChanged(state)
            }
        }
        Task {
            for await observation in transport.inboundEvents {
                await route.realInbound(observation)
            }
        }
        Task {
            for await observation in diagnostics.inputDiagnostics {
                await route.realInputDiagnostics(observation)
            }
        }
        Task {
            for await event in pluginInput.pluginInputEvents {
                await route.realPluginInput(event)
            }
        }
        Task {
            for await commit in projectionPublisher.commits {
                if let mapped = await route.realCommit(commit) { commitHub.yield(mapped) }
            }
        }
        if let simulated {
            Task {
                for await observation in simulated.inboundEvents {
                    if await route.ownsSimulation(observation.bindingGeneration) { inboundHub.yield(observation) }
                }
            }
            Task {
                for await commit in simulated.commits {
                    if await route.activeEndpoint() == .simulator { commitHub.yield(commit) }
                }
            }
            Task {
                for await observation in simulated.inputDiagnostics {
                    if await route.ownsSimulation(observation.bindingGeneration) { diagnosticsHub.yield(observation) }
                }
            }
            // The simulated device gates its own input: it does not go upstream when it is not the current endpoint.
            Task {
                for await event in simulated.pluginInputEvents {
                    if await route.activeEndpoint() == .simulator { pluginInputHub.yield(event) }
                }
            }
        }
    }

    /// Connects the endpoint stream of the device availability observer; from then on it arbitrates which endpoint owns the device.
    public func follow(_ endpoints: AsyncStream<Endpoint?>) {
        let route = route
        Task {
            for await endpoint in endpoints {
                await route.endpointChanged(endpoint)
            }
        }
    }

    public func start() async {
        await real.start()
        await route.simulatedEndpoint()?.start()
    }

    public func stop() async {
        await real.stop()
        await route.simulatedEndpoint()?.stop()
    }

    public func sendInputCommand(_ input: ScreenInputEventKind) async throws {
        switch await route.activeEndpoint() {
        case .simulator:
            try await route.simulatedEndpoint()?.sendInputCommand(input)
        case .physicalDevice, nil:
            try await real.sendInputCommand(input)
        }
    }

    /// The physical Screen's own latest connection state, with the runtime's numbering, also while the simulated device
    /// holds the endpoint. nil until the runtime has published one.
    public var physicalScreenState: ScreenConnectionState? {
        get async { await route.latestRealState }
    }

    var simulatedDeviceHolds: Bool {
        get async { await route.activeEndpoint() == .simulator }
    }

    /// The number this endpoint gives the binding the runtime numbered `generation`, for a reply that skips the forwarded streams.
    /// nil while the simulated device holds the endpoint.
    func forwardedGeneration(_ generation: EndpointBindingGeneration) async -> EndpointBindingGeneration? {
        await route.forwarded(generation)
    }

    /// The reverse of `forwardedGeneration`, for a request that skips the forwarded streams.
    /// nil when `generation` is not a binding of the physical device.
    func runtimeGeneration(_ generation: EndpointBindingGeneration) async -> EndpointBindingGeneration? {
        guard case .real(let runtime) = await route.target(for: generation) else { return nil }
        return runtime
    }

    public func sendUserActionResult(
        _ result: USBUserActionResult,
        expectedGeneration: EndpointBindingGeneration
    ) async throws {
        switch await route.target(for: expectedGeneration) {
        case .simulated:
            try await route.simulatedEndpoint()?.sendUserActionResult(result, expectedGeneration: expectedGeneration)
        case .real(let generation):
            try await real.sendUserActionResult(result, expectedGeneration: generation)
        case .none:
            // Neither end recognizes this generation: it belongs to a binding that has already yielded, and the result has no device to be delivered to.
            break
        }
    }

    public func sendOtherDictationResult(
        _ result: USBOtherDictationResult,
        expectedGeneration: EndpointBindingGeneration
    ) async throws {
        switch await route.target(for: expectedGeneration) {
        case .simulated:
            try await route.simulatedEndpoint()?.sendOtherDictationResult(result, expectedGeneration: expectedGeneration)
        case .real(let generation):
            try await real.sendOtherDictationResult(result, expectedGeneration: generation)
        case .none:
            break
        }
    }

    public func publish(_ envelope: DisplayProjectionEnvelope) async -> DisplayProjectionReceipt {
        switch await route.target(for: envelope.bindingGeneration) {
        case .simulated:
            return await route.simulatedEndpoint()?.publish(envelope) ?? .unavailable
        case .real(let generation):
            return await realPublisher.publish(DisplayProjectionEnvelope(
                target: envelope.target,
                bindingGeneration: generation,
                connectionID: envelope.connectionID,
                snapshot: envelope.snapshot))
        case .none:
            return .superseded
        }
    }

    /// Only request from the current endpoint.
    public func requestInputDiagnostics() async throws {
        switch await route.activeEndpoint() {
        case .simulator:
            try await route.simulatedEndpoint()?.requestInputDiagnostics()
        case .physicalDevice, nil:
            try await realDiagnostics.requestInputDiagnostics()
        }
    }
}

/// Endpoint arbitration and generation conversion. Connection state is written to the coordinator only from here: the simulated device yielding and the real device taking over have a defined order.
private actor EndpointRoute {
    typealias Endpoint = DeviceServiceAvailabilityObserver.Endpoint

    /// Where a binding generation goes: the simulated device, the real device converted back to the runtime numbering, or a stale generation neither end recognizes.
    enum Target {
        case simulated
        case real(EndpointBindingGeneration)
        case none
    }

    private let simulated: (any SimulatedEndpointLifecycle)?
    private let connections: AsyncStreamFanout<ScreenConnectionState>
    private let inbound: AsyncStreamFanout<ScreenInboundObservation>
    private let diagnostics: AsyncStreamFanout<ScreenDebugInputDiagnosticsObservation>
    private let pluginInput: AsyncStreamFanout<DevicePluginDisplayInputEvent>

    private var active: Endpoint?
    private(set) var latestRealState: ScreenConnectionState?
    /// Remains a floor after deactivation. A late simulator result must never route to USB.
    private var simulatedGeneration = EndpointBindingGeneration.initial
    /// The largest binding generation already handed to the coordinator.
    private var highestGeneration = EndpointBindingGeneration.initial
    /// The offset by which real-device generations are shifted up; 0 when the simulated device has never taken over.
    private var realGenerationOffset: UInt64 = 0

    init(
        simulated: (any SimulatedEndpointLifecycle)?,
        connections: AsyncStreamFanout<ScreenConnectionState>,
        inbound: AsyncStreamFanout<ScreenInboundObservation>,
        diagnostics: AsyncStreamFanout<ScreenDebugInputDiagnosticsObservation>,
        pluginInput: AsyncStreamFanout<DevicePluginDisplayInputEvent>
    ) {
        self.simulated = simulated
        self.connections = connections
        self.inbound = inbound
        self.diagnostics = diagnostics
        self.pluginInput = pluginInput
    }

    func simulatedEndpoint() -> (any SimulatedEndpointLifecycle)? { simulated }

    func activeEndpoint() -> Endpoint? { active }

    func ownsSimulation(_ generation: EndpointBindingGeneration) -> Bool {
        active == .simulator && simulatedGeneration == generation
    }

    func endpointChanged(_ next: Endpoint?) async {
        let previous = active
        switch next {
        case .simulator:
            guard let simulated else { return }
            active = next
            let generation = highestGeneration.advanced()
            highestGeneration = generation
            // Raise the starting point of later real-device generations: when the real device returns with a small number from its runtime counter, it still sorts after this takeover.
            let realGeneration = latestRealState?.bindingGeneration ?? .initial
            if generation > realGeneration {
                realGenerationOffset = max(realGenerationOffset, generation.rawValue - realGeneration.rawValue)
            }
            simulatedGeneration = generation
            // Announce ready first, then let input through: all upstream events that arrive afterwards land on the ready endpoint.
            connections.yield(ScreenConnectionState(
                phase: .ready, deviceInfo: simulated.deviceInfo, bindingGeneration: generation))
            await simulated.activate(bindingGeneration: generation)
        case .physicalDevice, nil:
            if previous == .simulator {
                // Stop the simulated device's upstream first, then announce that it yields, and finally replay the real device's latest state.
                await simulated?.deactivate()
                connections.yield(ScreenConnectionState(
                    phase: .disconnected, bindingGeneration: simulatedGeneration))
            }
            active = next
            if next == .physicalDevice, let latestRealState {
                forwardReal(latestRealState)
            }
        }
    }

    func realStateChanged(_ state: ScreenConnectionState) {
        latestRealState = state
        // While the simulated device holds the takeover, the real device's state is not forwarded; once the real device is ready, arbitration switches the endpoint and the latest state is replayed then.
        guard active != .simulator else { return }
        forwardReal(state)
    }

    private func forwardReal(_ state: ScreenConnectionState) {
        var forwarded = state
        if let generation = state.bindingGeneration {
            // A temporarily degraded physical link can return ready without a new raw generation.
            if state.phase == .ready, rebased(generation) == simulatedGeneration, simulatedGeneration != .initial {
                realGenerationOffset += 1
            }
            let shifted = rebased(generation)
            guard shifted > simulatedGeneration else { return }
            forwarded.bindingGeneration = shifted
            highestGeneration = max(highestGeneration, shifted)
        }
        connections.yield(forwarded)
    }

    func realCommit(_ commit: DisplayProjectionCommit) -> DisplayProjectionCommit? {
        guard active != .simulator else { return nil }
        switch commit {
        case .applied(let generation, let number, let snapshot):
            guard rebased(generation) > simulatedGeneration else { return nil }
            return .applied(binding: rebased(generation), snapshotNumber: number, snapshot: snapshot)
        case .rejected(let generation, let sequence, let reason):
            guard rebased(generation) > simulatedGeneration else { return nil }
            return .rejected(binding: rebased(generation), sequence: sequence, reason: reason)
        }
    }

    func realInbound(_ observation: ScreenInboundObservation) {
        guard active != .simulator, rebased(observation.bindingGeneration) > simulatedGeneration else { return }
        inbound.yield(ScreenInboundObservation(
            event: observation.event,
            bindingGeneration: rebased(observation.bindingGeneration)))
    }

    func realInputDiagnostics(_ observation: ScreenDebugInputDiagnosticsObservation) {
        guard active != .simulator, rebased(observation.bindingGeneration) > simulatedGeneration else { return }
        diagnostics.yield(ScreenDebugInputDiagnosticsObservation(
            diagnostics: observation.diagnostics,
            bindingGeneration: rebased(observation.bindingGeneration)))
    }

    func realPluginInput(_ event: DevicePluginDisplayInputEvent) {
        guard active != .simulator else { return }
        pluginInput.yield(event)
    }

    func forwarded(_ generation: EndpointBindingGeneration) -> EndpointBindingGeneration? {
        guard active != .simulator, rebased(generation) > simulatedGeneration else { return nil }
        return rebased(generation)
    }

    /// Converts the real device's connection generation to the one the coordinator sees; shared by connection state, upstream events and input diagnostics.
    private func rebased(_ generation: EndpointBindingGeneration) -> EndpointBindingGeneration {
        EndpointBindingGeneration(rawValue: generation.rawValue &+ realGenerationOffset)
    }

    /// Which end a binding generation belongs to; if it belongs to the real device, convert it back to the runtime's own numbering.
    func target(for generation: EndpointBindingGeneration) -> Target {
        if active == .simulator { return generation == simulatedGeneration ? .simulated : .none }
        guard generation > simulatedGeneration, generation.rawValue > realGenerationOffset else { return .none }
        return .real(EndpointBindingGeneration(rawValue: generation.rawValue - realGenerationOffset))
    }
}
