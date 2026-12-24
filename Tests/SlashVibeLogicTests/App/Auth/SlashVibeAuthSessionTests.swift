import Foundation
import SlashVibeDeviceProtocols
import Testing
@testable import SlashVibeInfrastructure
import SlashVibeDomain

private final class RefreshCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }

    func snapshot() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

private func makeMockAuthClient(counter: RefreshCallCounter) -> SlashVibeAuthClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [AuthSessionMockURLProtocol.self]
    AuthSessionMockURLProtocol.refreshCounter = counter

    return SlashVibeAuthClient(
        authBaseURL: URL(string: TestFixtures.authBaseURL)!,
        userBaseURL: URL(string: TestFixtures.userBaseURL)!,
        session: URLSession(configuration: configuration),
        recipientPolicy: TestFixtures.recipientPolicy
    )
}

private final class AuthSessionMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var refreshCounter: RefreshCallCounter?
    nonisolated(unsafe) static var responseMode: AuthSessionMockResponseMode = .success
    /// The `refresh_token` of each revocation request, in arrival order.
    nonisolated(unsafe) static var submittedRevocations: [String] = []
    nonisolated(unsafe) static var revocationIsOffline = false

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let path = request.url?.path ?? ""

        if path == "/app/v1/auth/revoke" {
            #expect(request.httpMethod == "POST")
            if let token = submittedToken() { Self.submittedRevocations.append(token) }
            if Self.revocationIsOffline {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            respond(statusCode: 200, body: #"{"revoked":true}"#)
            return
        }
        switch Self.responseMode {
        case .profileOnly:
            handleProfileOnly(path: path)
        case .success, .refreshInvalid, .serverError, .gatewayOutage, .networkFailure:
            handleRefresh(path: path)
        }
    }

    private func handleProfileOnly(path: String) {
        guard path == "/app/v1/user/me" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        respond(
            statusCode: 200,
            body: """
            {"user":{"id":"sub-1","email":"admin@test.dev","displayName":"Alex","createdAt":1700000000}}
            """
        )
    }

    private func handleRefresh(path: String) {
        guard path == "/app/v1/auth/refresh" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        Self.refreshCounter?.increment()

        switch Self.responseMode {
        case .success:
            respond(
                statusCode: 200,
                body: """
                {"access_token":"access-refreshed","refresh_token":"refresh-next","token_type":"Bearer","expires_in":3600}
                """
            )
        case .refreshInvalid:
            respond(
                statusCode: 401,
                body: """
                {"code":"AUTH_REFRESH_INVALID","message":"invalid or expired refresh token"}
                """
            )
        case .serverError:
            respond(
                statusCode: 500,
                body: """
                {"code":"INTERNAL","message":"internal error"}
                """
            )
        case .gatewayOutage:
            respond(statusCode: 503, body: "<html><body>Service Unavailable</body></html>")
        case .networkFailure:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .profileOnly:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
        }
    }

    private func submittedToken() -> String? {
        guard let body = request.httpBodyStream.map(Self.readAll) ?? request.httpBody else { return nil }
        return (try? JSONSerialization.jsonObject(with: body) as? [String: String])?["refresh_token"]
    }

    private static func readAll(_ stream: InputStream) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        stream.open()
        defer { stream.close() }
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private func respond(statusCode: Int, body: String) {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private enum AuthSessionMockResponseMode {
    case success
    case refreshInvalid
    case serverError
    /// A gateway in front of the backend answers with its own error page, without an error code.
    case gatewayOutage
    case networkFailure
    case profileOnly
}

private final class AuthLogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func record(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

private final class SessionInvalidationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }

    func snapshot() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

@Suite("SlashVibeAuthSession", .serialized)
struct SlashVibeAuthSessionTests {

    @Test
    func concurrentRefreshHitsRefreshAPIOnce() async throws {
        AuthSessionMockURLProtocol.responseMode = .success
        let counter = RefreshCallCounter()
        let ephemeral = makeEphemeralDefaults("SlashVibeAuthSessionTests")
        defer { ephemeral.cleanup() }

        let credentials = LocalCredentialStore(defaults: ephemeral.defaults, origin: nil, keychainService: nil)
        try credentials.save(AuthTokenPair(accessToken: "access-stale", refreshToken: "refresh-token"))

        let session = SlashVibeAuthSession(
            credentials: credentials,
            makeAuthClient: { makeMockAuthClient(counter: counter) }
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    _ = try await session.refresh()
                }
            }
            try await group.waitForAll()
        }

        #expect(counter.snapshot() == 1)
        #expect(try credentials.load()?.accessToken == "access-refreshed")
        #expect(try credentials.load()?.refreshToken == "refresh-next")
        try await session.logout()
        #expect(try credentials.load() == nil)
    }

    @Test
    func refreshInvalidClearsSessionAndNotifies() async throws {
        AuthSessionMockURLProtocol.responseMode = .refreshInvalid
        let counter = RefreshCallCounter()
        let invalidations = SessionInvalidationCounter()
        let ephemeral = makeEphemeralDefaults("SlashVibeAuthSessionTests")
        defer { ephemeral.cleanup() }

        let credentials = LocalCredentialStore(defaults: ephemeral.defaults, origin: nil, keychainService: nil)
        try credentials.save(AuthTokenPair(accessToken: "access-stale", refreshToken: "refresh-token"))

        let session = SlashVibeAuthSession(
            credentials: credentials,
            makeAuthClient: { makeMockAuthClient(counter: counter) },
            onSessionInvalidated: { _ in invalidations.increment() }
        )

        do {
            _ = try await session.refresh()
            Issue.record("Expected refresh to throw")
        } catch let error as AuthTokenError {
            guard case .sessionInvalidated(let code) = error else {
                Issue.record("Expected sessionInvalidated, got \(error)")
                return
            }
            #expect(code == "AUTH_REFRESH_INVALID")
        }

        #expect(try credentials.load() == nil)
        #expect(invalidations.snapshot() == 1)
    }

    enum NonInvalidatingRefreshError: CaseIterable, Sendable {
        case serverError
        case networkFailure
    }

    /// A non-auth refresh failure (5xx / no network) keeps the local session and triggers no invalidation notification.
    @Test(arguments: NonInvalidatingRefreshError.allCases)
    func nonInvalidatingRefreshErrorKeepsSession(_ mode: NonInvalidatingRefreshError) async throws {
        AuthSessionMockURLProtocol.responseMode = mode == .serverError ? .serverError : .networkFailure
        let counter = RefreshCallCounter()
        let invalidations = SessionInvalidationCounter()
        let ephemeral = makeEphemeralDefaults("SlashVibeAuthSessionTests")
        defer { ephemeral.cleanup() }

        let credentials = LocalCredentialStore(defaults: ephemeral.defaults, origin: nil, keychainService: nil)
        try credentials.save(AuthTokenPair(accessToken: "access-stale", refreshToken: "refresh-token"))

        let session = SlashVibeAuthSession(
            credentials: credentials,
            makeAuthClient: { makeMockAuthClient(counter: counter) },
            onSessionInvalidated: { _ in invalidations.increment() }
        )

        switch mode {
        case .serverError:
            do {
                _ = try await session.refresh()
                Issue.record("Expected refresh to throw")
            } catch let error as AuthTokenError {
                guard case .refreshFailed = error else {
                    Issue.record("Expected refreshFailed, got \(error)")
                    return
                }
            }
        case .networkFailure:
            do {
                _ = try await session.refresh()
                Issue.record("Expected refresh to throw")
            } catch {
                #expect(error is URLError)
            }
        }

        #expect(try credentials.load()?.accessToken == "access-stale")
        #expect(try credentials.load()?.refreshToken == "refresh-token")
        #expect(invalidations.snapshot() == 0)
    }

    @Test
    func syncProfileUpdatesCachedDisplayName() async throws {
        AuthSessionMockURLProtocol.responseMode = .profileOnly
        let counter = RefreshCallCounter()
        let ephemeral = makeEphemeralDefaults("SlashVibeAuthSessionTests")
        defer { ephemeral.cleanup() }

        let credentials = LocalCredentialStore(defaults: ephemeral.defaults, origin: nil, keychainService: nil)
        try credentials.save(AuthTokenPair(accessToken: "access-token", refreshToken: "refresh-token"))

        let session = SlashVibeAuthSession(
            credentials: credentials,
            makeAuthClient: { makeMockAuthClient(counter: counter) }
        )

        await session.syncProfile()

        #expect(session.displayUsername == "admin@test.dev")
        #expect(session.displayName == "Alex")
    }

    @Test
    func clearLocalSessionRemovesCachedProfile() async throws {
        let ephemeral = makeEphemeralDefaults("SlashVibeAuthSessionTests")
        defer { ephemeral.cleanup() }
        ephemeral.defaults.set("admin@test.dev", forKey: InfrastructureStorageKeys.AuthProfile.username)
        ephemeral.defaults.set("Alex", forKey: InfrastructureStorageKeys.AuthProfile.displayName)

        let credentials = LocalCredentialStore(defaults: ephemeral.defaults, origin: nil, keychainService: nil)
        try credentials.save(AuthTokenPair(accessToken: "access-token", refreshToken: "refresh-token"))

        let session = SlashVibeAuthSession(
            credentials: credentials,
            makeAuthClient: { makeMockAuthClient(counter: RefreshCallCounter()) }
        )

        try await session.clearLocalSession()

        #expect(ephemeral.defaults.string(forKey: InfrastructureStorageKeys.AuthProfile.username) == nil)
        #expect(ephemeral.defaults.string(forKey: InfrastructureStorageKeys.AuthProfile.displayName) == nil)
    }

    /// Auth log lines are public text, so a line names a token only by its fingerprint.
    @Test
    func authLogLinesNameTokensOnlyByFingerprint() async throws {
        AuthSessionMockURLProtocol.responseMode = .success
        let ephemeral = makeEphemeralDefaults("SlashVibeAuthSessionTests")
        defer { ephemeral.cleanup() }
        let recorder = AuthLogRecorder()
        let (session, _) = try makeSession(ephemeral.defaults, log: recorder)

        _ = try await session.refresh()
        try await session.logout()

        let log = recorder.snapshot().joined(separator: "\n")
        for token in ["refresh-token", "refresh-next"] {
            #expect(log.contains(CredentialFingerprint.of(token)), "the log names \(token) by its fingerprint")
        }
        for token in ["access-stale", "refresh-token", "access-refreshed", "refresh-next"] {
            #expect(!log.contains(token), "the log carries \(token) itself")
        }
    }

    @Test
    func aForcedSignOutLeavesItsReasonAndTheTokenItSubmittedInTheLog() async throws {
        AuthSessionMockURLProtocol.responseMode = .refreshInvalid
        let ephemeral = makeEphemeralDefaults("SlashVibeAuthSessionTests")
        defer { ephemeral.cleanup() }
        let recorder = AuthLogRecorder()
        let (session, _) = try makeSession(ephemeral.defaults, log: recorder)

        _ = try? await session.refresh()

        let lines = recorder.snapshot()
        let submitted = CredentialFingerprint.of("refresh-token")
        #expect(lines.contains { $0.hasPrefix("auth refresh ") && $0.contains("submitted=\(submitted) result=AUTH_REFRESH_INVALID ") })
        #expect(lines.contains { $0.hasPrefix("auth credentials cleared trigger=refresh_rejected refresh=\(submitted) ") })
        #expect(!lines.joined().contains("invalid or expired refresh token"), "the log carries a message the backend wrote")
    }

    /// A gateway's error page has no error code: only its HTTP status tells what answered the refresh.
    @Test
    func aRefreshAnswerWithoutAnErrorCodeLogsItsHTTPStatus() async throws {
        AuthSessionMockURLProtocol.responseMode = .gatewayOutage
        let ephemeral = makeEphemeralDefaults("SlashVibeAuthSessionTests")
        defer { ephemeral.cleanup() }
        let recorder = AuthLogRecorder()
        let (session, _) = try makeSession(ephemeral.defaults, log: recorder)

        _ = try? await session.refresh()

        let refreshLines = recorder.snapshot().filter { $0.hasPrefix("auth refresh ") }
        #expect(refreshLines.count == 1)
        #expect(refreshLines.first?.contains("result=AUTH_UNKNOWN(Auth request failed with status 503.) ") == true)
    }

    /// The failed sign-out's retry arrives after the user signed in again: it revokes the old session only.
    @Test
    func retryingAFailedRevocationKeepsASessionSignedInSince() async throws {
        AuthSessionMockURLProtocol.submittedRevocations = []
        AuthSessionMockURLProtocol.revocationIsOffline = true
        defer { AuthSessionMockURLProtocol.revocationIsOffline = false }
        let ephemeral = makeEphemeralDefaults("SlashVibeAuthSessionTests")
        defer { ephemeral.cleanup() }
        let (session, credentials) = try makeSession(ephemeral.defaults)
        await #expect(throws: SessionRevocationError.self) { try await session.logout() }
        #expect(try credentials.load() == nil)
        let signedInSince = AuthTokenPair(accessToken: "access-since", refreshToken: "refresh-since")
        try await session.adopt(signedInSince)
        AuthSessionMockURLProtocol.revocationIsOffline = false

        try await session.revokeSignedOutSession()

        #expect(try credentials.load() == signedInSince)
        #expect(AuthSessionMockURLProtocol.submittedRevocations == ["refresh-token", "refresh-token"])
    }

    private func makeSession(
        _ defaults: UserDefaults,
        log: AuthLogRecorder = AuthLogRecorder()
    ) throws -> (session: SlashVibeAuthSession, credentials: LocalCredentialStore) {
        let credentials = LocalCredentialStore(defaults: defaults, origin: nil, keychainService: nil)
        try credentials.save(AuthTokenPair(accessToken: "access-stale", refreshToken: "refresh-token"))
        let session = SlashVibeAuthSession(
            credentials: credentials,
            makeAuthClient: { makeMockAuthClient(counter: RefreshCallCounter()) },
            log: { line, _ in log.record(line) }
        )
        return (session, credentials)
    }
}
