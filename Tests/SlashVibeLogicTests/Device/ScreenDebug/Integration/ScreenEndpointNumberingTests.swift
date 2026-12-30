@testable import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceProtocols
import Testing

/// Once the simulated device has held the endpoint, the registry's binding generations run ahead of the helper's.
/// The endpoint, the registry and both coordinators are real; the helper behind the LED and battery ports is a double
/// that answers with a generation of its own counter.
@MainActor
@Suite
struct ScreenEndpointNumberingTests {
    @Test(.bug(id: "tx-battery-dropped-after-simulated-device",
               "after the simulated device had held the endpoint, every TX battery read was dropped"))
    func theBatteryIsReadAfterTheSimulatedDevice() async {
        let bench = Bench()
        await bench.connect(3, percent: 42)
        await eventuallyHolds("the battery is read on the first connection") {
            await bench.battery.snapshot.power?.percent == 42
        }

        await bench.simulatedDeviceTakesOver()
        await bench.physicalScreenReturns(4, percent: 77)

        await eventuallyHolds("the battery is read after the simulated device") {
            await bench.battery.snapshot.power?.percent == 77
        }
        #expect(bench.battery.snapshot.state == .available)
    }

    @Test(.bug(id: "screen-led-disconnected-after-simulated-device",
               "after the simulated device had held the endpoint, the Screen LED showed disconnected and could not be set"))
    func theLEDIsReadAndSetAfterTheSimulatedDevice() async {
        let bench = Bench()
        await bench.connect(3)
        let led = bench.makeLED()
        led.appear()
        await eventuallyHolds("the LED is read on the first connection") {
            await led.snapshot == ScreenLEDSnapshot(state: .available, enabled: false)
        }
        let readsBefore = await bench.helper.ledRequests

        await bench.simulatedDeviceTakesOver()
        await bench.physicalScreenReturns(4)

        await eventuallyHolds("the LED is read after the simulated device") {
            let reads = await bench.helper.ledRequests
            let snapshot = await led.snapshot
            return reads > readsBefore && snapshot == ScreenLEDSnapshot(state: .available, enabled: false)
        }
        led.setEnabled(true)
        await eventuallyHolds("the LED is set") {
            await led.snapshot == ScreenLEDSnapshot(state: .available, enabled: true)
        }
        led.disappear()
    }

    @Test(.bug(id: "screen-led-request-reaches-helper-under-simulated-device",
               "the LED of the unused physical Screen was read while the simulated device held the endpoint"))
    func theLEDIsNotRequestedWhileTheSimulatedDeviceHoldsTheScreen() async {
        let bench = Bench()
        await bench.connect(3)
        await bench.simulatedDeviceTakesOver()
        let led = bench.makeLED()

        led.appear()

        await eventuallyHolds("the LED shows disconnected") {
            await led.snapshot.state == .disconnected
        }
        #expect(await bench.helper.ledRequests == 0)
        led.disappear()
    }
}

@MainActor
private final class Bench {
    let helper = HelperDouble()
    let battery: TXPowerCoordinator
    private let real = RuntimeTransportDouble()
    private let endpoint: ActiveDeviceEndpoint
    private let arbitration = AsyncStream<DeviceServiceAvailabilityObserver.Endpoint?>.makeStream()
    private let store = DeviceEndpointStore()
    private let registryFeed: Task<Void, Never>

    private var screen: DeviceEndpointSnapshot? { store.endpointState.screen }

    init() {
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
        battery = TXPowerCoordinator(reader: endpoint.renumbering(helper), endpoints: store)
    }

    deinit { registryFeed.cancel() }

    func makeLED() -> ScreenLEDCoordinator {
        ScreenLEDCoordinator(port: endpoint.renumbering(helper), endpoints: store)
    }

    /// The helper opens a connection with `generation` of its own counter and the Screen binds on it.
    func connect(_ generation: UInt64, percent: UInt8 = 42) async {
        await helper.connected(generation, percent: percent)
        let previous = screen?.bindingGeneration
        real.connections.continuation.yield(ScreenConnectionState(
            phase: .ready,
            deviceInfo: ScreenDeviceInfo(
                deviceID: "SlashVibe-AABB", firmwareVersion: "test", taskCapacity: 32, transportKind: .cdc,
                supportsInputReturn: true, supportsSemanticInteraction: true),
            bindingGeneration: .init(rawValue: generation)))
        await eventuallyHolds("the Screen binds on connection \(generation)") { [self] in
            let now = await screen
            return now?.status == .ready && now?.bindingGeneration != previous
        }
    }

    /// The link to the physical Screen drops to degraded and the simulated device stands in for it.
    func simulatedDeviceTakesOver() async {
        real.connections.continuation.yield(ScreenConnectionState(
            phase: .degraded, bindingGeneration: .init(rawValue: 3)))
        await eventuallyHolds("the Screen is degraded") { [self] in await screen?.status == .degraded }
        arbitration.continuation.yield(.simulator)
        await eventuallyHolds("the simulated device is ready") { [self] in await screen?.status == .ready }
    }

    func physicalScreenReturns(_ generation: UInt64, percent: UInt8 = 42) async {
        arbitration.continuation.yield(.physicalDevice)
        await connect(generation, percent: percent)
    }
}

/// The device helper behind the LED and battery ports. A reply carries the generation the helper had when asked.
private actor HelperDouble: ScreenLEDPort, TXBatterySource {
    private(set) var ledRequests = 0
    private var generation = EndpointBindingGeneration.initial
    private var percent: UInt8 = 0
    private var isLEDOn = false

    func connected(_ generation: UInt64, percent: UInt8) {
        self.generation = .init(rawValue: generation)
        self.percent = percent
    }

    func requestLED(enabled: Bool?) -> ScreenLEDObservation {
        ledRequests += 1
        if let enabled { isLEDOn = enabled }
        return ScreenLEDObservation(enabled: isLEDOn, bindingGeneration: generation)
    }

    func readTXBattery() -> TXBatteryObservation {
        TXBatteryObservation(
            battery: USBTXBattery(
                freshness: .fresh, isValid: true, percent: percent, isCharging: false, hasExternalPower: false,
                ageMilliseconds: 0),
            bindingGeneration: generation)
    }
}
