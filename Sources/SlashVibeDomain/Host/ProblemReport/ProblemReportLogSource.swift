/// Reads this app's own log for a problem report. Reading takes seconds and runs off the caller's actor.
/// A log that cannot be read is reported inside the result (`ProblemReportLog.scope`); only cancellation throws.
public protocol ProblemReportLogSource: Sendable {
    func snapshot(_ environment: ProblemReportEnvironment) async throws -> ProblemReportLog
}
