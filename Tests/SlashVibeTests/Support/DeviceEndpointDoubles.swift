import Foundation
import SlashVibeApplication
import SlashVibeDeviceProtocols

// The ports `ActiveDeviceEndpoint` arbitrates between, shared by the suites that assemble it.

/// Stand-in for the real-device runtime port: state, upstream events, input diagnostics and plugin input are fed by the test, and received requests are recorded.
final class RuntimeTransportDouble: ScreenRuntimeTransport, ScreenInputDiagnosticsPort,
    DevicePluginInputSource, @unchecked Sendable {
    let inbound = AsyncStream<ScreenInboundObservation>.makeStream()
    let connections = AsyncStream<ScreenConnectionState>.makeStream()
    let diagnostics = AsyncStream<ScreenDebugInputDiagnosticsObservation>.makeStream()
    let pluginInput = AsyncStream<DevicePluginDisplayInputEvent>.makeStream()
    var inboundEvents: AsyncStream<ScreenInboundObservation> { inbound.stream }
    /// Pulled one at a time: the consumer asks for the next state only after it has handled the previous one.
    var connectionStates: AsyncStream<ScreenConnectionState> {
        let states = connections.stream
        return AsyncStream(unfolding: { [weak self] in
            self?.countConnectionDemand()
            var iterator = states.makeAsyncIterator()
            return await iterator.next()
        })
    }
    var handledConnectionStates: Int { lock.withLock { max(0, storedConnectionDemands - 1) } }
    private func countConnectionDemand() { lock.withLock { storedConnectionDemands += 1 } }
    var inputDiagnostics: AsyncStream<ScreenDebugInputDiagnosticsObservation> { diagnostics.stream }
    var pluginInputEvents: AsyncStream<DevicePluginDisplayInputEvent> { pluginInput.stream }
    let supportsFragmentation = true
    let supportsBidirectionalEvents = true
    private let lock = NSLock()
    private var storedUserActionGenerations: [EndpointBindingGeneration] = []
    private var storedDiagnosticRequests = 0
    private var storedConnectionDemands = 0
    var userActionGenerations: [EndpointBindingGeneration] { lock.withLock { storedUserActionGenerations } }
    var diagnosticRequests: Int { lock.withLock { storedDiagnosticRequests } }

    func requestInputDiagnostics() async throws {
        lock.withLock { storedDiagnosticRequests += 1 }
    }

    func start() async {}
    func stop() async {}
    func sendInputCommand(_ input: ScreenInputEventKind) async throws {}
    func sendUserActionResult(
        _ result: USBUserActionResult, expectedGeneration: EndpointBindingGeneration
    ) async throws {
        lock.withLock { storedUserActionGenerations.append(expectedGeneration) }
    }
    func sendOtherDictationResult(
        _ result: USBOtherDictationResult, expectedGeneration: EndpointBindingGeneration
    ) async throws {}
}

final class ProjectionPortDouble: DisplayProjectionPort, @unchecked Sendable {
    private let lock = NSLock()
    private var storedGenerations: [UInt64] = []
    let commits = AsyncStream<DisplayProjectionCommit>.makeStream().stream
    var generations: [UInt64] { lock.withLock { storedGenerations } }

    func publish(_ envelope: DisplayProjectionEnvelope) async -> DisplayProjectionReceipt {
        lock.withLock { storedGenerations.append(envelope.bindingGeneration.rawValue) }
        return .submitted
    }
}

/// Stand-in for the simulated-device endpoint: records the generation given by the arbiter; upstream events, commit receipts, input diagnostics and plugin input are fed by the test.
final class SimulatedEndpointDouble: SimulatedEndpointLifecycle, @unchecked Sendable {
    let inbound = AsyncStream<ScreenInboundObservation>.makeStream()
    let commitSource = AsyncStream<DisplayProjectionCommit>.makeStream()
    let diagnostics = AsyncStream<ScreenDebugInputDiagnosticsObservation>.makeStream()
    let pluginInput = AsyncStream<DevicePluginDisplayInputEvent>.makeStream()
    private let connectionHub = EndpointStreamFanout<ScreenConnectionState>()
    var inboundEvents: AsyncStream<ScreenInboundObservation> { inbound.stream }
    var connectionStates: AsyncStream<ScreenConnectionState> { connectionHub.subscribe(.bufferingNewest(1)) }
    var commits: AsyncStream<DisplayProjectionCommit> { commitSource.stream }
    var inputDiagnostics: AsyncStream<ScreenDebugInputDiagnosticsObservation> { diagnostics.stream }
    var pluginInputEvents: AsyncStream<DevicePluginDisplayInputEvent> { pluginInput.stream }
    private let lock = NSLock()
    private var storedGeneration: EndpointBindingGeneration?
    private var storedEnvelopes: [DisplayProjectionEnvelope] = []
    private var storedDiagnosticRequests = 0
    var bindingGeneration: EndpointBindingGeneration? { lock.withLock { storedGeneration } }
    var published: [DisplayProjectionEnvelope] { lock.withLock { storedEnvelopes } }
    var diagnosticRequests: Int { lock.withLock { storedDiagnosticRequests } }

    func activate(bindingGeneration: EndpointBindingGeneration) async {
        lock.withLock { storedGeneration = bindingGeneration }
    }

    func deactivate() async {
        lock.withLock { storedGeneration = nil }
    }

    func requestInputDiagnostics() async throws {
        lock.withLock { storedDiagnosticRequests += 1 }
    }
    let deviceInfo = ScreenDeviceInfo(
        deviceID: "SlashVibe-Simulator", firmwareVersion: "mirror", taskCapacity: 32, transportKind: .loopback,
        supportsInputReturn: true, supportsSemanticInteraction: true)
    let supportsFragmentation = false
    let supportsBidirectionalEvents = true

    func start() async {}
    func stop() async {}
    func sendInputCommand(_ input: ScreenInputEventKind) async throws {}
    func sendUserActionResult(
        _ result: USBUserActionResult, expectedGeneration: EndpointBindingGeneration
    ) async throws {}
    func sendOtherDictationResult(
        _ result: USBOtherDictationResult, expectedGeneration: EndpointBindingGeneration
    ) async throws {}
    func publish(_ envelope: DisplayProjectionEnvelope) async -> DisplayProjectionReceipt {
        lock.withLock { storedEnvelopes.append(envelope) }
        return .submitted
    }
}
