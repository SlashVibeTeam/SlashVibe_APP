/// Sends a report to the backend and returns the number the user quotes to support.
/// Throws `ProblemReportUploadError`, or `CancellationError` when the caller's task was cancelled.
public protocol ProblemReportUploadPort: Sendable {
    func upload(_ report: ProblemReport) async throws -> String
}
