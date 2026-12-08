import Foundation
import SlashVibeDomain

/// A Grok Build session file SlashVibe cannot read: an unknown version or a changed structure. It is reported explicitly
/// (design/read-layer.md "Drift Contract for Private-Contract Resources"): the caller keeps what it tracks and logs the reason,
/// and an unreadable file never passes for "no sessions".
public enum GrokBuildFormatError: Error, Equatable, Sendable {
    case formatMismatch(String)
}

/// One entry of `$GROK_HOME/active_sessions.json`: a TUI that has a session open.
///
/// Source: `crates/codegen/xai-grok-active-sessions/src/lib.rs` of the open-source `xai-org/grok-build`
/// (`ActiveSession { session_id, pid, cwd, opened_at }`, serde's default snake_case). A clean exit removes the entry; a crash leaves
/// it behind, and Grok cleans it up by pid only when the next session registers. The entry alone does not prove the session is open.
public struct GrokBuildActiveSession: Equatable, Sendable {
    public let sessionID: String
    public let pid: Int32
    public let cwd: String?
    public let openedAt: Date?

    public init(sessionID: String, pid: Int32, cwd: String?, openedAt: Date?) {
        self.sessionID = sessionID
        self.pid = pid
        self.cwd = cwd
        self.openedAt = openedAt
    }

    /// Whether the process the entry records still holds it: the process is alive and started no later than the session was opened
    /// (a new process that took a reused pid started later). Without `opened_at` only the process being alive counts. A process
    /// whose state cannot be read neither holds nor releases the entry: the answer is `.unknown`.
    public func holder(processLaunchTime: (Int32) -> ProcessLaunchTimeQuery) -> HolderCheck {
        switch processLaunchTime(pid) {
        case .gone:
            return .notHeld
        case .unknown:
            return .unknown
        case .alive(let launchTime):
            if let openedAt, launchTime > openedAt.addingTimeInterval(Self.launchSlack) {
                return .notHeld
            }
            return .held(launchTime: launchTime)
        }
    }

    public enum HolderCheck: Equatable, Sendable {
        case held(launchTime: Date)
        case notHeld
        case unknown
    }

    /// The two times come from different clocks (the kernel's process table in microseconds, the UTC time Grok writes), so a
    /// rounding margin is allowed.
    static let launchSlack: TimeInterval = 2
}

/// Reads `active_sessions.json`. The required fields are the ones that recognize a session and its holder, `session_id` and `pid`;
/// a missing `cwd` or `opened_at` is delivered empty (design/read-layer.md "Drift Contract for Private-Contract Resources").
public enum GrokBuildActiveSessionsReader {
    /// A missing file is `.missing`: no TUI has a session open, or Grok Build was never used. A file that cannot be read is
    /// `.unreadable` with the reason.
    public static func read(at url: URL, fileManager: FileManager = .default) -> AgentRead<[GrokBuildActiveSession]> {
        guard let data = fileManager.contents(atPath: url.path) else {
            return fileManager.fileExists(atPath: url.path)
                ? .unreadable(reason: "active_sessions.json cannot be opened")
                : .missing
        }
        do {
            return .read(try parse(data))
        } catch GrokBuildFormatError.formatMismatch(let reason) {
            return .unreadable(reason: reason)
        } catch {
            return .unreadable(reason: String(describing: error))
        }
    }

    public static func parse(_ data: Data) throws -> [GrokBuildActiveSession] {
        // Grok itself writes an empty file for an empty list (`read_data_file` in the same source).
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return [] }
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            throw GrokBuildFormatError.formatMismatch("active_sessions.json is not a JSON array")
        }
        return try array.enumerated().map { index, element in
            guard let object = element as? [String: Any] else {
                throw GrokBuildFormatError.formatMismatch("active_sessions.json entry \(index) is not an object")
            }
            guard let sessionID = (object["session_id"] as? String)?.trimmingCharacters(in: .whitespaces),
                  !sessionID.isEmpty else {
                throw GrokBuildFormatError.formatMismatch("active_sessions.json entry \(index) missing session_id")
            }
            guard let pidNumber = object["pid"] as? NSNumber,
                  let pid = Int32(exactly: pidNumber.int64Value), pid > 0 else {
                throw GrokBuildFormatError.formatMismatch("active_sessions.json entry \(index) missing pid")
            }
            return GrokBuildActiveSession(
                sessionID: sessionID,
                pid: pid,
                cwd: (object["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                openedAt: (object["opened_at"] as? String).flatMap(GrokBuildTimestamp.parse)
            )
        }
    }
}

/// An RFC 3339 time as Grok (Rust chrono) writes it, with up to 9 fractional digits. Foundation reads at most milliseconds, so the
/// fraction is cut to 3 digits first.
enum GrokBuildTimestamp {
    static func parse(_ raw: String) -> Date? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if let dot = text.firstIndex(of: "."),
           let zone = text[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            let digits = text[text.index(after: dot)..<zone]
            text = String(text[..<dot]) + "." + String((digits + "000").prefix(3)) + String(text[zone...])
            return try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
        return try? Date(text, strategy: Date.ISO8601FormatStyle())
    }
}
