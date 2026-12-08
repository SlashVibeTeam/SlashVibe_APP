import Darwin
import Foundation

/// Recognizes a hook frame that another agent's hook runner executed with this source's configuration. Such a frame must not
/// reach this source's socket:
///
/// - The Grok Build terminal agent also runs the hooks in `~/.claude/settings.json` and `~/.cursor/hooks.json` by default
///   (Grok Build 1.0.44 user docs, `10-hooks.md` "Hook Locations"). The test is the pair of reserved variables its hook runner
///   injects into every hook and a user cannot override (same document, "Runner-injected variables"): `GROK_HOOK_EVENT` and
///   `GROK_SESSION_ID` both non-empty. `GROK_SESSION_ID` alone is not enough: it can leak through a shell grok started into
///   another agent's process.
/// - The Grok Build desktop app, built on Cursor (3.32.24), runs the hooks in `~/.claude/settings.json` by default
///   (`isClaudeCodeHooksEnabled` in the app bundle's `workbench.desktop.main.js`, default true), with a Cursor-shaped payload.
///   The test is a non-empty `CURSOR_VERSION` variable and a `cursor_version` field in the payload, which only Cursor's hook
///   runner writes; the variable alone would also match Claude Code running in Cursor's built-in terminal. No source of this
///   relay belongs to that app, so its frames are always foreign.
enum ForeignHookHost: Equatable {
    case grokBuild(event: String)
    case grokBuildDesktop(event: String)

    static func detect(source: String, environment: [String: String], payload: [String: Any]) -> ForeignHookHost? {
        if source != RelaySource.grokbuild.rawValue,
           let event = nonEmpty(environment["GROK_HOOK_EVENT"]),
           nonEmpty(environment["GROK_SESSION_ID"]) != nil {
            return .grokBuild(event: event)
        }
        if nonEmpty(environment["CURSOR_VERSION"]) != nil,
           nonEmpty(payload["cursor_version"] as? String) != nil {
            return .grokBuildDesktop(event: nonEmpty(payload["hook_event_name"] as? String) ?? "unknown")
        }
        return nil
    }

    /// A foreign frame is dropped, never redirected to the host's own socket: when the host's own hooks are installed they run
    /// as well, and a redirect would deliver the event twice; when they are not, the host is not connected and nothing would read
    /// it. No stdout and exit 0 let the host carry on with its default behavior.
    ///
    /// The record goes to syslog, which macOS routes to the unified log under the relay's process name: stderr would reach the
    /// host's hook output on every event, and the bridge links no logging framework.
    static func logDropped(_ host: ForeignHookHost, source: String) {
        let (name, event): (String, String) = switch host {
        case .grokBuild(let event): ("grokbuild", event)
        case .grokBuildDesktop(let event): ("cursor", event)
        }
        let message = "foreign_host_hook_dropped host=\(name) source=\(source) event=\(event)"
        message.withCString { text in
            withVaList([text]) { vsyslog(LOG_NOTICE, "%s", $0) }
        }
    }
}
