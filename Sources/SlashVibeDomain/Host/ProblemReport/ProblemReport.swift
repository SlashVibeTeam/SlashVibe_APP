import Foundation

/// One report the user chose to send. A retry sends the same value, so the backend recognizes it by `id`.
public struct ProblemReport: Sendable, Equatable {
    /// Counted in Unicode scalars.
    public static let descriptionLimit = 1000

    public let id: UUID
    public let userDescription: String
    public let log: ProblemReportLog
    public let environment: ProblemReportEnvironment

    public init(id: UUID, userDescription: String, log: ProblemReportLog, environment: ProblemReportEnvironment) {
        self.id = id
        self.userDescription = userDescription
        self.log = log
        self.environment = environment
    }
}
