import AppKit
import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols
import Testing
@testable import SlashVibeInfrastructure
@testable import SlashVibeDeviceClient

@Suite
@MainActor
struct HostDisplayPowerPipelineTests {
    @Test
    func workspacePowerReachesTheRelayAndIsReplayedOnTheNewConnection() async throws {
        let workspace = NotificationCenter()
        let (states, connection) = AsyncStream.makeStream(
            of: ScreenConnectionState.self, bufferingPolicy: .bufferingNewest(16))
        let recorded = DisplayPowerDeliveries()
        let relay = DeviceRuntimeIPCHostStateRelay(connectionStates: states) { state, generation in
            await recorded.append(state, generation)
        }
        let monitor = HostDisplayPowerMonitor(workspaceNotifications: workspace,
            applicationNotifications: NotificationCenter(), readState: { .awake },
            onChange: { relay.update($0) })
        relay.start()
        monitor.start()
        defer { monitor.stop(); relay.stop(); connection.finish() }
        connection.yield(.init(phase: .ready, bindingGeneration: .init(rawValue: 1)))
        try #require(await eventuallyHolds { await recorded.values.count == 1 })
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        try #require(await eventuallyHolds { await recorded.values.count == 2 })
        connection.yield(.disconnected)
        connection.yield(.init(phase: .ready, bindingGeneration: .init(rawValue: 2)))
        try #require(await eventuallyHolds { await recorded.values.count == 3 })
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        try #require(await eventuallyHolds { await recorded.values.count == 4 })
        let deliveries = await recorded.values
        #expect(deliveries.map(\.0) == [.awake, .asleep, .asleep, .awake])
        #expect(deliveries.map(\.1.rawValue) == [1, 1, 2, 2])
    }
}

private actor DisplayPowerDeliveries {
    private(set) var values: [(HostDisplayPowerState, EndpointBindingGeneration)] = []

    func append(_ state: HostDisplayPowerState, _ generation: EndpointBindingGeneration) {
        values.append((state, generation))
    }
}
