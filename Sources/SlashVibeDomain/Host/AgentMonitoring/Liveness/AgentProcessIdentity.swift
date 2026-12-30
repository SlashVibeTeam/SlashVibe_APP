import Foundation

/// Process identity kind: determines the rebind semantics when the identity changes. Orthogonal to signal reliability (`ProbeSignalReliability`),
/// and declared with the identity: by the channel that found the holder, or by the reduction for `executor`.
public enum AgentProcessKind: Sendable, Equatable, Hashable {
    /// The CLI window-holder process (`lsof` + TTY filter). A change of the window PID does not override a binding whose hold has not lapsed.
    case cliWindow

    /// The agent desktop app (GUI mode). Identity change = the agent program was restarted (a new process instance); accept it and rebind.
    case guiApp

    /// The process running a turn that has an unanswered request, holding the session when a probe finds no holder. No channel
    /// reports it, and it is no window: it takes the binding at once, and a CLI window takes it back at once.
    case executor
}

/// Stable identity for repeatedly checking the same agent process.
///
/// A PID alone may be reused by the system; when the source can obtain the process launch time it must provide it too.
/// This value serves only liveness reconciliation and does not enter AgentPresence.
public struct AgentProcessIdentity: Sendable, Equatable, Hashable {
    public let pid: Int32
    public let launchTime: Date?
    public let kind: AgentProcessKind

    public init(pid: Int32, launchTime: Date?, kind: AgentProcessKind) {
        precondition(pid > 0, "process PID must be positive")
        self.pid = pid
        self.launchTime = launchTime
        self.kind = kind
    }
}
