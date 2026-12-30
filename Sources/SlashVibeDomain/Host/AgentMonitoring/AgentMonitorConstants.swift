import Foundation

/// Session display window across agents — the quantified value of the freshness narrowing (design/perception.md "Display formula"):
/// inactive sessions outside the window do not enter the discovery window, are evicted when over-age, and must not be revived from a tombstone via `.alive`.
/// Held by Domain: Infrastructure ingress (discovery / eviction) and Application liveness
/// reduction (the revival gate) must take values from the same source. Provider-specific file-naming predicates are not here.
public enum AgentMonitorConstants {

    /// Debug internal testing relaxes it to 7 days (to verify the admission / eviction / revival path for sessions from several days ago),
    /// and Release keeps 24h.
    #if DEBUG
    public static let recentSessionWindow: TimeInterval = 7 * 24 * 60 * 60
    #else
    public static let recentSessionWindow: TimeInterval = 24 * 60 * 60
    #endif

    /// Probe cadence (seconds): the Composition liveness tick (`claude.liveness` /
    /// `codex.liveness`) registers by this; hold window = (tolerated absences + 1) × this cadence
    /// (the extra beat absorbs intra-batch ordering within the same beat and cadence jitter).
    public static let probeInterval: TimeInterval = 3

    /// Activity window: how long a session stays present after the last direct activity. Sessions inside a probe gap (rollout
    /// rename, lsof jitter) do not flicker out; beyond it absence wrap-up is allowed — a working
    /// card left by a CLI crash lingers at most for this window.
    public static let activityWindow: TimeInterval = 5 * 60

    /// Manifest cap: of one read of its list, a list source delivers the newest N sessions by descending activity key, changed
    /// or not. It bounds delivery, not what is followed or looked up: a followed session is not dropped for falling below the top-N. The
    /// Codex index truncates in SQL, so its snapshot is the delivered rows. The Claude GUI store source holds the whole list it
    /// reads: lookups by session ID cover every entry, and an entry that changed is delivered however old. When a read is cut
    /// off the source logs it (a scale assumption hitting the limit is visible and discoveries are not silently dropped).
    public static let manifestLimit = 24
}
