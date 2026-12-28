/// A source observation related to an agent session.
///
/// The outer AgentObservation provides the SessionID, time and evidence category; this only expresses
/// what happened to the session and does not repeat routing and ingestion metadata.
public enum SessionObservation: Sendable, Equatable, Codable {
    /// The source explicitly reports that the session has started.
    ///
    /// Application only ensures the corresponding Presence exists; it must not use this to clear or downgrade an existing turn.
    case started

    /// The source provided description fields that can fill in the SessionDescriptor.
    case descriptor(SessionDescriptorObservation)

    /// The source provided a currently executable jump target.
    ///
    /// When a later observation carries no anchor, the existing value must not be cleared on that basis.
    case jumpAnchor(JumpAnchor)

    /// The source reported the session surface (GUI desktop app / terminal CLI).
    ///
    /// A session-level fill-in attribute isomorphic to descriptor/jumpAnchor/approvalPolicy;
    /// rollout discovery determines it at registration (window held → CLI, not held and GUI running → GUI).
    /// The emitter carries only determined values (`.gui` / `.cli`); `.unknown` is only the initial Presence state
    /// and is never written back by an observation. It is not liveness evidence and does not create a session on its own.
    case surface(SessionSurface)

    /// The source reported a snapshot of the session's approval policy (normalized tier + raw value + escalation-approval arbiter).
    ///
    /// A session-level fill-in attribute isomorphic to descriptor/jumpAnchor; codex rollout's
    /// `turn_context` refreshes every turn, and claude hook refreshes on every event carrying `permission_mode`.
    /// It is not liveness evidence and does not create a session on its own.
    case approvalPolicy(ApprovalMode, raw: RawApprovalPolicy?, reviewer: ApprovalsReviewer)

    /// The source reports that no approval dialog of the session was open as of the observation's `occurredAt`: an
    /// approval asked before then has been answered at the source. It is neither activity nor liveness evidence.
    case approvalDialogsClosed

    /// The source explicitly reports that the session has ended; Application Session Registry handles the removal.
    case ended

    /// The user turned the provider off. The record is sealed as by an end, but the source reported none, so what the
    /// main turn still asks stays. A subagent's request is closed: nothing later would retire it.
    case monitoringRevoked
}
