import Foundation

/// Unified tick engine (design/read-layer.md "Unified read layer").
///
/// It has one job: register "read closure + cadence" and wake them on schedule. Registrations of the same cadence are staggered automatically
/// (the first registration aligns to the beat immediately, and later ones insert phase offsets in registration order, avoiding an
/// IO storm at the same instant). The engine does not parse data, know sessions, hold business source of truth, or decide stream shape
/// — those are in the hands of each owner and consumer.
///
/// Placement: Infrastructure, **no Domain port** — the engine does not cross layers, and is registered by Composition when assembling
/// owners; the FSEvents event source lives outside the engine and feeds into the same set of stream ports (design/read-layer.md "Unified read layer" — the driving mode
/// is decoupled from stream shape).
///
/// The lifecycle is isomorphic to other resident components in the repo: `activate()` is idempotent; `suspend()` is gate deactivation
/// (stop waking, keep registrations, for reuse on reactivation); `shutdown()` is terminal (registrations are voided as well).
/// Registered closures should be short (read a file / reconcile a snapshot); long tasks should go async on their own and not block other
/// registrations on the same tick.
/// The lock covers registration and lifecycle state. A worker only captures immutable parameters.
public final class AgentReadTickEngine: @unchecked Sendable {

    public enum Cadence: Sendable, Equatable {
        case fixedDelay
        case fixedRate
    }

    public typealias Read = @Sendable (ContinuousClock.Instant) async -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (ContinuousClock.Instant) async throws -> Void

    /// A single registration: id is used for diagnostic logs and de-duplication (registering the same id twice is a programming error, exposed as early as possible).
    public struct Registration: Sendable, Equatable {
        public let id: String
        public let interval: TimeInterval
        public let cadence: Cadence
        /// First-tick delay: increases in registration order within the same-cadence group, implementing staggering.
        public let phase: TimeInterval

        public init(id: String, interval: TimeInterval, phase: TimeInterval, cadence: Cadence = .fixedDelay) {
            self.id = id
            self.interval = interval
            self.cadence = cadence
            self.phase = phase
        }
    }

    private let lock = NSLock()
    private var registrations: [Registration] = []
    private var operations: [String: Read] = [:]
    private var tasks: [String: Task<Void, Never>] = [:]
    /// Registration ordinal within the same-cadence group (used for stagger phase assignment).
    private var ordinalByInterval: [TimeInterval: Int] = [:]
    private var isStarted = false
    private var isTerminated = false

    public convenience init() {
        self.init(now: { .now }, sleep: { try await ContinuousClock().sleep(until: $0) })
    }

    init(
        now: @escaping @Sendable () -> ContinuousClock.Instant,
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void
    ) {
        self.now = now
        self.sleep = sleep
    }

    /// Register a read closure. Registration is allowed both before and after `activate()`: a registration at runtime takes effect immediately by its phase.
    public func register(
        id: String,
        interval: TimeInterval,
        operation: @escaping @Sendable () async -> Void
    ) {
        register(id: id, interval: interval, cadence: .fixedDelay) { _ in await operation() }
    }

    public func register(
        id: String,
        interval: TimeInterval,
        cadence: Cadence,
        operation: @escaping Read
    ) {
        lock.lock()
        defer { lock.unlock() }
        if isTerminated {
            preconditionFailure("register() after shutdown(): tick engine has terminated")
        }
        precondition(
            !registrations.contains(where: { $0.id == id }),
            "duplicate tick registration: \(id)"
        )
        precondition(interval > 0, "tick interval must be positive: \(id)")

        let ordinal = ordinalByInterval[interval] ?? 0
        ordinalByInterval[interval] = ordinal + 1
        let registration = Registration(
            id: id,
            interval: interval,
            phase: Self.phase(forOrdinal: ordinal, interval: interval),
            cadence: cadence
        )
        registrations.append(registration)
        operations[id] = operation

        if isStarted, !isTerminated {
            tasks[registration.id] = spawnTask(for: registration, operation: operation)
        }
    }

    /// Current registration snapshot (for diagnostics and tests).
    public var activeRegistrations: [Registration] {
        lock.lock()
        defer { lock.unlock() }
        return registrations
    }

    /// Start the wake loop of all registrations. Idempotent; reviving after the terminal state crashes directly.
    public func activate() {
        lock.lock()
        defer { lock.unlock() }
        if isTerminated {
            preconditionFailure("activate() after shutdown(): tick engine has terminated and cannot be revived")
        }
        guard !isStarted else { return }
        isStarted = true
        for registration in registrations {
            guard tasks[registration.id] == nil,
                  let operation = operations[registration.id] else { continue }
            tasks[registration.id] = spawnTask(
                for: registration,
                operation: operation
            )
        }
    }

    /// Gate deactivation: stop all wakeups and wait for in-flight read closures to exit; registrations are kept.
    public func deactivate() async {
        let running = takeRunningTasks()
        for task in running {
            task.cancel()
        }
        for task in running {
            await task.value
        }
    }

    /// Process exit path: stop wakeups and void registrations permanently.
    public func shutdown() async {
        markTerminated()
        await deactivate()
    }

    /// Take all running tasks and reset the start state (the lock section is extracted into a sync method: NSLock is forbidden in async contexts).
    private func takeRunningTasks() -> [Task<Void, Never>] {
        lock.lock()
        defer { lock.unlock() }
        let running = Array(tasks.values)
        tasks.removeAll()
        isStarted = false
        return running
    }

    private func markTerminated() {
        lock.lock()
        defer { lock.unlock() }
        guard !isTerminated else { return }
        isTerminated = true
    }

    /// Stagger phase of the `ordinal`-th registration within the same-cadence group.
    ///
    /// Step is min(1s, interval/8): a 3s group gets ~0.375s steps and a 10s group 1s steps — same-tick
    /// dense reads are spread within the beat without delaying the first tick too much. Pure function, driven directly by tests.
    static func phase(forOrdinal ordinal: Int, interval: TimeInterval) -> TimeInterval {
        let step = min(1.0, interval / 8)
        return TimeInterval(ordinal) * step
    }

    private func spawnTask(
        for registration: Registration,
        operation: @escaping Read
    ) -> Task<Void, Never> {
        let interval = Duration.seconds(registration.interval)
        let first = now() + .seconds(registration.phase) + interval
        return Task(priority: .utility) { [now, sleep] in
            var deadline = first
            while !Task.isCancelled {
                do {
                    try await sleep(deadline)
                } catch is CancellationError {
                    return
                } catch {
                    SlashVibeLog.log("read tick failed id=\(registration.id) error=\(error)", category: .agent, level: .error)
                    return
                }
                guard !Task.isCancelled else { return }
                await operation(deadline)
                let finished = now()
                switch registration.cadence {
                case .fixedDelay:
                    deadline = finished + interval
                case .fixedRate:
                    // Continuous time includes sleep. After a late wake run once, then skip directly to the next future beat.
                    let skipped = max(0, Int(deadline.duration(to: finished) / interval))
                    deadline += interval * (skipped + 1)
                    if skipped > 0 {
                        SlashVibeLog.log("\(registration.id).tick skipped=\(skipped)", category: .agent, level: .debug)
                    }
                }
            }
        }
    }
}
