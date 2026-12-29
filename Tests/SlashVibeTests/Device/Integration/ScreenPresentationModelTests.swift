import Combine
import Foundation
import SlashVibeApplication
import SlashVibeDeviceProtocols
import Testing
@testable import SlashVibeApp

@MainActor
@Suite
struct ScreenPresentationModelTests {
    @Test(.bug(id: "screen-connection-replay-after-ui-stall",
               "A busy window must not flash an old disconnect after the replacement device is already ready"))
    func openingShowsTheCurrentConnectionAndRedrawingSkipsAnObsoleteDisconnect() async throws {
        let transport = ConnectionTransport()
        let device = SimulatedDevice(renderer: nil)
        let coordinator = ScreenCoordinator(
            voiceCoordinator: IdleVoiceState(), transport: transport,
            projectionPublisher: device, endpointStore: DeviceEndpointStore())
        let first = EndpointBindingGeneration(rawValue: 1)
        let connecting = ScreenConnectionState(phase: .connecting, bindingGeneration: first)
        let ready = ScreenConnectionState(phase: .ready, deviceInfo: device.deviceInfo, bindingGeneration: first)
        let disconnected = ScreenConnectionState(phase: .disconnected, bindingGeneration: first)
        let replacement = ScreenConnectionState(
            phase: .ready, deviceInfo: device.deviceInfo, bindingGeneration: first.advanced())

        await coordinator.start()
        try await withTeardown({ await coordinator.stop() }) {
            transport.connections.yield(connecting)
            try #require(await eventuallyHolds { coordinator.snapshot.connectionState == connecting })
            let model = ScreenPresentationModel(coordinator: coordinator)
            var displayed: [ScreenConnectionState] = []
            let observation = model.$connectionState.sink { displayed.append($0) }
            defer { observation.cancel() }
            #expect(displayed == [connecting])

            // Establish that the window is listening before blocking its next redraw.
            transport.connections.yield(ready)
            try #require(await eventuallyHolds { await model.connectionState == ready })
            try #require(appliedWhileBlocked(disconnected, on: transport, by: coordinator))
            try #require(appliedWhileBlocked(replacement, on: transport, by: coordinator))
            #expect(displayed == [connecting, ready])

            try #require(await eventuallyHolds { await model.connectionState == replacement })
            #expect(displayed == [connecting, ready, replacement])
        }
    }

    /// Wait synchronously on the UI thread until the device has published this
    /// change. Each transition must reach the coordinator during the same stall.
    private func appliedWhileBlocked(
        _ state: ScreenConnectionState, on transport: ConnectionTransport, by coordinator: ScreenCoordinator
    ) -> Bool {
        let published = DispatchSemaphore(value: 0)
        let snapshots = coordinator.makeSnapshotStream()
        let reader = Task.detached {
            for await snapshot in snapshots where snapshot.connectionState == state {
                published.signal()
                return
            }
        }
        defer { reader.cancel() }
        transport.connections.yield(state)
        return published.wait(timeout: .now() + 2) == .success
    }
}

private struct ConnectionTransport: ScreenRuntimeTransport {
    private let states = AsyncStream<ScreenConnectionState>.makeStream()
    var connectionStates: AsyncStream<ScreenConnectionState> { states.stream }
    var connections: AsyncStream<ScreenConnectionState>.Continuation { states.continuation }
    let inboundEvents = AsyncStream<ScreenInboundObservation> { $0.finish() }
    let supportsFragmentation = true
    let supportsBidirectionalEvents = true

    func start() async {}
    func stop() async {}
    func sendInputCommand(_ input: ScreenInputEventKind) async throws {}
    func sendUserActionResult(_ result: USBUserActionResult, expectedGeneration: EndpointBindingGeneration) async throws {}
    func sendOtherDictationResult(_ result: USBOtherDictationResult, expectedGeneration: EndpointBindingGeneration) async throws {}
}
