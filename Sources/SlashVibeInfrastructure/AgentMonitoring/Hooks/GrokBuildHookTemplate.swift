import Foundation

/// The hook file SlashVibe installs for Grok Build (`$GROK_HOME/hooks/slashvibe.json`; design/agents/grok-build.md "Hook installation").
///
/// `$GROK_HOME/hooks/*.json` is Grok's global hook directory: every file there is trusted, and each file belongs to one owner (Grok
/// 1.0.44 user guide `10-hooks.md`, "Hook Locations" and "The Hook JSON Format"). SlashVibe's file merges nobody else's JSON, so it
/// installs in the plugin-file form: a file of the same name without the marker is refused, uninstall removes only this file, and
/// the health patrol repairs by byte comparison.
///
/// The events are the set the guide's "A complete busy and idle indicator" needs, plus session start and end and the tool calls.
/// Every one is fire-and-forget: the relay writes no stdout and `Stop` lets the turn end. The timeout is written out as 5 seconds,
/// because the default of `Stop` and `PostToolUse` is the 600-second gate time, which an observing hook must not carry.
public enum GrokBuildHookTemplate {
    /// The marker in the command (a shell comment): install overwrites and uninstall deletes only a file of this name that carries it.
    public static let marker = "slashvibe-grokbuild-managed"
    public static let fileName = "slashvibe.json"

    public static let events = [
        "SessionStart", "SessionEnd", "UserPromptSubmit",
        "PreToolUse", "PostToolUse", "PostToolUseFailure",
        "Stop", "StopFailure", "StopCancelled",
    ]

    static let timeoutSeconds = 5

    public static let files: [HookPluginFile] = [HookPluginFile(name: fileName, template: template)]

    static let command = "'\(HookPluginFileInstaller.relayPathPlaceholder)' --source grokbuild "
        + "--socket-path '\(HookPluginFileInstaller.socketPathPlaceholder)' # \(marker)"

    /// Written out by hand rather than serialized, so the bytes the health patrol compares never depend on a serializer's layout.
    static let template: String = {
        let handler = #"{ "type": "command", "command": "\#(command)", "timeout": \#(timeoutSeconds) }"#
        let entries = events.map { #"    "\#($0)": [ { "hooks": [ \#(handler) ] } ]"# }
        return "{\n  \"hooks\": {\n" + entries.joined(separator: ",\n") + "\n  }\n}\n"
    }()
}
