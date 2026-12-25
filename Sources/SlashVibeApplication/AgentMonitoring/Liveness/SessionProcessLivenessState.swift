import Foundation
import SlashVibeDomain

/// Probe binding (Application-layer reconciliation record): the process identity and monotonic guard the session is currently bound to.
///
/// In GUI mode the identity is the host process; in CLI mode it is the window PID; for a session held by an unanswered request it
/// is the process running the asking turn; for sessions that only received absent / frozen the identity is nil. Identity matching
/// is by kind: a CLI window PID change does not overwrite a binding whose hold has not lapsed; a GUI app identity change means the
/// agent program restarted, so accept it and rebind. `lastCheckedAt` is the monotonic guard, and a late probe tick does not roll it
/// back. Contact is not here — presence facts are uniformly owned by `PresenceFacts`.
public struct SessionProcessLivenessState: Sendable, Equatable {
    public let processIdentity: AgentProcessIdentity?
    public var lastCheckedAt: Date

    public init(processIdentity: AgentProcessIdentity?, lastCheckedAt: Date) {
        self.processIdentity = processIdentity
        self.lastCheckedAt = lastCheckedAt
    }
}
