import Foundation
import SlashVibeDomain

/// `POST /app/v1/problem-reports` (docs/modules/App/problem-report.md, "Upload contract"). Sign-in is optional: the
/// report carries the account when a token can be had, and is sent without one otherwise.
public struct ProblemReportUploadClient: ProblemReportUploadPort {
    private let endpoint: URL
    private let authenticatedSession: AuthenticatedURLSession
    private let anonymousSession: URLSession

    public init(endpoint: URL, authenticatedSession: AuthenticatedURLSession, anonymousSession: URLSession = .shared) {
        self.endpoint = endpoint
        self.authenticatedSession = authenticatedSession
        self.anonymousSession = anonymousSession
    }

    public func upload(_ report: ProblemReport) async throws -> String {
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await send(Self.request(for: report, endpoint: endpoint))
        } catch {
            // The model leaves a cancelled send alone, so only this task's own cancellation may be reported as one:
            // work cancelled elsewhere, such as a shared token refresh, is a failure the user can retry.
            if Task.isCancelled { throw CancellationError() }
            log("problem report upload failed error=\(LogErrorLabel.describe(error)) \(report.log.uploadMetrics)", level: .warning)
            throw ProblemReportUploadError.retryable
        }

        let status = response.statusCode
        if let receipt = Self.acceptedReceipt(in: data, status: status, for: report.log) {
            log(receipt.notice, level: .notice)
            return receipt.id
        }
        log("problem report upload failed status=\(status) \(report.log.uploadMetrics)", level: .warning)
        throw Self.failure(status: status, response: response)
    }

    /// The dialog needs the receipt verbatim. The notice can become part of a later problem report.
    static func acceptedReceipt(in data: Data, status: Int, for log: ProblemReportLog) -> (id: String, notice: String)? {
        guard (200..<300).contains(status),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              !receipt.reportID.isEmpty else { return nil }
        return (receipt.reportID, "problem report uploaded status=\(status) \(log.uploadMetrics)")
    }

    /// The signed-in request first. When no token can be had, or the backend still refuses it after a refresh, the
    /// report goes once without one. A transport failure is not sent again: the first request may have arrived.
    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let answer = try await authenticatedSession.data(for: request)
            guard answer.1.statusCode == 401 else { return answer }
            log("problem report continues without an account: status=401", level: .notice)
        } catch let error as URLError {
            throw error
        } catch let error as AuthenticatedURLSessionError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log("problem report continues without an account: \(LogErrorLabel.describe(error))", level: .notice)
        }
        try Task.checkCancellation()
        let (data, response) = try await anonymousSession.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw AuthenticatedURLSessionError.invalidResponse }
        return (data, response)
    }

    static func request(for report: ProblemReport, endpoint: URL) -> URLRequest {
        // Random per request, so neither the description nor the compressed log can be written to contain it.
        let boundary = "slashvibe-\(UUID().uuidString)"
        var body = Data()
        func part(_ disposition: String, type: String? = nil, _ content: Data) {
            var head = "--\(boundary)\r\nContent-Disposition: form-data; \(disposition)\r\n"
            if let type { head += "Content-Type: \(type)\r\n" }
            body.append(Data((head + "\r\n").utf8))
            body.append(content)
            body.append(Data("\r\n".utf8))
        }
        func field(_ name: String, _ value: String) {
            part("name=\"\(name)\"", Data(value.utf8))
        }

        field("client_report_id", report.id.uuidString)
        field("app_version", report.environment.appVersion)
        field("os_version", report.environment.osVersion)
        if let firmware = report.environment.firmwareVersion { field("firmware_version", firmware) }
        field("log_scope", Self.wireScope(report.log.scope))
        if !report.userDescription.allSatisfy(\.isWhitespace) { field("description", report.userDescription) }
        // The file is the content itself: a `Content-Encoding` header would make the backend unpack it on arrival.
        part("name=\"log\"; filename=\"slashvibe-log.txt.gz\"", type: "application/gzip", report.log.gzip)
        body.append(Data("--\(boundary)--\r\n".utf8))

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        // Without a token the request must not identify the user some other way.
        request.httpShouldHandleCookies = false
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    /// The backend refuses a report whose `log_scope` is not `last_24h` or `current_run`. A report with no readable log
    /// claims the narrower one; its log text says `unavailable` and why.
    private static func wireScope(_ scope: ProblemReportLog.Scope) -> String {
        switch scope {
        case .last24Hours, .currentRun: scope.rawValue
        case .unavailable: ProblemReportLog.Scope.currentRun.rawValue
        }
    }

    private static func failure(status: Int, response: HTTPURLResponse) -> ProblemReportUploadError {
        switch status {
        case 429:
            let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) }
            return .rateLimited(retryAfterSeconds: seconds.flatMap { $0 >= 0 ? $0 : nil })
        case 503: return .rejected
        // A success status reaches here only when its report number could not be read.
        case 200..<300, 408, 500..<600: return .retryable
        default: return .rejected
        }
    }

    private func log(_ message: String, level: LogLevel) {
        SlashVibeLog.log(message, category: .problemReport, level: level)
    }

    private struct Receipt: Decodable {
        let reportID: String

        enum CodingKeys: String, CodingKey {
            case reportID = "report_id"
        }
    }
}

private extension ProblemReportLog {
    var uploadMetrics: String { "bytes=\(gzip.count) scope=\(scope.rawValue)" }
}
