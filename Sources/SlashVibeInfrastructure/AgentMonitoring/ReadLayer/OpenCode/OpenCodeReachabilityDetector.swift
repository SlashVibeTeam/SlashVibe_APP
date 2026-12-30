import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// OpenCode's reachability probe (design/mechanisms.md "Process probes"): the one owner of the process facts a round states, and the
/// agent's channel probe for the liveness evidence.
///
/// One round reads the TUI holder records once, looks the background service up once and the desktop app up once, and states all
/// three: which TUIs are live, whether the service runs and which desktop app instance is open. Persistent discovery, the admission
/// gate, the eviction gate and the liveness evidence read the same memo. Jumping reads the viewer registry directly: it must act on
/// the TUI of this moment.
///
/// Probing is best effort: a `pgrep` that cannot run reads as "no service", which the liveness evidence takes as every session absent.
public actor OpenCodeReachabilityDetector: ChannelProbe {

    /// The process facts of one round.
    public struct Snapshot: Sendable, Equatable {
        /// Whether the background service runs, started by the terminal or by the desktop app.
        public let serviceRunning: Bool
        /// The TUI holder records whose process is live, not ordered, with how the read ended.
        public let viewers: AgentRead<[OpenCodeViewerRecord]>
        /// The desktop app instance; nil when the app is closed.
        public let guiHost: AgentHostProcess?

        public init(serviceRunning: Bool, viewers: AgentRead<[OpenCodeViewerRecord]>, guiHost: AgentHostProcess?) {
            self.serviceRunning = serviceRunning
            self.viewers = viewers
            self.guiHost = guiHost
        }

        /// Whether an agent program runs, the shared gate of discovery and eviction (design/agents/opencode.md "Discovery"): the
        /// desktop app or a live TUI, whichever page that TUI shows.
        public var agentProgramRunning: Bool { guiHost != nil || viewers.value?.isEmpty == false }
    }

    private let viewers: OpenCodeViewerRegistry
    private let serviceDetector: OpenCodeServiceDetector
    private let appRunning: any AgentAppRunStateSource
    private let clock: @Sendable () -> Date
    private var memo = ReachabilityMemo<Snapshot>()

    public init(
        viewers: OpenCodeViewerRegistry,
        appRunning: any AgentAppRunStateSource,
        serviceDetector: OpenCodeServiceDetector = OpenCodeServiceDetector(),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.viewers = viewers
        self.appRunning = appRunning
        self.serviceDetector = serviceDetector
        self.clock = clock
    }

    /// The facts of the current round. `forceRefresh` probes even when the memo is fresh.
    public func snapshot(forceRefresh: Bool = false) async -> Snapshot {
        let now = clock()
        if !forceRefresh, let memoized = memo.memoized(now: now) {
            return memoized
        }
        let guiHost = await appRunning.runningHostProcess()
        let read = await viewers.liveRecords()
        let snapshot = Snapshot(serviceRunning: serviceDetector.isRunning(), viewers: read, guiHost: guiHost)
        memo.memoize(snapshot, now: now)
        return snapshot
    }

    // MARK: - Channel probe

    /// The channels of one round for each target (design/agents/opencode.md "Perception"):
    /// - No service: one channel, `absent(authoritative)` for every session, whatever the desktop app and the holding records say.
    ///   The service is the turn executor: once a later round holds a session again, the zombie-turn check aborts the turns a
    ///   killed service left working.
    /// - Service running: two channels, the desktop app first (`DesktopAppChannelProbe`), then the TUI records, so an open app holds
    ///   every session. The records are decided by the shared decision on their read (`AgentRead.channelResult`). A directory the
    ///   TUI plugin has not written holds nothing, so with the app closed a session stays present only within the activity validity
    ///   of live activity; one not read yet or not readable leaves the channel `silent`. A TUI holds only the session it shows,
    ///   so one on its home page holds nothing; of several TUIs showing a session, the one that started first is the holder, so a
    ///   later terminal opening it does not change the identity. An unrecognizable terminal only withholds the anchor; the
    ///   holding fact stands.
    public func probe(_ targets: [LivenessProbeTarget], forceRefresh: Bool = false) async -> [SessionProbeResult] {
        let facts = await snapshot(forceRefresh: forceRefresh)
        guard facts.serviceRunning else {
            return targets.map { SessionProbeResult(sessionID: $0.sessionID, channels: [.absent(.authoritative)]) }
        }

        let guiResult = DesktopAppChannelProbe.result(host: facts.guiHost)
        return targets.map { target in
            let tuiResult = facts.viewers.channelResult(reliability: .bestEffort) { records in
                let showing = records.filter { $0.sessionID == target.sessionID.productSessionID }
                guard let holder = showing.min(by: { ($0.startedAt, $0.pid) < ($1.startedAt, $1.pid) }) else {
                    return .absent(.bestEffort)
                }
                return .held(
                    AgentProcessIdentity(
                        pid: holder.pid,
                        launchTime: Date(timeIntervalSince1970: holder.startedAt / 1_000),
                        kind: .cliWindow
                    ),
                    reliability: .bestEffort
                )
            }
            return SessionProbeResult(sessionID: target.sessionID, channels: [guiResult, tuiResult])
        }
    }
}
