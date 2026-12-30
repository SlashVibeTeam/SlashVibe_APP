import Foundation
@testable import SlashVibeApplication
@testable import SlashVibeDeviceProtocols
import SlashVibeDomain
@testable import SlashVibeInfrastructure
import Testing
@testable import SlashVibeDeviceClient

/// A receiver update on a host with a simulated device, which takes the endpoint whenever the physical Screen is not
/// ready, an update session included.
@MainActor
@Suite
struct MicFirmwareSimulatedDeviceTests {
    @Test
    func theRecordNamesThePhysicalScreenWhileTheSimulatedDeviceHoldsTheEndpoint() async throws {
        let fixture = try MicImageFixture(target: .rx)
        defer { fixture.remove() }
        let journal = MicJournalDouble()
        let bench = SimulatedTakeoverBench(session: MicSessionDouble(staysOld: true), journal: journal)
        defer { bench.close() }
        await bench.physicalScreen(.ready, generation: 1)
        await bench.physicalScreen(.degraded, generation: 2)

        // Left unconfirmed, so the record stays to be looked at.
        await #expect(throws: (any Error).self) {
            try await bench.device.install(target: .rx, imageURL: fixture.image)
        }

        #expect(await journal.pending?.screenIdentity?.rawValue == testScreenIdentity)
    }

    @Test(arguments: [ScreenConnectionPhase.degraded, .connecting, .disconnected])
    func aResultStaysUnknownWhileTheScreenItNamesIsNotReady(phase: ScreenConnectionPhase) async throws {
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(.rx))
        let peripherals = LightQueriesDouble(revisions: [pendingMicRevision])
        let bench = SimulatedTakeoverBench(session: MicSessionDouble(), journal: journal, lightQueries: peripherals)
        defer { bench.close() }
        await bench.physicalScreen(.ready, generation: 1)
        await bench.physicalScreen(phase, generation: 2)

        let checked = try await bench.device.status(target: .rx)

        #expect(checked.phase == .outcomeUnknown)
        #expect(checked.failure?.requiresReconciliation == true)
        #expect(checked.failure?.keepsUnattributedRecord != true)
        #expect(await peripherals.queries == 0)
        #expect(await journal.pending == pendingMicRecord(.rx))
    }

    @Test
    func anExplicitReconcileOfThePhysicalScreenIsNotRefused() async throws {
        let journal = MicJournalDouble()
        try await journal.reserve(pendingMicRecord(.rx))
        let bench = SimulatedTakeoverBench(
            session: MicSessionDouble(initialRevision: pendingMicRevision), journal: journal)
        defer { bench.close() }
        await bench.physicalScreen(.ready, generation: 1)
        await bench.physicalScreen(.degraded, generation: 2)

        _ = try await bench.device.reconcile(target: .rx)

        #expect(await journal.pending == nil)
    }
}

/// The update coordinator beside the real endpoint arbitration, wired as the app wires them.
@MainActor
private final class SimulatedTakeoverBench {
    let device: DeviceFirmwareUpdateCoordinator
    private let real = RuntimeTransportDouble()
    private let endpoint: ActiveDeviceEndpoint
    private let arbitration = AsyncStream<DeviceServiceAvailabilityObserver.Endpoint?>.makeStream()
    private let store = DeviceEndpointStore()
    private let registryFeed: Task<Void, Never>

    init(session: MicSessionDouble, journal: MicJournalDouble,
         lightQueries: LightQueriesDouble = LightQueriesDouble()) {
        let endpoint = ActiveDeviceEndpoint(
            transport: real, projectionPublisher: ProjectionPortDouble(), diagnostics: real, pluginInput: real,
            simulated: SimulatedEndpointDouble())
        self.endpoint = endpoint
        endpoint.follow(arbitration.stream)
        registryFeed = Task { [store, states = endpoint.connectionStates] in
            for await state in states {
                store.ingestScreenConnectionState(state)
            }
        }
        let screen = ScreenFirmwareUpdateCoordinator(
            transfer: UnusedScreenTransfer(), deviceInspector: UnusedScreenInspector(),
            activationJournal: EmptyScreenJournal(), validatePeripheralActivation: {})
        device = DeviceFirmwareUpdateCoordinator(
            screen: screen, controller: ReadyController(),
            screenInspector: ESP32P4FirmwareImageInspector(
                policy: .init(maximumImageSize: 5 * 1024 * 1024, allowedProjectNames: ["lvgl_demo_v9"])),
            micInspector: TXRXFirmwareImageInspector(), provider: session, journal: journal,
            lightQueries: lightQueries,
            physicalScreenState: { [endpoint] in await endpoint.physicalScreenState },
            isVoiceBusy: { false }, stableDuration: .zero,
            confirmationTimeout: { _ in .milliseconds(20) }, confirmationPollInterval: .milliseconds(5))
    }

    func close() { registryFeed.cancel() }

    /// The runtime publishes the Screen's state, then the endpoint follows the availability observer's ruling on it.
    func physicalScreen(_ phase: ScreenConnectionPhase, generation: UInt64) async {
        let number = EndpointBindingGeneration(rawValue: generation)
        real.connections.continuation.yield(ScreenConnectionState(
            phase: phase,
            deviceInfo: phase == .ready ? ScreenDeviceInfo(
                deviceID: "SlashVibe-P4", firmwareVersion: "test", taskCapacity: 1, supportsInputReturn: true) : nil,
            bindingGeneration: number,
            deviceInstanceIdentity: phase == .disconnected ? nil : .init(rawValue: testScreenIdentity)))
        let status: DeviceEndpointStatus = switch phase {
        case .ready: .ready
        case .degraded: .degraded
        case .connecting: .connecting
        default: .disconnected
        }
        await eventuallyHolds("the Screen is \(status)") { [self] in await registry?.status == status }
        let next = DeviceServiceAvailabilityObserver.activeEndpoint(
            physicalDeviceReady: phase == .ready, simulatorPresent: true)
        arbitration.continuation.yield(next)
        if next == .simulator {
            // The registry now shows the simulated device, which has no identity.
            await eventuallyHolds("the simulated device holds the endpoint") { [self] in
                let shown = await registry
                return shown?.status == .ready && shown?.descriptor.deviceInstanceIdentity == nil
            }
        }
    }

    private var registry: DeviceEndpointSnapshot? {
        store.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]
    }
}
