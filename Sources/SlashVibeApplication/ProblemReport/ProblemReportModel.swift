import Combine
import Foundation
import SlashVibeDomain

/// One opening of the report dialog: it reads the log once, shows it, and sends it when the user asks. Nothing is sent
/// on its own, and nothing keeps running after `close()`.
@MainActor
public final class ProblemReportModel: ObservableObject {
    public enum LogState: Sendable, Equatable {
        case reading
        case ready(ProblemReportLog)
    }

    public enum SendState: Sendable, Equatable {
        case editing
        case sending
        case failed(ProblemReportUploadError)
        case sent(reportID: String)
    }

    @Published public var userDescription = ""
    @Published public private(set) var logState = LogState.reading
    @Published public private(set) var sendState = SendState.editing

    private let environment: ProblemReportEnvironment
    private let logSource: any ProblemReportLogSource
    private let uploader: any ProblemReportUploadPort
    private var readTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var lastSent: ProblemReport?

    public init(
        environment: ProblemReportEnvironment,
        logSource: any ProblemReportLogSource,
        uploader: any ProblemReportUploadPort
    ) {
        self.environment = environment
        self.logSource = logSource
        self.uploader = uploader
    }

    public var isDescriptionTooLong: Bool {
        userDescription.unicodeScalars.count > ProblemReport.descriptionLimit
    }

    public var canSend: Bool {
        guard case .ready = logState, !isDescriptionTooLong else { return false }
        switch sendState {
        case .editing, .failed: return true
        case .sending, .sent: return false
        }
    }

    /// Starts reading the log. Calling it again while reading, or once read, does nothing.
    public func open() {
        guard case .reading = logState, readTask == nil else { return }
        readTask = Task { [weak self, logSource, environment] in
            do {
                let log = try await logSource.snapshot(environment)
                guard !Task.isCancelled else { return }
                self?.logState = .ready(log)
            } catch is CancellationError {
                return
            } catch {
                preconditionFailure("A log source reports an unreadable log in its result: \(error)")
            }
        }
    }

    /// Sends what is on screen. A retry with the same description reuses the report, so the backend files it once; an
    /// edited description is a new report, or the new words would be lost to the earlier one.
    public func send() {
        guard canSend, case .ready(let log) = logState else { return }
        let report = lastSent.flatMap { $0.userDescription == userDescription ? $0 : nil }
            ?? ProblemReport(id: UUID(), userDescription: userDescription, log: log, environment: environment)
        lastSent = report
        sendState = .sending
        sendTask = Task { [weak self, uploader] in
            let outcome: SendState
            do {
                outcome = .sent(reportID: try await uploader.upload(report))
            } catch let error as ProblemReportUploadError {
                outcome = .failed(error)
            } catch is CancellationError {
                return
            } catch {
                preconditionFailure("An uploader throws only ProblemReportUploadError or CancellationError: \(error)")
            }
            guard !Task.isCancelled else { return }
            self?.sendState = outcome
        }
    }

    /// The dialog was closed: stops reading and abandons a send in progress.
    public func close() {
        readTask?.cancel()
        readTask = nil
        sendTask?.cancel()
        sendTask = nil
        if sendState == .sending { sendState = .editing }
    }
}
