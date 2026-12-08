import Foundation
import SlashVibeDomain

/// Grok Build's reachability probe (design/mechanisms.md "Process probes"): the one owner of the facts of a round, and the agent's
/// channel probe for the liveness evidence (design/agents/grok-build.md "Perception").
///
/// One round reads `active_sessions.json` once and asks the process table once per entry for the launch time of its pid, and states
/// which TUI holds which session. Discovery, the admission and eviction gates, the record reading and the liveness evidence read the
/// same memo.
public actor GrokBuildReachabilityDetector: ChannelProbe {

    /// A TUI that holds a session: the registry entry and the launch time of its process.
    public struct Holder: Sendable, Equatable {
        public let entry: GrokBuildActiveSession
        public let launchTime: Date
    }

    /// The facts of one round.
    public struct Snapshot: Sendable, Equatable {
        /// The registry entries, with how the read ended.
        public let registry: AgentRead<[GrokBuildActiveSession]>
        /// The holder check of each session the registry lists. A session listed twice takes its strongest check.
        let checks: [String: Check]

        enum Check: Sendable, Equatable {
            case held(Holder)
            case unknown(pid: Int32)
            case notHeld
        }

        /// Whether an agent program runs (design/agents/grok-build.md "Discovery"): a TUI holds a session.
        public var agentProgramRunning: Bool {
            checks.values.contains { if case .held = $0 { true } else { false } }
        }

        /// Who holds a session this round. A registry that was not read, or not read cleanly, gives its own outcome; a process
        /// whose state cannot be read makes the holding unreadable, which is neither held nor released.
        public func holding(of productSessionID: String) -> AgentRead<Holder?> {
            guard registry.isRead else { return registry.map { _ in nil } }
            switch checks[productSessionID] {
            case .held(let holder): return .read(holder)
            case .unknown(let pid): return .unreadable(reason: "process state of pid \(pid) unknown")
            case .notHeld, nil: return .read(nil)
            }
        }
    }

    private let registryURL: URL
    private let processLaunchTime: @Sendable (Int32) -> ProcessLaunchTimeQuery
    private let fileManager: FileManager
    private let clock: @Sendable () -> Date
    private var memo = ReachabilityMemo<Snapshot>()

    public init(
        home: URL,
        processLaunchTime: @escaping @Sendable (Int32) -> ProcessLaunchTimeQuery = { ProcessStartTime.query($0) },
        fileManager: FileManager = .default,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.registryURL = home.appendingPathComponent("active_sessions.json")
        self.processLaunchTime = processLaunchTime
        self.fileManager = fileManager
        self.clock = clock
    }

    /// The facts of the current round. `forceRefresh` probes even when the memo is fresh.
    public func snapshot(forceRefresh: Bool = false) -> Snapshot {
        let now = clock()
        if !forceRefresh, let memoized = memo.memoized(now: now) {
            return memoized
        }
        let registry = GrokBuildActiveSessionsReader.read(at: registryURL, fileManager: fileManager)
        var checks: [String: Snapshot.Check] = [:]
        for entry in registry.value ?? [] {
            let check: Snapshot.Check = switch entry.holder(processLaunchTime: processLaunchTime) {
            case .held(let launchTime): .held(Holder(entry: entry, launchTime: launchTime))
            case .unknown: .unknown(pid: entry.pid)
            case .notHeld: .notHeld
            }
            checks[entry.sessionID] = Self.stronger(checks[entry.sessionID], check)
        }
        let snapshot = Snapshot(registry: registry, checks: checks)
        memo.memoize(snapshot, now: now)
        return snapshot
    }

    /// A held entry beats an unknown one, and an unknown one beats one that is not held.
    private static func stronger(_ current: Snapshot.Check?, _ next: Snapshot.Check) -> Snapshot.Check {
        switch (current, next) {
        case (.held?, _), (.unknown?, .notHeld): current ?? next
        default: next
        }
    }

    // MARK: - Channel probe

    /// The one channel of the round for each target, the TUI that holds it (design/agents/grok-build.md "Perception"): held while a
    /// live process that started no later than the session opened keeps the entry, `authoritative`; absent once the entry is gone or
    /// its process exited. The decision on a registry or a process state that cannot be read is the shared one
    /// (`AgentRead.channelResult`), so the session merges to `frozen`.
    public func probe(_ targets: [LivenessProbeTarget]) async -> [SessionProbeResult] {
        let facts = snapshot()
        return targets.map { target in
            let result = facts.holding(of: target.sessionID.productSessionID)
                .channelResult(reliability: .authoritative) { holder in
                    guard let holder else { return .absent(.authoritative) }
                    return .held(
                        AgentProcessIdentity(pid: holder.entry.pid, launchTime: holder.launchTime, kind: .cliWindow),
                        reliability: .authoritative)
                }
            return SessionProbeResult(sessionID: target.sessionID, channels: [result])
        }
    }
}
