import Foundation

/// The log of one problem report: `text` is what the user reads before sending, and `gzip` is exactly those bytes
/// compressed, which is what gets uploaded.
public struct ProblemReportLog: Sendable, Equatable {
    /// How far back the log reaches. The raw value is written in the log's header and, for the two scopes the backend
    /// accepts, in the upload's `log_scope` field.
    public enum Scope: String, Sendable {
        case last24Hours = "last_24h"
        /// The saved system log could not be read: only the running app process is covered.
        case currentRun = "current_run"
        /// No log could be read: the text is the header alone.
        case unavailable
    }

    public let text: String
    public let gzip: Data
    public let scope: Scope

    public init(text: String, gzip: Data, scope: Scope) {
        self.text = text
        self.gzip = gzip
        self.scope = scope
    }
}
