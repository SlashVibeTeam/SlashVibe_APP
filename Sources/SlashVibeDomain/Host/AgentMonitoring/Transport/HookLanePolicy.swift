import Foundation

/// Hook lane approval yield policy: data the provider declares in Composition, consumed
/// generically by bridge ingress. Yield = do not register a route, do not build an approval card, and reply to the relay with empty stdout (no decision;
/// the agent decides on its own or pops up its own UI). For the rule text see design/reduction.md "Hook lane yielding".
public struct HookLanePolicy: Sendable, Equatable {
    /// The yield rule decided by session surface (`SessionSurface`, determined when rollout registers).
    public enum ApprovalYieldRule: Sendable, Equatable {
        /// Approvals of this surface always yield.
        case always
        /// Only a known human reviewer may hold the hook. Give the agent back control at the deadline.
        case manualFor(Duration)
        /// Do not yield: the hook card works as before.
        case never
    }

    /// Surfaces not listed are treated as `.never` (no yield by default).
    public let approvalYield: [SessionSurface: ApprovalYieldRule]

    public init(approvalYield: [SessionSurface: ApprovalYieldRule] = [:]) {
        self.approvalYield = approvalYield
    }

    public static func codex(window: Duration = .seconds(60)) -> Self {
        Self(approvalYield: [
            .gui: .manualFor(window), .cli: .manualFor(window), .daemonCLI: .always, .unknown: .always
        ])
    }

    public func yieldsApproval(for presence: AgentPresence?, screenInputAvailable: Bool) -> Bool {
        switch approvalYield[presence?.surface ?? .unknown] ?? .never {
        case .always: return true
        case .manualFor:
            guard screenInputAvailable, let presence, presence.approvalsReviewer == .user else { return true }
            return presence.approvalMode != .askAlways && presence.approvalMode != .autoWithExceptions
        case .never: return false
        }
    }

    /// A policy of all `.never` can skip the yield filter for the whole frame (including snapshot reads and sweeps).
    public var canYieldApprovals: Bool {
        approvalYield.values.contains { $0 != .never }
    }
}
