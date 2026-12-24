import Foundation

/// A single check. Evidence keeps its acquisition time even when collection or consumption is delayed.
/// The activation follows it across the stream and the final handoff to the registry.
public struct SessionLivenessBatch: Sendable {
    public let facts: [SessionLivenessEvidence]
    public let checkedAt: Date
    public let activation: AgentMonitoringActivation
    /// Anonymous source and ordinal for correlating timings. Never contains a session or a path.
    public let probeID: String
    public let collectedAt: ContinuousClock.Instant

    public init(
        facts: [SessionLivenessEvidence],
        checkedAt: Date,
        activation: AgentMonitoringActivation,
        probeID: String = "untracked",
        collectedAt: ContinuousClock.Instant = .now
    ) {
        self.facts = facts
        self.checkedAt = checkedAt
        self.activation = activation
        self.probeID = probeID
        self.collectedAt = collectedAt
    }
}
