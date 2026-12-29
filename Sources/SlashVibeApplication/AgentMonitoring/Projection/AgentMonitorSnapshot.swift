import Foundation
import SlashVibeDomain

/// A read-only snapshot that Agent Monitor publishes to the UI each time.
///
/// After each mutation (observation batch / route-unavailable / liveness /
/// dismiss / writeback) the Coordinator projects the current registry's display set into
/// one `AgentMonitorSnapshot` and emits it. The UI only reads this snapshot and does not hold the registry.
///
/// Scan domain = tool-reachable domain. The snapshot carries the derived display set (display = present ∧ fresh,
/// computed projection of `AgentPresenceIndex.shownPresences`) — display only advances with input and does not read the
/// wall clock; a session that leaves the window converges and disappears on the next tick.
public struct AgentMonitorSnapshot: Sendable, Equatable {
    public let presences: [SessionID: AgentPresence]

    /// A timing sample belongs to the original delivery only. It does not participate in business equality or replay.
    public let livenessTiming: LivenessTiming?

    public struct LivenessTiming: Sendable {
        let probeID: String
        let committedAt: ContinuousClock.Instant

        public func displayLogLine() -> String {
            "liveness.display probe=\(probeID) deliveryMS=\(committedAt.duration(to: .now) / .milliseconds(1))"
        }
    }

    public init(presences: [SessionID: AgentPresence] = [:]) {
        self.init(presences: presences, livenessTiming: nil)
    }

    init(presences: [SessionID: AgentPresence], livenessTiming: LivenessTiming?) {
        self.presences = presences
        self.livenessTiming = livenessTiming
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.presences == rhs.presences
    }
}
