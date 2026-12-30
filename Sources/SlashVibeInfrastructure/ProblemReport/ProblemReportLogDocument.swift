import Foundation
import SlashVibeDomain

/// One line of the system log.
struct ProblemReportLogEntry: Sendable {
    let date: Date
    let level: String
    let subsystem: String
    let category: String
    let process: String
    let processID: Int32
    let message: String
}

/// Turns log entries into the report text and its compressed form: a header, then one line per entry, everything
/// masked, the oldest entries dropped until both fit what the backend accepts.
enum ProblemReportLogDocument {
    static let textByteLimit = 4 * 1024 * 1024
    static let gzipByteLimit = 512 * 1024

    static func make(
        entries: [ProblemReportLogEntry],
        environment: ProblemReportEnvironment,
        scope: ProblemReportLog.Scope,
        fallbackReasons: [String],
        redaction: ProblemReportRedaction
    ) -> ProblemReportLog {
        let timestamps = ISO8601DateFormatter()
        timestamps.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let lines = entries.map { entry in
            // A message stays on its own line, so it cannot pass for further entries.
            let message = entry.message.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .joined(separator: "\\n")
            return redaction.redact("\(timestamps.string(from: entry.date)) \(entry.level) \(entry.category) "
                                    + "\(entry.process)[\(entry.processID)] \(message)") + "\n"
        }

        func text(dropping dropped: Int) -> String {
            var header = [
                "SlashVibe problem report log",
                "app: \(environment.appVersion) (\(environment.appBuild))",
                "macOS: \(environment.osVersion)",
                "firmware: \(environment.firmwareVersion ?? "unknown")",
                "scope: \(scope.rawValue)",
                "first entry: \(dropped < entries.count ? timestamps.string(from: entries[dropped].date) : "none")",
                "last entry: \(dropped < entries.count ? timestamps.string(from: entries[entries.count - 1].date) : "none")",
                "dropped oldest entries: \(dropped)",
            ]
            if !fallbackReasons.isEmpty {
                header.append("fallback reason: \(fallbackReasons.joined(separator: "; "))")
            }
            return header.map { redaction.redact($0) + "\n" }.joined() + "\n" + lines[dropped...].joined()
        }

        // The first cut that fits the text limit. The header is estimated as it reads with every entry dropped, plus
        // room for the two times that then replace "none".
        var size = text(dropping: entries.count).utf8.count + 64
        var dropped = lines.count
        while dropped > 0, size + lines[dropped - 1].utf8.count <= textByteLimit {
            dropped -= 1
            size += lines[dropped].utf8.count
        }

        var body = text(dropping: dropped)
        var gzip = Gzip.compress(Data(body.utf8))
        if gzip.count > gzipByteLimit {
            // Binary search for the fewest further entries to drop: the compressed size cannot be predicted.
            var tooFew = dropped
            var enough = lines.count
            while enough - tooFew > 1 {
                let middle = (tooFew + enough) / 2
                if Gzip.compress(Data(text(dropping: middle).utf8)).count > gzipByteLimit {
                    tooFew = middle
                } else {
                    enough = middle
                }
            }
            body = text(dropping: enough)
            gzip = Gzip.compress(Data(body.utf8))
        }
        return ProblemReportLog(text: body, gzip: gzip, scope: scope)
    }
}
