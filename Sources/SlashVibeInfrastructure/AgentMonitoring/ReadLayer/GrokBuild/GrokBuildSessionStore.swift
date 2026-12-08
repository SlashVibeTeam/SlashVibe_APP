import Foundation

/// The fields SlashVibe reads from a session's `summary.json`, the index entry inside its session directory.
///
/// Source: `struct Summary` in `crates/codegen/xai-grok-shell/src/session/persistence.rs` of the open-source `xai-org/grok-build`
/// (serde's default snake_case; `info` is `{ id, cwd }`). The only required field is `info.id`, which recognizes the session; any
/// other missing field is delivered empty (design/read-layer.md "Drift Contract for Private-Contract Resources").
public struct GrokBuildSessionSummary: Equatable, Sendable {
    public let sessionID: String
    public let cwd: String?
    /// `generated_title` (the automatic title or a `/rename`) first, else `session_summary`.
    public let title: String?
    /// The last real content write (`last_active_at`); nil on a version without the field. `updated_at` is not a fallback, because
    /// metadata writes move it too.
    public let lastActiveAt: Date?
    /// A subagent session or one hidden explicitly builds no card of its own.
    public let isHidden: Bool

    public init(sessionID: String, cwd: String?, title: String?, lastActiveAt: Date?, isHidden: Bool) {
        self.sessionID = sessionID
        self.cwd = cwd
        self.title = title
        self.lastActiveAt = lastActiveAt
        self.isHidden = isHidden
    }
}

/// Grok Build's session directory: `$GROK_HOME/sessions/<encoded cwd>/<session-id>/`.
///
/// The cwd encoding (`encode_cwd_dirname` in `crates/codegen/xai-grok-config/src/paths.rs` of the same repository) is URL encoding
/// (`urlencoding::encode`, which keeps only `A–Z a–z 0–9 - _ . ~`); a result longer than 255 bytes becomes
/// `{slug}-{first 16 of blake3}`, with the original path in the group directory's `.cwd` file. SlashVibe computes no blake3: it uses
/// the direct encoding when it hits, else it looks one level into the group directories for a `<session-id>` child.
public enum GrokBuildSessionStore {
    public static func sessionsRoot(home: URL) -> URL {
        home.appendingPathComponent("sessions", isDirectory: true)
    }

    /// nil when the directory is not found: the session has not written it yet, or Grok uses another `GROK_HOME` than SlashVibe sees.
    public static func sessionDirectory(
        home: URL, sessionID: String, cwd: String?, fileManager: FileManager = .default
    ) -> URL? {
        let root = sessionsRoot(home: home)
        if let cwd, let encoded = encodeCwd(cwd), encoded.utf8.count <= 255 {
            let direct = root.appendingPathComponent(encoded, isDirectory: true)
                .appendingPathComponent(sessionID, isDirectory: true)
            if fileManager.fileExists(atPath: direct.appendingPathComponent("summary.json").path) {
                return direct
            }
        }
        guard let groups = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return nil }
        for group in groups {
            let candidate = group.appendingPathComponent(sessionID, isDirectory: true)
            if fileManager.fileExists(atPath: candidate.appendingPathComponent("summary.json").path) {
                return candidate
            }
        }
        return nil
    }

    static func encodeCwd(_ cwd: String) -> String? {
        var unreserved = CharacterSet(charactersIn: "-_.~")
        unreserved.formUnion(CharacterSet(charactersIn: "a"..."z"))
        unreserved.formUnion(CharacterSet(charactersIn: "A"..."Z"))
        unreserved.formUnion(CharacterSet(charactersIn: "0"..."9"))
        return cwd.addingPercentEncoding(withAllowedCharacters: unreserved)
    }

    /// nil when the file does not exist; throws `formatMismatch` when it cannot be read.
    public static func readSummary(in directory: URL, fileManager: FileManager = .default) throws -> GrokBuildSessionSummary? {
        let url = directory.appendingPathComponent("summary.json")
        guard let data = fileManager.contents(atPath: url.path) else { return nil }
        return try parseSummary(data)
    }

    public static func parseSummary(_ data: Data) throws -> GrokBuildSessionSummary {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw GrokBuildFormatError.formatMismatch("summary.json is not a JSON object")
        }
        guard let info = root["info"] as? [String: Any],
              let sessionID = visible(info["id"] as? String) else {
            throw GrokBuildFormatError.formatMismatch("summary.json missing info.id")
        }
        // The criterion of Grok's own `Summary::is_hidden`: an explicit `hidden` wins, else a `subagent*` kind is hidden.
        let derived = visible(root["session_kind"] as? String)?.hasPrefix("subagent") ?? false
        return GrokBuildSessionSummary(
            sessionID: sessionID,
            cwd: visible(info["cwd"] as? String),
            title: visible(root["generated_title"] as? String) ?? visible(root["session_summary"] as? String),
            lastActiveAt: (root["last_active_at"] as? String).flatMap(GrokBuildTimestamp.parse),
            isHidden: (root["hidden"] as? Bool) ?? derived
        )
    }

    private static func visible(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}
