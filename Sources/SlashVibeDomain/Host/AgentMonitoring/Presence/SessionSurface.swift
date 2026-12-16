/// The rollout owner determines where to return input. Hook environments can be replayed
/// from an earlier session and cannot reliably identify the current surface.
public enum SessionSurface: Sendable, Equatable, Codable {
    /// Desktop app with a thread deep link. The hook policy sets the manual approval window.
    case gui
    /// Terminal CLI: approvals go through the hook writeback card.
    case cli
    /// Terminal backed by a shared app-server. Native approvals must reach the terminal first.
    case daemonCLI
    /// Undetermined: used only as the initial Presence state, never carried by an observation; the Codex hook yields for safety, and for a CLI session in the race window before registration completes, the approval falls back to the terminal
    /// prompt.
    case unknown
}
