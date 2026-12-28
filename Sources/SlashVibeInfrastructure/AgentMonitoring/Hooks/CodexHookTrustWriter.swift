import CommonCrypto
import Foundation
import SlashVibeDeviceProtocols

/// One-click trust writing for Codex hooks.
///
/// Codex 0.129+ applies a trust gate to every handler in the user-level hooks.json: an untrusted handler is skipped before its first run,
/// and the trust state persists in the `[hooks.state."<key>"]` sub-table of `~/.codex/config.toml`
/// (key = `"<absolute hooks.json path>:<event snake label>:<group index>:<handler index>"`,
/// value = `trusted_hash = "sha256:<hex>"`). There is no official installer API yet (openai/codex#21615),
/// so this writer writes trust entries on behalf of the user, under the authorization of the switch the user explicitly turns on in onboarding/settings.
///
/// The hash algorithm is reproduced from the open-source codex implementation (`hook_hash` in `codex-rs/hooks/src/engine/discovery.rs`
/// + `version_for_toml` in `codex-rs/config/src/fingerprint.rs`; verified byte by byte against local
/// 0.149.x / 0.151.0-alpha / 0.153.4): normalized identity `{event_name, matcher?, hooks:[{type,command,async,timeout normalized}]}`,
/// None fields omitted (TOML semantics); the matcher first goes through `matcher_pattern_for_event` normalization
/// (UserPromptSubmit / Stop do not support matcher, see `identityMatcher`),
/// then canonical JSON (keys sorted recursively + compact serialization), then sha256.
/// The algorithm is a private Codex implementation detail; the trust gate sets only a lower bound (trust mechanism introduced in 0.129.0), no upper bound. If upstream
/// changes the algorithm, discover it by diffing against the real config.toml after the user trusts via `/hooks` as ground truth; never silently pretend to be trusted.
public enum CodexHookTrustWriter {

    public enum TrustError: Error, Equatable {
        /// The codex executable was not found (version gate cannot run).
        case codexBinaryMissing
        /// codex was found, but the `--version` output cannot be parsed into a triple version (raw output snippet is carried in the case).
        /// Must be distinguished from a missing binary: reporting codexBinaryMissing would send troubleshooting to PATH / install locations.
        case codexVersionUnparsable(String)
        /// Version is outside the known trusted range.
        case unsupportedCodexVersion(String)
        case hooksJSONUnreadable
        /// After install, our managed group could not be located in hooks.json (install and trust state are inconsistent).
        case managedGroupNotFound(eventName: String)
    }

    public struct TrustEntry: Sendable, Equatable {
        public let key: String
        public let trustedHash: String

        public init(key: String, trustedHash: String) {
            self.key = key
            self.trustedHash = trustedHash
        }
    }

    /// Anchor of the verified algorithm range (against 0.149.1 / 0.151.0-alpha). The trust gate was introduced in 0.129.0;
    /// lower bound only: an upper bound would turn every routine Codex update into a "trust failure"; third-party
    /// tools with the same mechanism also block only old versions.
    static let minSupportedVersion = Semver(major: 0, minor: 129, patch: 0)

    // MARK: - version gate

    struct Semver: Comparable, CustomStringConvertible {
        let major: Int
        let minor: Int
        let patch: Int

        static func < (lhs: Semver, rhs: Semver) -> Bool {
            (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
        }

        var description: String { "\(major).\(minor).\(patch)" }

        init(major: Int, minor: Int, patch: Int) {
            self.major = major
            self.minor = minor
            self.patch = patch
        }

        init?(parsing text: String) {
            // Pre-release suffix ("0.151.0-alpha.7.1") does not take part in comparison; take the numeric triple body.
            let core = String(text.split(separator: "-", maxSplits: 1).first ?? Substring(text))
            let parts = core.split(separator: ".").compactMap { Int($0) }
            guard parts.count == 3 else { return nil }
            self.init(major: parts[0], minor: parts[1], patch: parts[2])
        }
    }

    /// Probe the version of the installed Codex (`codex --version`, resolved via install-location candidates). Not found → nil;
    /// output without a recognizable triple version also returns nil (error breakdown in `assertVersionSupported`).
    static func probeInstalledCodexVersion(
        process: @escaping @Sendable () -> String? = runCodexVersionCommand
    ) -> Semver? {
        guard let output = process() else { return nil }
        return parseVersion(fromOutput: output)
    }

    /// Parse the raw `--version` output. Real CLI output ends with a newline ("codex-cli 0.153.4\n"),
    /// and the trailing newline sticks to the version token after tokenizing, so `Int("4\n")` is nil and the triple cannot be completed — must
    /// trim first and then take the first parseable token (verified: without this step one-click trust never actually succeeded,
    /// while the unit-test stub had no newline and stayed all green).
    static func parseVersion(fromOutput output: String) -> Semver? {
        let token = output.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ")
            .map(String.init)
        return token.first(where: { Semver(parsing: $0) != nil }).flatMap(Semver.init(parsing:))
    }

    public static func assertVersionSupported() throws {
        try assertVersionSupported(process: runCodexVersionCommand)
    }

    static func assertVersionSupported(
        process: @escaping @Sendable () -> String?
    ) throws {
        // Empty output = no usable binary (candidate stdout has no version, and when the PATH fallback finds no command env
        // exits with code 127 and empty stdout); do not report "version unparseable" — that would be a parser problem,
        // and misclassifying would send troubleshooting from the install location to the parser.
        guard let output = process(),
              !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TrustError.codexBinaryMissing
        }
        guard let version = parseVersion(fromOutput: output) else {
            throw TrustError.codexVersionUnparsable(String(output.prefix(120)))
        }
        guard version >= minSupportedVersion else {
            throw TrustError.unsupportedCodexVersion(version.description)
        }
    }

    /// The restricted PATH of a GUI process usually has no codex (e.g. the CLI bundled in ChatGPT.app lives only inside the app bundle).
    /// Probe common install locations in order and take the first executable hit; if none, fall back to PATH.
    /// The candidate list shares its source with the quota app-server (`CodexCLILocator`).
    static var codexBinaryCandidates: [String] {
        CodexCLILocator.executableCandidates
    }

    static func runCodexVersionCommand() -> String? {
        for path in codexBinaryCandidates where FileManager.default.isExecutableFile(atPath: path) {
            // Do not treat empty output as success: this candidate may print the version only to stderr, so try the next candidate
            // instead of short-circuiting the whole probe.
            if let output = runVersionCommand(executablePath: path, viaEnv: false),
               !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return output
            }
        }
        return runVersionCommand(executablePath: "codex", viaEnv: true)
    }

    private static func runVersionCommand(executablePath: String, viaEnv: Bool) -> String? {
        let process = Process()
        if viaEnv {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [executablePath, "--version"]
        } else {
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = ["--version"]
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }

    // MARK: - entries computation (from the installed hooks.json)

    /// Compute the trust entries of our managed handlers from the final on-disk hooks.json content.
    /// Group / handler indexes are resolved by actual position in the event array (indexes shift when third-party hooks come first).
    public static func trustEntries(
        hooksJSONData: Data,
        hooksJSONPath: String,
        marker: String
    ) throws -> [TrustEntry] {
        guard
            let root = try? JSONSerialization.jsonObject(with: hooksJSONData) as? [String: Any],
            let hooks = root["hooks"] as? [String: Any]
        else {
            throw TrustError.hooksJSONUnreadable
        }

        var entries: [TrustEntry] = []
        for (eventPascalCase, rawGroups) in hooks {
            guard let eventLabel = eventKeyLabel(eventPascalCase) else { continue }
            guard let groups = rawGroups as? [[String: Any]] else { continue }
            for (groupIndex, group) in groups.enumerated() {
                guard let groupHandlers = group["hooks"] as? [[String: Any]] else { continue }
                for (handlerIndex, handler) in groupHandlers.enumerated() {
                    guard let command = handler["command"] as? String,
                          command.contains(marker)
                    else { continue }
                    let identity = normalizedIdentity(
                        eventLabel: eventLabel,
                        matcher: group["matcher"] as? String,
                        handler: handler
                    )
                    let key = "\(hooksJSONPath):\(eventLabel):\(groupIndex):\(handlerIndex)"
                    entries.append(TrustEntry(key: key, trustedHash: trustHash(of: identity)))
                }
            }
        }
        return entries
    }

    /// Normalized identity (corresponds to discovery.rs `hook_hash`): a single-handler group + event snake label.
    /// None fields omitted; the matcher first goes through `matcher_pattern_for_event` normalization (see
    /// `identityMatcher`); timeout follows the normalization rule (SessionEnd / Interrupt clamped to
    /// 1...3s, others default to 600s with a floor of 1).
    static func normalizedIdentity(
        eventLabel: String,
        matcher: String?,
        handler: [String: Any]
    ) -> [String: Any] {
        var identity: [String: Any] = ["event_name": eventLabel]
        if let matcher = identityMatcher(eventLabel: eventLabel, matcher: matcher) {
            identity["matcher"] = matcher
        }
        identity["hooks"] = [normalizedHandler(handler, eventLabel: eventLabel)]
        return identity
    }

    /// Mirror of Codex `matcher_pattern_for_event` (discovery.rs): `UserPromptSubmit` /
    /// `Stop` events **do not support matcher**; when computing the identity hash, whatever hooks.json configures (including "")
    /// is treated as None (field omitted). Other events keep the matcher as-is ("" means match-all, which is valid).
    /// Verified: without this normalization, hooks with a `.*` matcher still stay trusted, but entries with matcher "" for
    /// user_prompt_submit / stop are judged by Codex as hash mismatch and the trust button reappears.
    static func identityMatcher(eventLabel: String, matcher: String?) -> String? {
        guard let matcher, !matcherUnsupportedEvents.contains(eventLabel) else { return nil }
        return matcher
    }

    /// Events that do not support matcher (snake labels). If upstream extends this list, discover it by diffing against the real config.toml after trust via /hooks.
    static let matcherUnsupportedEvents: Set<String> = ["user_prompt_submit", "stop"]

    private static func normalizedHandler(_ handler: [String: Any], eventLabel: String) -> [String: Any] {
        var normalized: [String: Any] = [
            "type": "command",
            "command": handler["command"] as? String ?? "",
            "async": handler["async"] as? Bool ?? false,
            "timeout": normalizedTimeout(
                raw: handler["timeout"] as? Int,
                eventLabel: eventLabel
            ),
        ]
        if let commandWindows = handler["commandWindows"] as? String {
            normalized["commandWindows"] = commandWindows
        }
        if let statusMessage = handler["statusMessage"] as? String {
            normalized["statusMessage"] = statusMessage
        }
        if let additionalContextLimit = handler["additionalContextLimit"] as? Int {
            normalized["additionalContextLimit"] = additionalContextLimit
        }
        return normalized
    }

    private static func normalizedTimeout(raw: Int?, eventLabel: String) -> Int {
        switch eventLabel {
        case "session_end", "interrupt":
            let value = raw ?? 1
            return min(max(value, 1), 3)
        default:
            return max(raw ?? 600, 1)
        }
    }

    /// codex `hook_event_key_label`: PascalCase event name → snake label; unknown events return nil (skipped).
    static func eventKeyLabel(_ eventName: String) -> String? {
        switch eventName {
        case "PreToolUse": return "pre_tool_use"
        case "PermissionRequest": return "permission_request"
        case "PostToolUse": return "post_tool_use"
        case "PreCompact": return "pre_compact"
        case "PostCompact": return "post_compact"
        case "SessionStart": return "session_start"
        case "SessionEnd": return "session_end"
        case "UserPromptSubmit": return "user_prompt_submit"
        case "SubagentStart": return "subagent_start"
        case "SubagentStop": return "subagent_stop"
        case "Stop": return "stop"
        case "Interrupt": return "interrupt"
        default: return nil
        }
    }

    /// `version_for_toml`: canonical JSON (keys sorted recursively + compact) → sha256 → "sha256:<hex>".
    static func trustHash(of identity: [String: Any]) -> String {
        // .sortedKeys without prettyPrinted = compact with deterministic key order; .withoutEscapingSlashes +
        // non-ASCII not escaped, to match the compact serialization bytes of serde_json.
        guard JSONSerialization.isValidJSONObject(identity),
              let data = try? JSONSerialization.data(
                  withJSONObject: identity,
                  options: [.sortedKeys, .withoutEscapingSlashes]
              )
        else {
            preconditionFailure("Codex trust identity must be a valid JSON object: \(identity)")
        }
        let digest = sha256(data)
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256(_ data: Data) -> [UInt8] {
        var hash = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBytes { buffer in
            _ = CC_SHA256(buffer.baseAddress, CC_LONG(buffer.count), &hash)
        }
        return hash
    }

    // MARK: - Read-only trust verification (health patrol)

    /// Read-only trust verification: compare the expected entries computed from hooks.json against the existing trust sub-tables in config.toml,
    /// and return the expected entries whose key is missing or hash mismatches (empty = all trust in place).
    /// Pure content computation: no process spawn, no version gate — the patrol runs every tick,
    /// while `codex --version` and write-back are left to the repair path.
    public static func missingTrustEntries(
        hooksJSONData: Data,
        hooksJSONPath: String,
        marker: String,
        configTomlData: Data
    ) throws -> [TrustEntry] {
        let expected = try trustEntries(
            hooksJSONData: hooksJSONData,
            hooksJSONPath: hooksJSONPath,
            marker: marker
        )
        let existing = existingTrustedHashes(inConfigTomlData: configTomlData)
        return expected.filter { existing[$0.key] != $0.trustedHash }
    }

    /// Mapping from key to trusted_hash for each `[hooks.state."<key>"]` sub-table in config.toml.
    static func existingTrustedHashes(inConfigTomlData data: Data) -> [String: String] {
        guard let text = String(data: data, encoding: .utf8) else { return [:] }
        var hashes: [String: String] = [:]
        for (key, range) in trustSectionRanges(in: text) {
            for line in text[range].split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("trusted_hash"),
                      let equalsIndex = trimmed.firstIndex(of: "=") else { continue }
                hashes[key] = trimmed[trimmed.index(after: equalsIndex)...].prefix { $0 != "#" }
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
        }
        return hashes
    }

    // MARK: - config.toml trust entry read/write (line-level editing, idempotent)

    /// Merge trust entries into config.toml content: an existing `[hooks.state."<key>"]` has its hash updated in place,
    /// a missing one is appended to the end of the file as a sub-table (appending a table header in TOML is always valid and never produces duplicate keys).
    public static func mergingTrustEntries(
        _ entries: [TrustEntry],
        intoConfigTomlData configTomlData: Data
    ) -> Data {
        guard var text = String(data: configTomlData, encoding: .utf8) else { return configTomlData }

        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        for entry in entries {
            if let range = trustSectionRanges(in: text).first(where: { $0.0 == entry.key })?.1 {
                text = replacingTrustedHash(of: range, in: text, with: entry.trustedHash)
            } else {
                if !text.hasSuffix(newline), !text.isEmpty { text += newline }
                text += [ "", "[hooks.state.\"\(entry.key)\"]", "trusted_hash = \"\(entry.trustedHash)\"", "" ]
                    .joined(separator: newline)
            }
        }
        return Data(text.utf8)
    }

    /// Keys Codex itself writes into a hook state table (`HookStateToml` in codex-rs/config/src/hook_config.rs).
    private static let hookStateKeys: Set<String> = ["enabled", "trusted_hash", "trusted_content_hash"]

    /// Remove the trust held by the `[hooks.state."<key>"]` sub-tables of the given keys (for uninstall).
    /// Throws, rather than edit, when the text is not UTF-8 or ends inside a multi-line value.
    public static func removingTrustEntries(
        keys: Set<String>,
        fromConfigTomlData configTomlData: Data
    ) throws -> Data {
        guard !keys.isEmpty else { return configTomlData }
        guard var text = String(data: configTomlData, encoding: .utf8), scanLines(text).isComplete else {
            throw HookInstaller.InstallError.unsupportedConfiguration
        }
        for (key, range) in trustSectionRanges(in: text).reversed() where keys.contains(key) {
            text.replaceSubrange(range, with: removingHookState(from: String(text[range])))
        }
        return Data(text.utf8)
    }

    /// A table holding only hook state goes away, comment lines aside. A table holding anything else keeps its header
    /// and loses only `trusted_hash`: without the header those settings would fall into the preceding table.
    private static func removingHookState(from section: String) -> String {
        var statements: [Substring] = []
        for line in scanLines(section).lines {
            if line.isTopLevel {
                statements.append(section[line.range])
            } else if let last = statements.indices.last {
                statements[last] = section[statements[last].startIndex..<line.range.upperBound]
            }
        }
        let header = statements.removeFirst()
        let settings = statements.map { statement -> (key: String?, text: Substring) in
            let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
            let isSetting = !trimmed.isEmpty && !trimmed.hasPrefix("#")
            return (isSetting ? trimmed.prefix { $0 != "=" }.trimmingCharacters(in: .whitespaces) : nil, statement)
        }
        if settings.allSatisfy({ $0.key.map(hookStateKeys.contains) ?? true }) {
            return settings.filter { $0.key == nil && $0.text.contains("#") }.map { String($0.text) }.joined()
        }
        return String(header) + settings.filter { $0.key != "trusted_hash" }.map { String($0.text) }.joined()
    }

    /// Parse the full section of each `[hooks.state."<key>"]` sub-table in config.toml (from the header line to before the next table header).
    private static func trustSectionRanges(in text: String) -> [(String, Range<String.Index>)] {
        var sections: [(String, Range<String.Index>)] = []
        var current: (key: String, start: String.Index)?
        for (range, isTopLevel) in scanLines(text).lines where isTopLevel {
            let line = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("[") else { continue }
            if let current { sections.append((current.key, current.start..<range.lowerBound)) }
            current = trustSectionKey(of: line).map { ($0, range.lowerBound) }
        }
        if let current { sections.append((current.key, current.start..<text.endIndex)) }
        return sections
    }

    /// The lines of a TOML text with their endings ("\n" or "\r\n"), each marked by whether it starts outside every
    /// multi-line string and bracket, and whether the text ends outside them all. Reads UTF-8 bytes: a combining mark
    /// after a quote merges with it into one Character.
    private static func scanLines(
        _ text: String
    ) -> (lines: [(range: Range<String.Index>, isTopLevel: Bool)], isComplete: Bool) {
        let bytes = text.utf8
        var lines: [(range: Range<String.Index>, isTopLevel: Bool)] = []
        var lineStart = bytes.startIndex
        var startsTopLevel = true
        var quote: UInt8?
        var isMultiline = false
        var inComment = false
        var depth = 0
        var hasStrayCloser = false
        var index = bytes.startIndex

        /// Length of the run of `byte` starting at `index`, counted up to `limit`.
        func run(of byte: UInt8, upTo limit: Int) -> Int {
            bytes[index...].prefix(limit).prefix { $0 == byte }.count
        }

        while index < bytes.endIndex {
            let byte = bytes[index]
            var width = 1
            if byte == UInt8(ascii: "\n") {
                let next = bytes.index(after: index)
                lines.append((lineStart..<next, startsTopLevel))
                lineStart = next
                inComment = false
                if !isMultiline { quote = nil }
                startsTopLevel = quote == nil && depth == 0
            } else if inComment {
                // Nothing in a comment opens or closes a value.
            } else if let open = quote {
                if byte == UInt8(ascii: "\\"), open == UInt8(ascii: "\"") {
                    // An escaped byte is content; a line end is still counted as one.
                    if bytes[index...].dropFirst().first != UInt8(ascii: "\n") { width = 2 }
                } else if byte == open {
                    // Up to two quotes before the closing three are content.
                    width = isMultiline ? run(of: open, upTo: 5) : 1
                    if !isMultiline || width >= 3 {
                        quote = nil
                        isMultiline = false
                    }
                }
            } else {
                switch byte {
                case UInt8(ascii: "#"):
                    inComment = true
                case UInt8(ascii: "\""), UInt8(ascii: "'"):
                    quote = byte
                    isMultiline = run(of: byte, upTo: 3) == 3
                    if isMultiline { width = 3 }
                case UInt8(ascii: "["), UInt8(ascii: "{"):
                    depth += 1
                case UInt8(ascii: "]"), UInt8(ascii: "}"):
                    if depth == 0 { hasStrayCloser = true } else { depth -= 1 }
                default:
                    break
                }
            }
            index = bytes.index(index, offsetBy: width, limitedBy: bytes.endIndex) ?? bytes.endIndex
        }
        if lineStart < bytes.endIndex { lines.append((lineStart..<bytes.endIndex, startsTopLevel)) }
        return (lines, !isMultiline && depth == 0 && !hasStrayCloser)
    }

    private static func trustSectionKey(of line: String) -> String? {
        guard line.hasPrefix("[hooks.state.\""), let end = line.range(of: "\"]") else { return nil }
        return String(line[..<end.lowerBound].dropFirst("[hooks.state.\"".count))
    }

    private static func replacingTrustedHash(
        of range: Range<String.Index>,
        in text: String,
        with hash: String
    ) -> String {
        let section = String(text[range])
        let newline = section.contains("\r\n") ? "\r\n" : "\n"
        var lines = section.components(separatedBy: newline)
        if let index = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("trusted_hash") }) {
            let comment = lines[index].firstIndex(of: "#").map { " " + lines[index][$0...] } ?? ""
            lines[index] = "trusted_hash = \"\(hash)\"" + comment
        } else if let headerIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("[hooks.state.") }) {
            lines.insert("trusted_hash = \"\(hash)\"", at: headerIndex + 1)
        }
        return text[..<range.lowerBound] + lines.joined(separator: newline) + text[range.upperBound...]
    }
}
