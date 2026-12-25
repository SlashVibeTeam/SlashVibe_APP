import Combine
import Foundation
@testable import SlashVibeApplication
import SlashVibeDomain
import SlashVibeDeviceProtocols
import Testing

/// The Screen comes back on a new connection, after which the registry's binding generations run ahead of the helper's.
/// The endpoint, the registry and both coordinators are real; the helper behind the LED and battery ports is a double
/// that answers with a generation of its own counter.
@MainActor
@Suite
struct ScreenEndpointNumberingTests {
    enum Comeback: CaseIterable, Sendable {
        case restartedHelper, afterTheSimulatedDevice
    }

    enum StaleReply: CaseIterable, Sendable {
        case inFlightAcrossTheRestart, numberedBeforeTheRestart
    }

    enum OldReadEnding: CaseIterable, Sendable {
        case lateReply, failure, cancelledByItsCaller
    }

    @Test(.bug(id: "tx-battery-dropped-after-screen-comeback",
               "after a helper restart or the simulated device, the first TX battery read was dropped"),
          arguments: Comeback.allCases)
    func theBatteryIsReadAfterTheScreenComesBack(comeback: Comeback) async {
        let bench = Bench()
        await bench.connect(3, percent: 42)
        await eventuallyHolds("the battery is read on the first connection") {
            await bench.battery.snapshot.power?.percent == 42
        }

        await bench.comeBack(comeback, percent: 77)

        await eventuallyHolds("the battery is read after the comeback") {
            await bench.battery.snapshot.power?.percent == 77
        }
        #expect(bench.battery.snapshot.state == .available)
    }

    @Test(.bug(id: "screen-led-disconnected-after-screen-comeback",
               "after a helper restart or the simulated device, the Screen LED showed disconnected and could not be set"),
          arguments: Comeback.allCases)
    func theLEDIsReadAndSetAfterTheScreenComesBack(comeback: Comeback) async {
        let bench = Bench()
        await bench.connect(3)
        bench.led.appear()
        await eventuallyHolds("the LED is read on the first connection") {
            await bench.led.snapshot == ScreenLEDSnapshot(state: .available, enabled: false)
        }
        let readsBefore = await bench.helper.ledRequests

        await bench.comeBack(comeback)

        await eventuallyHolds("the LED is read after the comeback") {
            let reads = await bench.helper.ledRequests
            let snapshot = await bench.led.snapshot
            return reads > readsBefore && snapshot == ScreenLEDSnapshot(state: .available, enabled: false)
        }
        await bench.led.request(enabled: true)
        #expect(bench.led.snapshot == ScreenLEDSnapshot(state: .available, enabled: true))
    }

    @Test(.bug(id: "screen-led-request-reaches-helper-under-simulated-device",
               "the LED of the unused physical Screen was read and set while the simulated device held the endpoint"))
    func theLEDIsNotRequestedWhileTheSimulatedDeviceHoldsTheScreen() async {
        let bench = Bench()
        await bench.connect(3)
        await bench.simulatedDeviceTakesOver(reported: true)
        bench.led.connectionChanged()

        await bench.led.request(enabled: nil)
        #expect(bench.led.snapshot == ScreenLEDSnapshot(state: .disconnected))
        await bench.led.request(enabled: true)
        #expect(bench.led.snapshot == ScreenLEDSnapshot(state: .disconnected))

        #expect(await bench.helper.ledRequests == 0)
    }

    @Test(.bug(id: "tx-battery-of-physical-screen-shown-for-simulated-device",
               "a physical reply numbered like the simulated device's binding was shown as that device's battery"))
    func aPhysicalBatteryReplyIsNotShownWhileTheSimulatedDeviceHoldsTheScreen() async {
        let bench = Bench()
        await bench.connect(3, percent: 42)
        await eventuallyHolds { await bench.battery.snapshot.power?.percent == 42 }
        // The loopback report that stops reads altogether comes from the Screen coordinator and can lag the registry.
        await bench.simulatedDeviceTakesOver(reported: false)
        // The physical Screen reconnects behind the simulated one, and the helper's next number is that binding's.
        await bench.helper.connected(4, percent: 77)
        #expect(bench.screen?.bindingGeneration == EndpointBindingGeneration(rawValue: 4))

        await bench.readBattery()

        #expect(bench.battery.snapshot.power == nil)
    }

    @Test(.bug(id: "tx-battery-not-read-after-rebind-during-read",
               "a Screen that reconnected while a battery read was in flight kept showing no battery or the old read's failure"),
          arguments: OldReadEnding.allCases)
    func theNewConnectionsBatteryIsReadOnceTheOldReadEnds(ending: OldReadEnding) async {
        let bench = Bench()
        await bench.connect(1, percent: 42)
        await eventuallyHolds("the battery is read on the first connection") {
            await bench.battery.snapshot.power?.percent == 42
        }
        await bench.helper.connected(1, percent: 55)
        await bench.helper.hold()
        let oldRead = Task { await bench.battery.load() }
        await eventuallyHolds("the old read is with the helper") { await bench.helper.batteryReads == 2 }
        // A restarted helper counts from 1 again: the old reply carries the new connection's number.
        await bench.helper.connected(1, percent: 77)
        await bench.restartHelper()
        await eventuallyHolds("the coordinator has seen the new binding") {
            await bench.battery.snapshot.state == .unknown
        }
        var published: [TXPowerSnapshot] = []
        let recording = bench.battery.$snapshot.sink { published.append($0) }
        defer { recording.cancel() }

        switch ending {
        case .lateReply:
            await bench.helper.release()
        case .failure:
            await bench.helper.release(throwing: ScreenDebugCommandError.failed("timeout"))
        case .cancelledByItsCaller:
            oldRead.cancel()
            await bench.helper.release()
        }
        await oldRead.value

        await eventuallyHolds("the new connection's battery is shown") {
            await bench.battery.snapshot.power?.percent == 77
        }
        #expect(bench.battery.snapshot.state == .available)
        #expect(!published.contains { $0.power?.percent == 55 })
        #expect(!published.contains { $0.state == .queryFailed })
    }

    @Test(arguments: StaleReply.allCases)
    func aReplyFromBeforeAHelperRestartIsNotShown(reply: StaleReply) async {
        let bench = Bench()

        switch reply {
        case .inFlightAcrossTheRestart:
            await bench.connect(1)
            bench.led.connectionChanged()
            await bench.helper.hold()
            let ledRead = Task { await bench.led.request(enabled: nil) }
            await eventuallyHolds("the LED read is with the helper") { await bench.helper.ledRequests == 1 }
            await bench.restartHelper()
            await bench.helper.release()
            await ledRead.value
        case .numberedBeforeTheRestart:
            await bench.connect(3, percent: 42)
            await eventuallyHolds { await bench.battery.snapshot.power?.percent == 42 }
            // The helper double is left on its old number.
            await bench.restartHelper()
            await bench.readBattery()
            #expect(bench.battery.snapshot.power == nil)
            await bench.led.request(enabled: nil)
        }

        #expect(bench.led.snapshot.state != .available)
        #expect(bench.led.snapshot.enabled == nil)
    }
}

@MainActor
private final class Bench {
    let helper = HelperDouble()
    let battery: TXPowerCoordinator
    let led: ScreenLEDCoordinator
    private let loopback = LoopbackReport()
    private let real = RuntimeTransportDouble()
    private let endpoint: ActiveDeviceEndpoint
    private let arbitration = AsyncStream<DeviceServiceAvailabilityObserver.Endpoint?>.makeStream()
    private let store = DeviceEndpointStore()
    private let registryFeed: Task<Void, Never>

    var screen: DeviceEndpointSnapshot? {
        store.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID]
    }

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
        let currentScreenEndpoint: @Sendable () async -> DeviceEndpointSnapshot? = { [store] in
            await endpoint.runtimeScreenEndpoint(
                await store.endpointRegistry[DeviceEndpointStore.primaryScreenEndpointID])
        }
        battery = TXPowerCoordinator(
            reader: helper, endpoints: store, currentScreenEndpoint: currentScreenEndpoint,
            isSimulatedEndpoint: { [loopback] in loopback.isReported })
        led = ScreenLEDCoordinator(port: helper, endpoints: store, currentScreenEndpoint: currentScreenEndpoint)
    }

    deinit { registryFeed.cancel() }

    /// The helper opens a connection with `generation` of its own counter and the Screen binds on it.
    func connect(_ generation: UInt64, percent: UInt8 = 42) async {
        await helper.connected(generation, percent: percent)
        await bind(generation)
    }

    /// The connection state alone: the helper double keeps answering with the number it had.
    private func bind(_ generation: UInt64) async {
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

    private func screenIs(_ status: DeviceEndpointStatus) async {
        await eventuallyHolds("the Screen is \(status)") { [self] in await screen?.status == status }
    }

    /// A new helper process takes over, counting from 1.
    func restartHelper() async {
        real.connections.continuation.yield(.disconnected)
        await screenIs(.disconnected)
        await bind(1)
    }

    func simulatedDeviceTakesOver(reported: Bool) async {
        real.connections.continuation.yield(ScreenConnectionState(
            phase: .degraded, bindingGeneration: .init(rawValue: 3)))
        await screenIs(.degraded)
        loopback.isReported = reported
        arbitration.continuation.yield(.simulator)
        await screenIs(.ready)
    }

    func comeBack(_ comeback: ScreenEndpointNumberingTests.Comeback, percent: UInt8 = 42) async {
        switch comeback {
        case .restartedHelper:
            await helper.connected(1, percent: percent)
            await restartHelper()
        case .afterTheSimulatedDevice:
            await simulatedDeviceTakesOver(reported: true)
            await helper.connected(4, percent: percent)
            loopback.isReported = false
            arbitration.continuation.yield(.physicalDevice)
            await bind(4)
        }
    }

    /// A read is skipped while another is in flight, so ask until one reaches the helper.
    func readBattery() async {
        await eventuallyHolds("the battery is read from the helper") { [self] in
            let before = await helper.batteryReads
            await battery.load()
            return await helper.batteryReads > before
        }
    }
}

@MainActor
private final class LoopbackReport {
    var isReported = false
}

/// The device helper behind the LED and battery ports. A reply carries the generation the helper had when asked.
private actor HelperDouble: ScreenLEDPort, TXBatterySource {
    private(set) var ledRequests = 0
    private(set) var batteryReads = 0
    private var generation = EndpointBindingGeneration.initial
    private var percent: UInt8 = 0
    private var isLEDOn = false
    private var isHolding = false
    private var held: [CheckedContinuation<Void, any Error>] = []

    func connected(_ generation: UInt64, percent: UInt8) {
        self.generation = .init(rawValue: generation)
        self.percent = percent
    }

    func hold() { isHolding = true }

    func release(throwing error: (any Error)? = nil) {
        isHolding = false
        held.forEach { continuation in
            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
        held = []
    }

    private func answered() async throws {
        guard isHolding else { return }
        try await withCheckedThrowingContinuation { held.append($0) }
    }

    func requestLED(enabled: Bool?) async throws -> ScreenLEDObservation {
        ledRequests += 1
        let asked = generation
        try await answered()
        if let enabled { isLEDOn = enabled }
        return ScreenLEDObservation(enabled: isLEDOn, bindingGeneration: asked)
    }

    func readTXBattery() async throws -> TXBatteryObservation {
        batteryReads += 1
        let asked = generation
        let sample = USBTXBattery(
            freshness: .fresh, isValid: true, percent: percent, isCharging: false, hasExternalPower: false,
            ageMilliseconds: 0)
        try await answered()
        return TXBatteryObservation(battery: sample, bindingGeneration: asked)
    }
}
