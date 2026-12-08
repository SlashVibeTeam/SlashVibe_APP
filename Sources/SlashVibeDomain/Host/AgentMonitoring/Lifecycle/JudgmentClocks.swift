import Foundation

/// Two judgment clocks, bundled into one value that flows through the criterion signature (design/perception.md "End and presence contact",
/// "Two judgment clocks"): `probe` advances only with liveness `checkedAt` of the session's provider — the hold window
/// decays on that provider's probe cadence, and neither observation arrival nor another provider's probes advance it; `content`
/// advances with the arrival time of all inputs — the activity window and fresh items. Once bundled, call sites construct it only
/// from the single entry `AgentPresenceIndex.judgmentClocks(for:)`, so no call site can drop one clock or swap the two.
public struct JudgmentClocks: Sendable, Equatable {
    public let probe: Date
    public let content: Date

    public init(probe: Date, content: Date) {
        self.probe = probe
        self.content = content
    }

    public static let distantPast = JudgmentClocks(probe: .distantPast, content: .distantPast)
}
