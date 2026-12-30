import Foundation
import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

private final class ReportMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, [String: String], String))?
    nonisolated(unsafe) static var requests: [(request: URLRequest, body: Data)] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        // Under URLProtocol the body arrives as a stream.
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        }
        Self.requests.append((request, body))
        do {
            let (status, headers, answer) = try handler(request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(answer.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private actor ReportTokenSource: AuthTokenSource {
    private var token: String?
    private let refreshError: (any Error)?

    init(token: String?, refreshError: (any Error)? = nil) {
        self.token = token
        self.refreshError = refreshError
    }

    func currentToken() async throws -> String {
        guard let token else { throw AuthTokenError.notAuthenticated }
        return token
    }

    func refresh() async throws -> String {
        if let refreshError { throw refreshError }
        token = "new-token"
        return "new-token"
    }

    var credentialState: LocalCredentialState { token == nil ? .absent : .present }
}

/// The parts of a multipart body by field name, split the way the backend splits it: by the boundary in the header.
func problemReportParts(of request: URLRequest, body: Data) throws -> [String: (head: String, content: Data)] {
    let type = try #require(request.value(forHTTPHeaderField: "Content-Type"))
    let boundary = try #require(type.components(separatedBy: "boundary=").last)
    let delimiter = Data("--\(boundary)".utf8)
    var pieces: [Data] = []
    var start = body.startIndex
    while let found = body.range(of: delimiter, in: start..<body.endIndex) {
        pieces.append(body.subdata(in: start..<found.lowerBound))
        start = found.upperBound
    }
    #expect(body.subdata(in: start..<body.endIndex) == Data("--\r\n".utf8))
    var parts: [String: (head: String, content: Data)] = [:]
    for piece in pieces.dropFirst() {
        let separator = try #require(piece.range(of: Data("\r\n\r\n".utf8)))
        let head = String(decoding: piece[piece.startIndex..<separator.lowerBound], as: UTF8.self)
        let name = try #require(head.components(separatedBy: "name=\"").dropFirst().first?
            .components(separatedBy: "\"").first)
        // Every part ends with the line break before the next boundary.
        parts[name] = (head, piece.subdata(in: separator.upperBound..<(piece.endIndex - 2)))
    }
    #expect(parts.count == pieces.count - 1)
    return parts
}

@Suite("Problem report upload", .serialized)
struct ProblemReportUploadClientTests {
    private static let endpoint = URL(string: "https://api.example.com/app/v1/problem-reports")!
    private static let accepted = #"{"report_id":"SV-7K3F9Q2D"}"#

    /// Bytes that are not text, including line breaks and dashes.
    private static let gzip = Data([0x1f, 0x8b, 0x0d, 0x0a, 0x2d, 0x2d, 0x00, 0xff, 0x0d, 0x0a])

    private func report(
        description: String = "it stopped", firmware: String? = "1.4.0",
        scope: ProblemReportLog.Scope = .currentRun
    ) -> ProblemReport {
        ProblemReport(
            id: UUID(), userDescription: description,
            log: ProblemReportLog(text: "log", gzip: Self.gzip, scope: scope),
            environment: ProblemReportEnvironment(
                appVersion: "1.2.3", appBuild: "45", osVersion: "14.5.0", firmwareVersion: firmware))
    }

    private func client(
        tokens: ReportTokenSource = ReportTokenSource(token: "old-token"),
        answering handler: @escaping (URLRequest) throws -> (Int, [String: String], String)
    ) -> ProblemReportUploadClient {
        ReportMockURLProtocol.requests = []
        ReportMockURLProtocol.handler = handler
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReportMockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        return ProblemReportUploadClient(
            endpoint: Self.endpoint,
            authenticatedSession: AuthenticatedURLSession(
                accessTokenProvider: tokens, session: session,
                recipientPolicy: TokenRecipientPolicy(allowedDomains: ["example.com"], allowsLoopback: false)),
            anonymousSession: session)
    }

    private var authorizations: [String?] {
        ReportMockURLProtocol.requests.map { $0.request.value(forHTTPHeaderField: "Authorization") }
    }

    @Test
    func aSignedInReportCarriesTheTokenAndEveryField() async throws {
        let report = report(description: "line one\r\n--slashvibe\r\nContent-Disposition: form-data; name=\"log\"")

        let reportID = try await client { _ in (201, [:], Self.accepted) }.upload(report)

        #expect(reportID == "SV-7K3F9Q2D")
        #expect(authorizations == ["Bearer old-token"])
        let sent = try #require(ReportMockURLProtocol.requests.first)
        #expect(sent.request.httpMethod == "POST")
        #expect(sent.request.url == Self.endpoint)
        #expect(sent.request.value(forHTTPHeaderField: "Content-Encoding") == nil)
        let fields = try problemReportParts(of: sent.request, body: sent.body)
        let texts = fields.filter { $0.key != "log" }.mapValues { String(decoding: $0.content, as: UTF8.self) }
        #expect(texts == [
            "client_report_id": report.id.uuidString,
            "app_version": "1.2.3",
            "os_version": "14.5.0",
            "firmware_version": "1.4.0",
            "log_scope": "current_run",
            "description": report.userDescription,
        ])
        #expect(fields["log"]?.content == Self.gzip)
        #expect(fields["log"]?.head.contains(#"filename="slashvibe-log.txt.gz""#) == true)
        #expect(fields["log"]?.head.contains("Content-Type: application/gzip") == true)
    }

    @Test
    func unknownFirmwareAndAnEmptyDescriptionAreLeftOut() async throws {
        _ = try await client { _ in (201, [:], Self.accepted) }.upload(report(description: " \n", firmware: nil))

        let sent = try #require(ReportMockURLProtocol.requests.first)
        let fields = try problemReportParts(of: sent.request, body: sent.body)
        #expect(fields["description"] == nil)
        #expect(fields["firmware_version"] == nil)
    }

    // Contract pinned: docs/modules/App/problem-report.md "Upload contract".
    @Test(arguments: [
        (ProblemReportLog.Scope.last24Hours, "last_24h"),
        (.currentRun, "current_run"),
        (.unavailable, "current_run"),
    ])
    func theBackendIsToldOnlyAScopeItAccepts(scope: ProblemReportLog.Scope, sentAs: String) async throws {
        _ = try await client { _ in (201, [:], Self.accepted) }.upload(report(scope: scope))

        let sent = try #require(ReportMockURLProtocol.requests.first)
        let field = try #require(try problemReportParts(of: sent.request, body: sent.body)["log_scope"])
        #expect(String(decoding: field.content, as: UTF8.self) == sentAs)
    }

    @Test
    func aSignedOutReportIsSentOnceWithoutAToken() async throws {
        let client = client(tokens: ReportTokenSource(token: nil)) { _ in (201, [:], Self.accepted) }

        _ = try await client.upload(report())

        #expect(authorizations == [nil])
    }

    @Test
    func aTokenStillRefusedAfterRefreshIsDroppedAndTheReportArrives() async throws {
        let client = client { request in
            request.value(forHTTPHeaderField: "Authorization") == nil ? (201, [:], Self.accepted) : (401, [:], "")
        }

        let reportID = try await client.upload(report())

        #expect(reportID == "SV-7K3F9Q2D")
        #expect(authorizations == ["Bearer old-token", "Bearer new-token", nil])
    }

    @Test(arguments: [AuthTokenError.refreshFailed, .sessionInvalidated(code: "AUTH_REFRESH_INVALID")])
    func aSessionThatCannotBeRefreshedSendsWithoutAToken(refreshError: AuthTokenError) async throws {
        let client = client(tokens: ReportTokenSource(token: "old-token", refreshError: refreshError)) { request in
            request.value(forHTTPHeaderField: "Authorization") == nil ? (201, [:], Self.accepted) : (401, [:], "")
        }

        _ = try await client.upload(report())

        #expect(authorizations == ["Bearer old-token", nil])
    }

    /// Cancelled, but not by the caller: the model would wait forever if this were reported as its own cancellation.
    @Test
    func aTokenRefreshCancelledElsewhereIsAFailureThatCanBeRetried() async {
        let tokens = ReportTokenSource(token: "old-token", refreshError: CancellationError())
        let client = client(tokens: tokens) { _ in (401, [:], "") }

        await #expect(throws: ProblemReportUploadError.retryable) { try await client.upload(report()) }
        #expect(authorizations == ["Bearer old-token"])
    }

    @Test(arguments: [URLError.Code.notConnectedToInternet, .timedOut, .networkConnectionLost, .cancelled])
    func aNetworkFailureIsNotSentAgain(code: URLError.Code) async {
        let client = client { _ in throw URLError(code) }

        await #expect(throws: ProblemReportUploadError.retryable) { try await client.upload(report()) }
        #expect(ReportMockURLProtocol.requests.count == 1)
    }

    @Test(arguments: [
        (429, ["Retry-After": "30"], "", ProblemReportUploadError.rateLimited(retryAfterSeconds: 30)),
        (429, [:], "", .rateLimited(retryAfterSeconds: nil)),
        (503, [:], "", .rejected),
        (400, [:], #"{"code":"BAD","message":"no"}"#, .rejected),
        (413, [:], "", .rejected),
        (500, [:], "", .retryable),
        (502, [:], "<html>", .retryable),
        (201, [:], "{}", .retryable),
        (201, [:], #"{"report_id":""}"#, .retryable),
        (200, [:], "<html>", .retryable),
    ])
    func answersMapToWhatTheUserCanDo(
        status: Int, headers: [String: String], body: String, expected: ProblemReportUploadError
    ) async {
        let client = client { _ in (status, headers, body) }

        await #expect(throws: expected) { try await client.upload(report()) }
    }
}
