import Foundation
import OSLog
import SlashVibeDomain

/// The log source backed by the macOS system log. The app writes no log file of its own.
public struct SystemProblemReportLogSource: ProblemReportLogSource {
    typealias Reader = @Sendable (_ since: Date) throws -> [ProblemReportLogEntry]

    private static let window: TimeInterval = 24 * 60 * 60

    /// What the running process itself has logged.
    static let readCurrentRunLog: Reader = {
        try entries(in: OSLogStore(scope: .currentProcessIdentifier), since: $0)
    }

    private let processNames: Set<String>
    private let homeDirectory: String
    private let now: @Sendable () -> Date
    /// The saved log of all processes, across restarts. Needs an administrator account.
    private let readSavedLog: Reader
    /// What the running app process itself has logged.
    private let readCurrentRun: Reader

    /// - Parameter processNames: the app's own processes; other builds and test runners log under the same subsystem.
    public init(processNames: Set<String>) {
        self.init(
            processNames: processNames,
            homeDirectory: NSHomeDirectory(),
            now: { Date() },
            // The saved log is the whole Mac's: without the user, another account's lines would be sent.
            readSavedLog: { try Self.entries(in: OSLogStore.local(), since: $0, writtenBy: getuid()) },
            readCurrentRun: Self.readCurrentRunLog)
    }

    init(
        processNames: Set<String>,
        homeDirectory: String,
        now: @escaping @Sendable () -> Date,
        readSavedLog: @escaping Reader,
        readCurrentRun: @escaping Reader
    ) {
        self.processNames = processNames
        self.homeDirectory = homeDirectory
        self.now = now
        self.readSavedLog = readSavedLog
        self.readCurrentRun = readCurrentRun
    }

    public func snapshot(_ environment: ProblemReportEnvironment) async throws -> ProblemReportLog {
        // Reading is synchronous and takes many seconds, so it gets a task of its own, away from any actor.
        let reading = Task.detached(priority: .userInitiated) { try read(environment) }
        return try await withTaskCancellationHandler {
            try await reading.value
        } onCancel: {
            reading.cancel()
        }
    }

    private func read(_ environment: ProblemReportEnvironment) throws -> ProblemReportLog {
        let since = now().addingTimeInterval(-Self.window)
        var fallbackReasons: [String] = []
        func attempt(
            _ scope: ProblemReportLog.Scope, _ reader: Reader
        ) throws -> [ProblemReportLogEntry]? {
            do {
                // This filter decides what is sent; the predicate of the store query only narrows the reading.
                // Debug lines exist in Debug builds alone and may quote sessions and commands.
                return try reader(since).filter {
                    $0.subsystem == LogSubsystem.identifier && processNames.contains($0.process) && $0.date >= since
                        && $0.level != Self.name(of: .debug)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let reason = LogErrorLabel.describe(error)
                fallbackReasons.append(reason)
                SlashVibeLog.log("problem report cannot read the log scope=\(scope.rawValue) error=\(reason)",
                                 category: .problemReport, level: .warning)
                return nil
            }
        }

        let saved = try attempt(.last24Hours, readSavedLog)
        var entries = saved ?? []
        var scope: ProblemReportLog.Scope = saved == nil ? .unavailable : .last24Hours
        // A saved log that reads as empty may still be missing what this run holds.
        if entries.isEmpty, let currentRun = try attempt(.currentRun, readCurrentRun),
           saved == nil || !currentRun.isEmpty {
            if saved != nil {
                fallbackReasons.append("saved log is empty")
                SlashVibeLog.log("problem report found the saved log empty", category: .problemReport, level: .warning)
            }
            entries = currentRun
            scope = .currentRun
        }
        try Task.checkCancellation()
        return ProblemReportLogDocument.make(
            entries: entries, environment: environment, scope: scope, fallbackReasons: fallbackReasons,
            redaction: ProblemReportRedaction(homeDirectory: homeDirectory))
    }

    /// - Parameter user: whose lines to take; nil for a store that holds one process's own lines.
    private static func entries(
        in store: OSLogStore, since: Date, writtenBy user: uid_t? = nil
    ) throws -> [ProblemReportLogEntry] {
        // `userIdentifier` is not listed by `log help predicates`. A system that does not know it throws, and the
        // saved log then counts as unreadable: it is never read without the user. The current run's store names no
        // user, so it stays readable there.
        let predicate = user.map {
            NSPredicate(format: "subsystem == %@ AND userIdentifier == %@",
                        LogSubsystem.identifier, NSNumber(value: $0))
        } ?? NSPredicate(format: "subsystem == %@", LogSubsystem.identifier)
        let found = try store.getEntries(at: store.position(date: since), matching: predicate)
        var entries: [ProblemReportLogEntry] = []
        for entry in found {
            try Task.checkCancellation()
            guard let line = entry as? OSLogEntryLog else { continue }
            entries.append(ProblemReportLogEntry(
                date: line.date, level: name(of: line.level), subsystem: line.subsystem, category: line.category,
                process: line.process, processID: line.processIdentifier, message: line.composedMessage))
        }
        return entries
    }

    private static func name(of level: OSLogEntryLog.Level) -> String {
        switch level {
        case .undefined: "undefined"
        case .debug: "debug"
        case .info: "info"
        case .notice: "notice"
        case .error: "error"
        case .fault: "fault"
        @unknown default: "unknown"
        }
    }
}
