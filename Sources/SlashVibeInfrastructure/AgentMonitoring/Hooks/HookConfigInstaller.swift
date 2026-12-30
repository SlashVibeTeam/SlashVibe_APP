import SlashVibeDeviceProtocols
import Foundation

/// Hook config installer — pure functions that mutate per-provider config files.
///
/// Writes / removes SlashVibe's managed hook entries to/from the provider config. sanitize clears SlashVibe entries of every generation (including historical ones) by the `markerNamespace`
/// prefix and keeps third-party hooks. install is idempotent.
/// Does not touch the file system (backup and read/write are performed by the caller).
public enum HookConfigInstaller {

    /// Marker namespace prefix of SlashVibe managed hooks. sanitize clears current and historical entries by this prefix
    /// (e.g. the older-generation `# slashvibe-claude-code-bridge`) to avoid old and new generations coexisting and double delivery; third-party hooks
    /// do not contain this prefix and are unaffected.
    public static let markerNamespace = "# slashvibe-"

    /// Whether the raw contents name a SlashVibe entry of any generation, also in a file that is not valid JSON.
    static func holdsManagedEntry(_ contents: Data) -> Bool {
        contents.range(of: Data(markerNamespace.utf8)) != nil
    }

    // MARK: - command generation

    /// `'<relayPath>' --source <source> --socket-path '<socketPath>' [--blocking] <marker>`
    /// (The marker carries its own `#` prefix, so it reads like a comment in the provider config file.)
    public static func command(for event: ManagedHookEvent, spec: HookCommandSpec) -> String {
        var cmd = "'\(spec.relayPath)' --source \(spec.source) --socket-path '\(spec.socketPath)'"
        if event.blocking { cmd += " --blocking" }
        cmd += " \(spec.marker)"
        return cmd
    }

    // MARK: - install

    public static func installConfig(
        existingData: Data?,
        command spec: HookCommandSpec,
        events: [ManagedHookEvent],
        format: HookProviderConfigFormat
    ) -> HookConfigMutation {
        let root = parseRoot(existingData) ?? [:]
        var entries: [String: Any] = [:]
        for event in events {
            entries[event.eventName] = managedHookEntry(for: event, spec: spec, format: format)
        }
        var moves: [HookConfigMutation.Move] = []
        let hooks = editing(
            root["hooks"] as? [String: Any] ?? [:], format: format, adding: entries,
            replaceInPlace: spec.source == "codex", moves: &moves)

        var newRoot = root
        newRoot["hooks"] = hooks
        guard let contents = serialize(newRoot) else {
            return HookConfigMutation(contents: existingData, changed: false, managedHooksPresent: false)
        }
        let changed = contents != (existingData ?? Data())
        var mutation = HookConfigMutation(contents: contents, changed: changed, managedHooksPresent: true)
        mutation.movedHandlers = moves
        return mutation
    }

    // MARK: - per-provider managed event catalog

    /// Timeout of a hook the app only observes. Its relay connects, sends and exits with nothing to wait for, so the timeout bounds
    /// only a relay that hangs — and the agent holds its turn for that whole time. A blocking hook waits for a real decision
    /// and carries its own timeout.
    public static let observeOnlyTimeout = 8

    /// The 13 Claude managed events. matcher `".*"` is for tool/agent_type events, `""` for events without a matcher.
    ///
    /// Only PermissionRequest is blocking (must return approve/deny). The app only observes the other events and never replies;
    /// a blocking relay there would wait out the whole hook timeout on every prompt submission and every turn end.
    public static let claudeManagedEvents: [ManagedHookEvent] = [
        .init(eventName: "SessionStart",         matcher: "",   timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "UserPromptSubmit",     matcher: nil,  timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "PreToolUse",            matcher: ".*", timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "PermissionRequest",    matcher: ".*", timeout: 86400,               blocking: true),
        .init(eventName: "Elicitation",          matcher: ".*", timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "ElicitationResult",    matcher: ".*", timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "PostToolUse",          matcher: ".*", timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "PostToolUseFailure",   matcher: ".*", timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "SubagentStart",        matcher: ".*", timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "SubagentStop",         matcher: ".*", timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "Stop",                 matcher: nil,  timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "StopFailure",          matcher: "",   timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "SessionEnd",           matcher: "",   timeout: observeOnlyTimeout, blocking: false),
    ]

    /// The 8 Codex managed events. Only PermissionRequest needs blocking (must return approve/deny): the app only observes
    /// the other events and need not return a response.
    ///
    /// Deliberately **does not manage SessionEnd** (verified): the desktop client
    /// fires SessionEnd on every session switch, and configuring that hook makes Codex run its session wrap-up flow on the switch path,
    /// making switching noticeably slower (the relay is already ~10ms; the cost is on the Codex side). Session-end cleanup is backstopped by
    /// liveness (expiry) + rollout archive detection (file moved into archived_sessions → sessionEnded).
    public static let codexManagedEvents: [ManagedHookEvent] = [
        .init(eventName: "SessionStart",         matcher: "",   timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "UserPromptSubmit",     matcher: nil,  timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "PreToolUse",           matcher: ".*", timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "PostToolUse",          matcher: ".*", timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "PermissionRequest",    matcher: ".*", timeout: 3600,               blocking: true),
        .init(eventName: "SubagentStart",        matcher: ".*", timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "SubagentStop",         matcher: ".*", timeout: observeOnlyTimeout, blocking: false),
        .init(eventName: "Stop",                 matcher: nil,  timeout: observeOnlyTimeout, blocking: false),
    ]

    // MARK: - uninstall

    /// Remove all managed hooks of the SlashVibe namespace (including historical generations), keep third-party. Idempotent.
    /// When the hooks table becomes empty the whole `hooks` key is removed; when the root object becomes empty, contents returns nil (the caller can delete the file).
    public static func uninstallConfig(
        existingData: Data?,
        format: HookProviderConfigFormat
    ) -> HookConfigMutation {
        guard let root = parseRoot(existingData), root["hooks"] is [String: Any] else {
            return HookConfigMutation(contents: existingData, changed: false, managedHooksPresent: false)
        }
        var newRoot = root
        var moves: [HookConfigMutation.Move] = []
        let sanitized = editing(root["hooks"] as? [String: Any] ?? [:], format: format, moves: &moves)
        if sanitized.isEmpty {
            newRoot.removeValue(forKey: "hooks")
        } else {
            newRoot["hooks"] = sanitized
        }
        guard !newRoot.isEmpty else {
            return HookConfigMutation(contents: nil, changed: true, managedHooksPresent: false)
        }
        guard let contents = serialize(newRoot) else {
            return HookConfigMutation(contents: existingData, changed: false, managedHooksPresent: true)
        }
        var mutation = HookConfigMutation(
            contents: contents,
            changed: contents != (existingData ?? Data()),
            managedHooksPresent: false
        )
        mutation.movedHandlers = moves
        return mutation
    }

    /// Refresh a dedicated Codex group in place so a later tool keeps its position. On removal, record the
    /// position of each surviving handler during the same pass, even when a group contains several commands.
    private static func editing(
        _ hooks: [String: Any], format: HookProviderConfigFormat,
        adding entries: [String: Any] = [:], replaceInPlace: Bool = false,
        moves: inout [HookConfigMutation.Move]
    ) -> [String: Any] {
        guard case .grouped = format else { preconditionFailure("pluginFiles format has no hooks JSON") }
        var result = hooks
        var pending = entries
        for (event, value) in hooks {
            guard let groups = value as? [Any], !groups.isEmpty else { continue }
            var kept: [Any] = []
            for (index, entry) in groups.enumerated() {
                guard var group = entry as? [String: Any], let handlers = group["hooks"] as? [Any] else {
                    kept.append(entry)
                    continue
                }
                var remaining: [Any] = []
                for (offset, handler) in handlers.enumerated() where !commandContainsMarker(handler) {
                    if index != kept.count || offset != remaining.count {
                        moves.append(.init(event: event, oldGroup: index, oldHandler: offset,
                                           newGroup: kept.count, newHandler: remaining.count))
                    }
                    remaining.append(handler)
                }
                if remaining.isEmpty && !handlers.isEmpty {
                    if replaceInPlace, let replacement = pending.removeValue(forKey: event) { kept.append(replacement) }
                } else {
                    group["hooks"] = remaining
                    kept.append(group)
                }
            }
            result[event] = kept.isEmpty ? nil : kept
        }
        for (event, entry) in pending { result[event] = (result[event] as? [Any] ?? []) + [entry] }
        return result
    }

    private static func commandContainsMarker(_ hook: Any) -> Bool {
        guard let dict = hook as? [String: Any],
              let command = dict["command"] as? String else { return false }
        return command.contains(markerNamespace)
    }

    // MARK: - managed hook entry generation

    private static func managedHookEntry(
        for event: ManagedHookEvent,
        spec: HookCommandSpec,
        format: HookProviderConfigFormat
    ) -> Any {
        let command = Self.command(for: event, spec: spec)
        switch format {
        case .grouped:
            return [
                "matcher": event.matcher ?? "",
                "hooks": [
                    ["type": "command", "command": command, "timeout": event.timeout] as [String: Any],
                ] as [Any],
            ] as [String: Any]
        case .pluginFiles:
            preconditionFailure("pluginFiles format has no hooks JSON")
        }
    }

    // MARK: - JSON helpers

    private static func parseRoot(_ data: Data?) -> [String: Any]? {
        guard let data, !data.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func serialize(_ root: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(root) else { return nil }
        return try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }
}
