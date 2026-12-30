/// Why a report did not arrive, as far as the user can act on it.
public enum ProblemReportUploadError: Error, Sendable, Equatable {
    /// Offline, timed out, a server error, or an answer that could not be read: sending again can work.
    case retryable
    /// Too many reports from here; `retryAfterSeconds` is nil when the backend did not say how long to wait.
    case rateLimited(retryAfterSeconds: Int?)
    /// The backend does not take this report: it is closed for reports, or refused this one.
    case rejected

    /// The seconds to sit out before sending again; nil when there is no wait or the backend did not name one.
    public var waitSeconds: Int? {
        if case .rateLimited(let seconds?) = self, seconds > 0 { seconds } else { nil }
    }
}
