import Foundation
@testable import SlashVibeInfrastructure
import Testing

/// Unified tick engine (design/read-layer.md "Unified read layer"): lifecycle semantics of activation/deactivation/terminal state.
@Suite struct AgentReadTickEngineTests {

    @Test(.bug(id: "monitor-probe-cadence-drift",
               "A slow liveness probe pushes every following probe later, even after load subsides."))
    func livenessStaysOnItsOriginalBeatAndSkipsExpiredDeadlines() async {
        let clock = ReadClock()
        let engine = AgentReadTickEngine(now: { clock.now }, sleep: { try clock.advance(to: $0) })
        engine.register(id: "probe", interval: 3, cadence: .fixedRate) { _ in
            clock.performRead()
        }
        engine.activate()
        await eventuallyHolds { clock.starts.count == 4 }
        await engine.shutdown()
        #expect(clock.starts == [3, 6, 9, 18])
    }

    @Test
    func maintenanceStillWaitsAnIntervalAfterEachRead() async {
        let clock = ReadClock()
        let engine = AgentReadTickEngine(now: { clock.now }, sleep: { try clock.advance(to: $0) })
        engine.register(id: "maintenance", interval: 3) { clock.performRead() }
        engine.activate()
        await eventuallyHolds { clock.starts.count == 4 }
        await engine.shutdown()
        #expect(clock.starts == [3, 7, 11, 21])
    }

    /// The engine and the test read the clock on different executors. The lock protects the instant and samples together.
    private final class ReadClock: @unchecked Sendable {
        private let lock = NSLock()
        private let epoch = ContinuousClock.now
        private var elapsed = Duration.zero
        private var samples: [Int64] = []

        var now: ContinuousClock.Instant { lock.withLock { epoch + elapsed } }
        var starts: [Int64] { lock.withLock { samples } }

        func advance(to deadline: ContinuousClock.Instant) throws {
            try lock.withLock {
                guard samples.count < 4 else { throw CancellationError() }
                elapsed = max(elapsed, epoch.duration(to: deadline))
            }
        }

        func performRead() {
            lock.withLock {
                samples.append(elapsed.components.seconds)
                elapsed += .seconds(samples.count == 3 ? 7 : 1)
            }
        }
    }

    @Test
    func operationFiresOnCadenceSuspendHaltsAndShutdownIsTerminal() async {
        // Real-clock smoke: a short-cadence registration fires at least twice; after deactivate the wakeups stop and the registration is kept,
        // keeps firing after re-activate; after shutdown, wake-ups are permanently halted.
        let engine = AgentReadTickEngine()
        let counter = FireCounter()
        engine.register(id: "fast", interval: 0.2) {
            await counter.increment()
        }

        engine.activate()
        await eventuallyHolds("the short cadence fires twice") { await counter.value >= 2 }

        await engine.deactivate()
        let frozen = await counter.value
        try? await Task.sleep(for: .milliseconds(500))
        #expect(await counter.value == frozen)   // wakeups stopped

        engine.activate()
        await eventuallyHolds("the kept registration fires again after a re-activate") {
            await counter.value >= frozen + 1
        }

        await engine.shutdown()
        // After a terminal state wakeups stay stopped (the revival path activate was changed to preconditionFailure; an in-process
        // crash cannot be tested and is guarded by the crash surface).
        let stopped = await counter.value
        try? await Task.sleep(for: .milliseconds(400))
        #expect(await counter.value == stopped)
        #expect(engine.activeRegistrations.count == 1)   // the registration table can still be queried (diagnostics)
    }

    actor FireCounter {
        private(set) var value = 0
        func increment() {
            value += 1
        }
    }
}
