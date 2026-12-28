import Foundation
import os
import SlashVibeDomain
@testable import SlashVibeApplication
@testable import SlashVibeInfrastructure
import Testing
@testable import SlashVibeDeviceProtocols

@Suite
@MainActor
struct TXPowerCoordinatorTests {
    /// What keeps a connected Screen from being ready for a while.
    enum ReadinessGap: CaseIterable, Sendable {
        case firmwareMaintenance, degraded
    }

    /// How a read that was in flight ends after a newer one has answered.
    enum UnusableAnswer: CaseIterable, Sendable {
        case failure, replyFromAnotherConnection
    }

    @Test
    func controllerCommunicationRequiresFreshSampleAndCurrentScreenBinding() {
        let clock = PowerClock()
        let endpoints = powerEndpoints()
        let coordinator = TXPowerCoordinator(reader: PowerPort(), endpoints: endpoints, now: { clock.instant })
        coordinator.receive(battery(age: 14_000), bindingGeneration: .init(rawValue: 1))
        #expect(coordinator.hasVerifiedDeviceCommunication)
        // Do not wait for the deferred endpoint publication to clear the battery.
        endpoints.connectPowerDevice(generation: 2)
        #expect(!coordinator.hasVerifiedDeviceCommunication)
        coordinator.receive(battery(age: 14_000), bindingGeneration: .init(rawValue: 2))
        #expect(coordinator.hasVerifiedDeviceCommunication)
        endpoints.connectPowerDevice(status: .disconnected, generation: 2)
        #expect(!coordinator.hasVerifiedDeviceCommunication)

        let expiryClock = PowerClock()
        let expiring = makeCoordinator(clock: expiryClock)
        expiring.receive(battery(age: 14_000), bindingGeneration: .init(rawValue: 1))
        #expect(expiring.hasVerifiedDeviceCommunication)
        expiryClock.advance(.seconds(1))
        #expect(!expiring.hasVerifiedDeviceCommunication)
        expiring.receive(battery(), bindingGeneration: .init(rawValue: 1))
        #expect(expiring.hasVerifiedDeviceCommunication)
    }
    /// The Dashboard indicator renders "—" for a nil level; unread or rejected
    /// samples must never surface a placeholder 0%.
    @Test
    func missingOrRejectedSamplesCarryNoPercentage() {
        let coordinator = makeCoordinator(clock: PowerClock())
        #expect(coordinator.snapshot.state == .unknown)
        #expect(coordinator.snapshot.power == nil)
        coordinator.receive(battery(freshness: .noSample), bindingGeneration: .init(rawValue: 1))
        #expect(coordinator.snapshot.state == .unavailable)
        #expect(coordinator.snapshot.power == nil)
        coordinator.receive(battery(isValid: false), bindingGeneration: .init(rawValue: 1))
        #expect(coordinator.snapshot.state == .invalid)
        #expect(coordinator.snapshot.power == nil)

        let staleCoordinator = makeCoordinator(clock: PowerClock())
        staleCoordinator.receive(battery(), bindingGeneration: .init(rawValue: 1))
        staleCoordinator.receive(
            battery(age: 15_001, freshness: .stale), bindingGeneration: .init(rawValue: 1))
        #expect(staleCoordinator.snapshot.state == .stale)
        #expect(staleCoordinator.snapshot.power == nil)
    }
    @Test
    func announcementsUpdateWithoutAReadAndRejectOtherBindings() {
        let clock = PowerClock()
        let coordinator = makeCoordinator(clock: clock)
        coordinator.receive(battery(age: 14_000), bindingGeneration: .init(rawValue: 1))
        #expect(coordinator.snapshot.power?.percent == 42)
        coordinator.receive(battery(percent: 90, age: 14_000), bindingGeneration: .init(rawValue: 2))
        #expect(coordinator.snapshot.power?.percent == 42)
        clock.advance(.seconds(1))
        #expect(coordinator.snapshot.state == .stale)
    }

    @Test
    func aBindingThatJustBecameReadyIsReadOnce() async {
        let clock = PowerClock()
        let port = PowerPort { reading(percent: 77) }
        let coordinator = makeCoordinator(clock: clock, port: port)
        _ = await eventuallyHolds { coordinator.snapshot.state == .available }
        #expect(coordinator.snapshot.power?.percent == 77)
        #expect(port.readCount == 1)
    }

    @Test(.bug(id: "tx-battery-not-read-when-binding-turns-ready",
               "after a firmware maintenance session the controller showed as not connected until the device announced a change"),
          arguments: ReadinessGap.allCases)
    func theBatteryIsReadAgainOnceTheScreenIsReadyAgain(gap: ReadinessGap) async {
        let endpoints = powerEndpoints()
        let port = PowerPort {
            reading(generation: endpoints.endpointState.screen?.bindingGeneration.rawValue ?? 0)
        }
        let coordinator = TXPowerCoordinator(reader: port, endpoints: endpoints)
        await eventuallyHolds("the battery is read on the first ready") { coordinator.snapshot.state == .available }
        // CDCTransport keeps the connection through a maintenance session and reports these states around it.
        let states: [(ScreenConnectionPhase, UInt64, TXPowerSnapshot.State)] = switch gap {
        case .firmwareMaintenance: [(.degraded, 2, .unavailable), (.connecting, 3, .disconnected)]
        case .degraded: [(.degraded, 1, .unavailable)]
        }

        // The coordinator observes late: without waiting, it would only ever see the last state.
        for (status, generation, shown) in states {
            endpoints.connectPowerDevice(status: status, generation: generation)
            await eventuallyHolds { coordinator.snapshot.state == shown }
        }
        endpoints.connectPowerDevice(generation: gap == .firmwareMaintenance ? 3 : 1)

        await eventuallyHolds("the battery is shown once the Screen is ready again") {
            coordinator.snapshot.state == .available
        }
        #expect(port.readCount == 2)
    }

    @Test(.bug(id: "tx-battery-not-read-when-screen-turns-ready-during-read",
               "a Screen that was ready again while a battery read was in flight showed the controller as not connected"),
          arguments: UnusableAnswer.allCases)
    func theBatteryIsShownWhenTheScreenTurnsReadyAgainDuringARead(answer: UnusableAnswer) async throws {
        let endpoints = powerEndpoints()
        let gate = PowerQueryGate()
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let port = PowerPort {
            switch requests.withLock({ $0 += 1; return $0 }) {
            case 1: return reading(percent: 45)
            case 2:
                await gate.wait()
                if answer == .failure { throw ScreenDebugCommandError.failed("timeout") }
                return reading(percent: 10, generation: 9)
            default: return reading(percent: 77)
            }
        }
        let coordinator = TXPowerCoordinator(reader: port, endpoints: endpoints)
        try #require(await eventuallyHolds { coordinator.snapshot.power?.percent == 45 })
        let held = Task { await coordinator.load() }
        try #require(await eventuallyHolds { await gate.started })
        endpoints.connectPowerDevice(status: .degraded)
        try #require(await eventuallyHolds { coordinator.snapshot.state == .unavailable })
        endpoints.connectPowerDevice()

        await eventuallyHolds("the battery is read while the old read is still out") {
            coordinator.snapshot.power?.percent == 77
        }
        await gate.release()
        await held.value

        #expect(coordinator.snapshot.power?.percent == 77)
        #expect(port.readCount == 3)
    }

    @Test(.bug(id: "simulated-endpoint-triggers-tx-battery-read",
               "After a simulated device becomes the Screen endpoint, the battery coordinator reads battery from the real device's debug port and the home page reports \"Check the controller\""))
    func aSimulatedScreenEndpointIsNeverRead() async {
        let clock = PowerClock()
        let port = PowerPort { reading(percent: 77) }
        let coordinator = TXPowerCoordinator(
            reader: port, endpoints: powerEndpoints(loopback: true), now: { clock.instant })

        await coordinator.load()

        #expect(port.readCount == 0)
        #expect(coordinator.snapshot.state == .unavailable)
    }

    private func heldRefresh() async throws -> (TXPowerCoordinator, PowerQueryGate, Task<Void, Never>) {
        let gate = PowerQueryGate()
        let first = OSAllocatedUnfairLock(initialState: true)
        let port = PowerPort {
            if first.withLock({ let initial = $0; $0 = false; return initial }) { return reading(percent: 45) }
            await gate.wait()
            return reading(percent: 10)
        }
        let coordinator = makeCoordinator(clock: PowerClock(), port: port)
        try #require(await eventuallyHolds { coordinator.snapshot.power?.percent == 45 })
        let task = Task { await coordinator.load() }
        try #require(await eventuallyHolds { await gate.started })
        return (coordinator, gate, task)
    }

    @Test
    func aLateReadCannotOverwriteANewerAnnouncement() async throws {
        let (coordinator, gate, task) = try await heldRefresh()
        coordinator.receive(battery(percent: 90), bindingGeneration: .init(rawValue: 1))
        await gate.release()
        await task.value
        #expect(coordinator.snapshot.power?.percent == 90)
    }

    @Test
    func disconnectAndRebindClearCachedSamples() {
        let endpoints = powerEndpoints()
        let coordinator = TXPowerCoordinator(reader: PowerPort(), endpoints: endpoints)
        coordinator.receive(battery(), bindingGeneration: .init(rawValue: 1))
        endpoints.connectPowerDevice(status: .disconnected)
        #expect(coordinator.snapshot.state == .disconnected)
        #expect(coordinator.snapshot.power == nil)
        endpoints.connectPowerDevice(generation: 2)
        #expect(!coordinator.hasVerifiedDeviceCommunication)
        #expect(coordinator.snapshot.power == nil)
    }

    @Test(.bug(id: "tx-first-read-on-rebind", "A pending battery request must not suppress the first read on a replacement Screen"))
    func aNewBindingGetsItsFirstReadWhileThePreviousDeviceIsStillAnswering() async throws {
        let endpoints = DeviceEndpointStore()
        let gate = PowerQueryGate()
        let requests = OSAllocatedUnfairLock(initialState: 0)
        let port = PowerPort {
            let number = requests.withLock { $0 += 1; return $0 }
            if number == 1 {
                await gate.wait()
                return reading(percent: 10)
            }
            return reading(percent: 88, generation: 2)
        }
        let coordinator = TXPowerCoordinator(reader: port, endpoints: endpoints)
        endpoints.connectPowerDevice()
        try #require(await eventuallyHolds { await gate.started })
        endpoints.connectPowerDevice(generation: 2)
        let updated = await eventuallyHolds { coordinator.snapshot.power?.percent == 88 }
        await gate.release()
        #expect(updated)
        #expect(port.readCount == 2)
        #expect(coordinator.hasVerifiedDeviceCommunication)
    }

    @Test(arguments: [
        (ScreenDebugCommandError.runtimeSuspended, TXPowerSnapshot.State.paused),
        (.unavailable, .disconnected),
        (.unsupportedCapability, .unavailable),
        (.failed("timeout"), .queryFailed),
    ])
    func failedReadsClearPreviousSamples(error: ScreenDebugCommandError, state: TXPowerSnapshot.State) async {
        let clock = PowerClock()
        let coordinator = makeCoordinator(clock: clock, port: PowerPort { throw error })
        coordinator.receive(battery(), bindingGeneration: .init(rawValue: 1))
        await coordinator.load()
        #expect(coordinator.snapshot.power == nil)
        #expect(coordinator.snapshot.state == state)
    }

    @Test
    func aCancelledReadCannotPublishLateData() async throws {
        let (coordinator, gate, task) = try await heldRefresh()
        task.cancel()
        await gate.release()
        await task.value
        #expect(coordinator.snapshot.power?.percent == 45)
    }

    @Test
    func aReadFromThePreviousBindingIsRejected() async {
        let clock = PowerClock()
        let coordinator = makeCoordinator(clock: clock, port: PowerPort { reading(generation: 2) })
        await coordinator.load()
        #expect(coordinator.snapshot.power == nil)
    }
}

/// 15 seconds is the time window after which the device deems a sample stale.
private func battery(
    percent: UInt8 = 42,
    age: UInt32 = 0,
    isValid: Bool = true,
    freshness: USBTXBattery.Freshness = .fresh
) -> USBTXBattery {
    USBTXBattery(
        freshness: freshness,
        isValid: isValid,
        percent: isValid ? percent : nil,
        isCharging: true,
        hasExternalPower: true,
        ageMilliseconds: freshness == .noSample ? nil : age
    )
}

private func reading(percent: UInt8 = 42, generation: UInt64 = 1) -> TXBatteryObservation {
    .init(battery: battery(percent: percent), bindingGeneration: .init(rawValue: generation))
}

private func powerEndpoints(loopback: Bool = false) -> DeviceEndpointStore {
    let endpoints = DeviceEndpointStore()
    endpoints.connectPowerDevice(loopback: loopback)
    return endpoints
}

private extension DeviceEndpointStore {
    func connectPowerDevice(status: ScreenConnectionPhase = .ready, generation: UInt64 = 1, loopback: Bool = false) {
        let info = ScreenDeviceInfo(firmwareVersion: "test", transportKind: loopback ? .loopback : .cdc)
        ingestScreenConnectionState(.init(phase: status, deviceInfo: info, bindingGeneration: .init(rawValue: generation)))
    }
}

private final class PowerClock: Sendable {
    private let time = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    var instant: ContinuousClock.Instant { time.withLock { $0 } }
    func advance(_ duration: Duration) { time.withLock { $0 = $0.advanced(by: duration) } }
}

private final class PowerPort: TXBatterySource, @unchecked Sendable {
    private let lock = NSLock()
    private let read: @Sendable () async throws -> TXBatteryObservation
    private var storedReadCount = 0

    var readCount: Int { lock.withLock { storedReadCount } }

    init(_ read: @escaping @Sendable () async throws -> TXBatteryObservation = { reading() }) { self.read = read }

    func readTXBattery() async throws -> TXBatteryObservation {
        lock.withLock { storedReadCount += 1 }
        return try await read()
    }
}

@MainActor
private func makeCoordinator(clock: PowerClock, port: PowerPort = PowerPort { reading(generation: 99) }) -> TXPowerCoordinator {
    TXPowerCoordinator(reader: port, endpoints: powerEndpoints(), now: { clock.instant })
}

actor PowerQueryGate {
    var started = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        started = true
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
}
