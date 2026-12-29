import Foundation
import Testing
@testable import SlashVibeInfrastructure
import SlashVibeDomain

// Contract source: docs/modules/Auth/browser-sign-in.md, sections "Authorization request", "Loopback callback", "Callback page", "Token exchange", "Host allowlist".

@Suite("PKCE")
struct PKCETests {
    /// RFC 7636: the verifier is 43 characters of base64url; challenge = unpadded base64url(SHA256(verifier)).
    /// The expected values were computed independently with Python `base64.urlsafe_b64encode(hashlib.sha256(v).digest())` minus the `=`.
    /// Every attempt uses a fresh verifier/state.
    @Test func pairMatchesRFC7636AndHashesToKnownVector() {
        let pair = PKCEPair.generate()
        #expect(pair.verifier.count == 43)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        #expect(pair.verifier.unicodeScalars.allSatisfy { allowed.contains($0) })
        #expect(pair.challenge == PKCEPair.challenge(for: pair.verifier))
        #expect(PKCEPair.challenge(for: "dBjftJeZ4CVP-mJ92gDhvUPsqg-6xjWNfzwkHPt5xV8")
            == "sEU8aPX7zQXG3XtPiOdgMLvGSsK0PC8UQIdpEmsIoC4")
        #expect(PKCEPair.generate().verifier != PKCEPair.generate().verifier)
        #expect(PKCEPair.generateState() != PKCEPair.generateState())
    }
}

@Suite("BrowserSignInCallbackValidation")
struct BrowserSignInCallbackValidationTests {
    private func callback(_ items: [String: String]) -> LoopbackRedirectCallback {
        LoopbackRedirectCallback(queryItems: items.map { URLQueryItem(name: $0.key, value: $0.value) })
    }

    enum CallbackCase: CaseIterable, Sendable {
        case matchingCode
        case providerError
        case missingCode

        var items: [String: String] {
            switch self {
            case .matchingCode: return ["state": "s1", "code": "c1"]
            case .providerError: return ["state": "s1", "error": "access_denied"]
            case .missingCode: return ["state": "s1"]
            }
        }
    }

    /// Callback decision matrix: state matches takes the code, authorization page declined, code missing.
    @Test(arguments: CallbackCase.allCases)
    func authorizationCodeClassifiesCallback(_ testCase: CallbackCase) {
        let callback = self.callback(testCase.items)
        switch testCase {
        case .matchingCode:
            #expect((try? BrowserSignInFlow.authorizationCode(from: callback, expectedState: "s1")) == "c1")
        case .providerError:
            #expect(throws: BrowserSignInError.authorizationDenied(reason: "access_denied")) {
                try BrowserSignInFlow.authorizationCode(from: callback, expectedState: "s1")
            }
        case .missingCode:
            #expect(throws: BrowserSignInError.missingAuthorizationCode) {
                try BrowserSignInFlow.authorizationCode(from: callback, expectedState: "s1")
            }
        }
    }

    @Test func duplicateStateAndErrorsCannotAuthorize() {
        let items = callback(["state": "s1", "code": "c1"]).queryItems
        for extra in [URLQueryItem(name: "state", value: "s1"), URLQueryItem(name: "error", value: nil),
                      URLQueryItem(name: "code", value: "c2")] {
            let result = LoopbackRedirectCallback(queryItems: items + [extra])
            #expect(throws: BrowserSignInError.self) {
                try BrowserSignInFlow.authorizationCode(from: result, expectedState: "s1")
            }
        }
    }

    @Test func accountRefusalIsNotUserCancellation() {
        let result = callback(["state": "s1", "error": "access_denied", "error_description": "account_disabled"])
        #expect(throws: BrowserSignInError.authorizationDenied(reason: "account_disabled")) {
            try BrowserSignInFlow.authorizationCode(from: result, expectedState: "s1")
        }
    }

    @Test func mismatchedOrMissingStateIsDiscardedBeforeAnythingElse() {
        #expect(throws: BrowserSignInError.stateMismatch) {
            try BrowserSignInFlow.authorizationCode(from: callback(["state": "other", "code": "c1"]), expectedState: "s1")
        }
        #expect(throws: BrowserSignInError.stateMismatch) {
            try BrowserSignInFlow.authorizationCode(from: callback(["code": "c1"]), expectedState: "s1")
        }
        // An error carried by a forged callback cannot pass as the authorization page's denial result.
        #expect(throws: BrowserSignInError.stateMismatch) {
            try BrowserSignInFlow.authorizationCode(from: callback(["state": "x", "error": "access_denied"]), expectedState: "s1")
        }
    }

    @Test func authorizeURLCarriesPKCEStateAndInterfaceLanguage() throws {
        let configuration = BrowserSignInConfiguration.official(authOrigin: "https://api.qas.slashvibe.ai")
        let url = BrowserSignInFlow.authorizeURL(
            configuration: configuration,
            redirectURI: try #require(URL(string: "http://127.0.0.1:38617/auth/callback")),
            challenge: "chal", state: "st", language: "zh-Hans")
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(components.host == "api.qas.slashvibe.ai")
        #expect(components.path == "/app/v1/auth/authorize")
        #expect(query == [
            "response_type": "code",
            "client_id": "slashvibe-desktop",
            "redirect_uri": "http://127.0.0.1:38617/auth/callback",
            "code_challenge": "chal",
            "code_challenge_method": "S256",
            "state": "st",
            "ui_locales": "zh-Hans",
        ])
    }
}

@Suite("LoopbackRedirectListener", .serialized)
struct LoopbackRedirectListenerTests {
    @Test func deliversCallbackQueryAndAnswersOnlyWhenTold() async throws {
        let listener = try bindFreeListener()
        let port = listener.port
        let request = Task { try await get(listener.redirectURI, query: ["code": "abc", "state": "xyz"]) }
        let received = try await listener.nextCallback(timeout: .seconds(5))
        #expect(received.value("code") == "abc")
        #expect(received.value("state") == "xyz")
        // Listening stops as soon as the callback arrives: the port can be rebound immediately; the browser page is still waiting for the result.
        let again = try LoopbackRedirectListener.bind(port: port, path: "/auth/callback")
        again.close()

        listener.redirect(to: testConfiguration(port: listener.port).resultURL(.success))
        let (status, location) = try await request.value
        #expect(status == 303)
        #expect(location == "https://api.qas.slashvibe.ai/app/v1/auth/result/success")
    }

    @Test func closingWithoutAnAnswerDropsTheHeldRequest() async throws {
        let listener = try bindFreeListener()
        let request = Task { try await get(listener.redirectURI, query: ["code": "c", "state": "s"]) }
        _ = try await listener.nextCallback(timeout: .seconds(5))
        listener.close()
        await #expect(throws: (any Error).self) { _ = try await request.value }
    }

    @Test func otherPathsGet404AndListenerKeepsWaiting() async throws {
        let listener = try bindFreeListener()
        async let callback = listener.nextCallback(timeout: .seconds(5))
        let favicon = try #require(URL(string: "http://127.0.0.1:\(listener.port)/favicon.ico"))
        let (faviconStatus, _) = try await get(favicon, query: [:])
        #expect(faviconStatus == 404)
        let wrongHost = try #require(URL(string: "http://localhost:\(listener.port)/auth/callback"))
        let (hostStatus, _) = try await get(wrongHost, query: ["code": "ignored"])
        #expect(hostStatus == 404)
        let request = Task { try await get(listener.redirectURI, query: ["code": "c", "state": "s"]) }
        #expect(try await callback.value("code") == "c")
        listener.redirect(to: testConfiguration(port: listener.port).resultURL(.success))
        _ = try await request.value
    }

    @Test func taskCancellationClosesListener() async throws {
        let listener = try bindFreeListener()
        let task = Task { try await listener.nextCallback(timeout: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: LoopbackRedirectError.cancelled) { _ = try await task.value }
    }
}

@Suite("BrowserSignInFlow", .serialized)
struct BrowserSignInFlowTests {
    @Test func completesWithVerifierMatchingChallengeAndAdoptsTokens() async throws {
        let port = try freePort()
        let exchanger = RecordingExchanger(result: .success(AuthTokenPair(accessToken: "a1", refreshToken: "r1")))
        let adopted = AdoptedTokens()
        let opened = OpenedURL()
        let redirects = BrowserRedirects()
        let flow = BrowserSignInFlow(
            configuration: testConfiguration(port: port),
            exchanger: exchanger,
            adoptTokens: { await adopted.set($0) },
            openURL: { url in
                await opened.set(url)
                let query = queryDictionary(url)
                Task {
                    let (_, location) = try await get(URL(string: query["redirect_uri"]!)!, query: ["code": "the-code", "state": query["state"]!])
                    await redirects.append(location)
                }
                return true
            })

        try await flow.signIn(language: "en")

        try await waitUntil { await redirects.last != nil }
        #expect(await redirects.last == "https://api.qas.slashvibe.ai/app/v1/auth/result/success")
        let grant = try #require(await exchanger.grant)
        let authorize = queryDictionary(try #require(await opened.url))
        #expect(grant.code == "the-code")
        #expect(PKCEPair.challenge(for: grant.codeVerifier) == authorize["code_challenge"])
        #expect(grant.redirectURI.absoluteString == "http://127.0.0.1:\(port)/auth/callback")
        #expect(grant.redirectURI.absoluteString == authorize["redirect_uri"])
        #expect(grant.clientID == "slashvibe-desktop")
        #expect(await adopted.tokens == AuthTokenPair(accessToken: "a1", refreshToken: "r1"))
    }

    @Test func mismatchedStateIsDiscardedWithoutExchange() async throws {
        let port = try freePort()
        let exchanger = RecordingExchanger(result: .success(AuthTokenPair(accessToken: "a", refreshToken: "r")))
        let adopted = AdoptedTokens()
        let flow = BrowserSignInFlow(
            configuration: testConfiguration(port: port),
            exchanger: exchanger,
            adoptTokens: { await adopted.set($0) },
            openURL: { url in
                let query = queryDictionary(url)
                Task { _ = try? await get(URL(string: query["redirect_uri"]!)!, query: ["code": "c", "state": "forged"]) }
                return true
            })

        await #expect(throws: BrowserSignInError.stateMismatch) { try await flow.signIn(language: "en") }
        #expect(await exchanger.grant == nil)
        #expect(await adopted.tokens == nil)
    }

    @Test func occupiedCallbackPortFailsBeforeOpeningBrowser() async throws {
        let blocker = try bindFreeListener()
        defer { blocker.close() }
        let opened = OpenedURL()
        let flow = BrowserSignInFlow(
            configuration: testConfiguration(port: blocker.port),
            exchanger: RecordingExchanger(result: .failure(.transport)),
            adoptTokens: { _ in },
            openURL: { url in await opened.set(url); return true })

        await #expect(throws: BrowserSignInError.callbackPortInUse(port: blocker.port)) { try await flow.signIn(language: "en") }
        #expect(await opened.url == nil)
    }

    @Test func timeoutEndsAttemptAndFreesPort() async throws {
        let port = try freePort()
        let flow = BrowserSignInFlow(
            configuration: testConfiguration(port: port, timeout: .milliseconds(100)),
            exchanger: RecordingExchanger(result: .failure(.transport)),
            adoptTokens: { _ in },
            openURL: { _ in true })

        await #expect(throws: BrowserSignInError.timedOut) { try await flow.signIn(language: "en") }
        let again = try LoopbackRedirectListener.bind(port: port, path: "/auth/callback")
        again.close()
    }

    @Test(arguments: [true, false])
    func onlySavedSessionsCanRedirectToSuccess(userCancelled: Bool) async throws {
        let port = try freePort()
        let redirects = BrowserRedirects()
        let exchanger = RecordingExchanger(result: .success(AuthTokenPair(accessToken: "a", refreshToken: "r")))
        let flow = BrowserSignInFlow(
            configuration: testConfiguration(port: port),
            exchanger: exchanger,
            adoptTokens: { _ in throw CocoaError(.fileWriteNoPermission) },
            openURL: { url in
                let query = queryDictionary(url)
                let response = userCancelled ? ["error": "access_denied"] : ["code": "once"]
                Task {
                    var fields = response
                    fields["state"] = query["state"]
                    let (status, location) = try await get(URL(string: query["redirect_uri"]!)!, query: fields)
                    #expect(status == 303)
                    await redirects.append(location)
                }
                return true
            })

        let expected: BrowserSignInError = userCancelled ? .authorizationDenied(reason: "access_denied") : .exchangeFailed(.invalidResponse)
        await #expect(throws: expected) { try await flow.signIn(language: "en") }
        try await waitUntil { await redirects.last != nil }
        let outcome = userCancelled ? "cancelled" : "failed"
        #expect(await redirects.last == "https://api.qas.slashvibe.ai/app/v1/auth/result/" + outcome)
        #expect(await exchanger.grant?.code == (userCancelled ? nil : "once"))
    }

    @Test func exchangeFailureIsSurfacedInTheAppAndTheBrowser() async throws {
        let port = try freePort()
        let adopted = AdoptedTokens()
        let redirects = BrowserRedirects()
        let flow = BrowserSignInFlow(
            configuration: testConfiguration(port: port),
            exchanger: RecordingExchanger(result: .failure(.invalidGrant)),
            adoptTokens: { await adopted.set($0) },
            openURL: { url in
                let query = queryDictionary(url)
                Task {
                    let (_, location) = try await get(URL(string: query["redirect_uri"]!)!, query: ["code": "c", "state": query["state"]!])
                    await redirects.append(location)
                }
                return true
            })

        await #expect(throws: BrowserSignInError.exchangeFailed(.invalidGrant)) { try await flow.signIn(language: "en") }
        #expect(await adopted.tokens == nil)
        try await waitUntil { await redirects.last != nil }
        #expect(await redirects.last == "https://api.qas.slashvibe.ai/app/v1/auth/result/failed")
    }

}

@Suite("TokenRecipientPolicy")
struct TokenRecipientPolicyTests {
    @Test func officialPolicyAcceptsOnlySlashVibeHostsOverTLSAndLoopback() {
        let policy = TokenRecipientPolicy.official
        #expect(policy.permits(URL(string: "https://api.qas.slashvibe.ai/app/v1/auth/token")))
        #expect(policy.permits(URL(string: "wss://api.slashvibe.ai/app/v1/speech/ws")))
        #expect(policy.permits(URL(string: "https://slashvibe.ai/x")))
        #expect(policy.permits(URL(string: "http://localhost:8890/app/v1/auth/refresh")))
        #expect(policy.permits(URL(string: "http://127.0.0.1:8889/app/v1/speech/capabilities")))

        #expect(!policy.permits(URL(string: "http://api.qas.slashvibe.ai/app/v1/auth/token")))
        #expect(!policy.permits(URL(string: "https://slashvibe.ai.evil.example/app/v1/auth/token")))
        #expect(!policy.permits(URL(string: "https://evilslashvibe.ai/app/v1/auth/token")))
        #expect(!policy.permits(URL(string: "https://api.example.com/app/v1/auth/token")))
        #expect(!policy.permits(nil))
    }

    @Test func authenticatedSessionRefusesToReadTokenForForeignHost() async throws {
        let provider = CountingTokenProvider()
        let session = AuthenticatedURLSession(accessTokenProvider: provider, recipientPolicy: .official)
        var request = URLRequest(url: try #require(URL(string: "https://api.example.com/app/v1/speech/capabilities")))
        await #expect(throws: TokenRecipientNotAllowedError.self) {
            try await session.applyAuthorization(to: &request)
        }
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(await provider.calls == 0)
    }

    @Test func authClientDoesNotSendCredentialsToForeignHost() async throws {
        // The allowlist blocks before the request: there is no usable response stub in the session, and a real send would only yield badURL.
        let client = makeExchangeClient(base: "https://auth.example.com/app/v1/auth", policy: .official)
        await #expect(throws: AuthorizationCodeExchangeError.recipientNotAllowed(host: "auth.example.com")) {
            _ = try await client.exchange(sampleGrant)
        }
        await #expect(throws: TokenRecipientNotAllowedError.self) {
            _ = try await client.refresh(refreshToken: "r")
        }
    }
}

@Suite("AuthorizationCodeExchange", .serialized)
struct AuthorizationCodeExchangeTests {
    @Test func postsGrantAndParsesTokens() async throws {
        ExchangeURLProtocol.handler = { request in
            #expect(request.httpMethod == "POST")
            #expect(request.url?.absoluteString == "https://api.qas.slashvibe.ai/app/v1/auth/token")
            let body = try #require(request.bodyData)
            let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: String])
            #expect(json == [
                "grant_type": "authorization_code",
                "code": "c1",
                "code_verifier": "v1",
                "redirect_uri": "http://127.0.0.1:38617/auth/callback",
                "client_id": "slashvibe-desktop",
            ])
            return (200, #"{"access_token":"a","refresh_token":"r","token_type":"Bearer","expires_in":3600}"#)
        }
        defer { ExchangeURLProtocol.handler = nil }
        let tokens = try await makeExchangeClient(base: "https://api.qas.slashvibe.ai/app/v1/auth", policy: .official)
            .exchange(sampleGrant)
        #expect(tokens == AuthTokenPair(accessToken: "a", refreshToken: "r"))
    }

    @Test func serverCodesMapToExchangeErrors() async throws {
        defer { ExchangeURLProtocol.handler = nil }
        let client = makeExchangeClient(base: "https://api.qas.slashvibe.ai/app/v1/auth", policy: .official)

        ExchangeURLProtocol.handler = { _ in (400, #"{"code":"AUTH_GRANT_INVALID","message":"expired"}"#) }
        await #expect(throws: AuthorizationCodeExchangeError.invalidGrant) { _ = try await client.exchange(sampleGrant) }

        ExchangeURLProtocol.handler = { _ in (400, #"{"code":"PARAM_INVALID","message":"bad"}"#) }
        await #expect(throws: AuthorizationCodeExchangeError.rejected(code: "PARAM_INVALID")) {
            _ = try await client.exchange(sampleGrant)
        }

        // When the backend does not yet provide the endpoint, the gateway returns 404 with no business code.
        ExchangeURLProtocol.handler = { _ in (404, "not found") }
        await #expect(throws: AuthorizationCodeExchangeError.rejected(code: "AUTH_UNKNOWN")) {
            _ = try await client.exchange(sampleGrant)
        }

        ExchangeURLProtocol.handler = { _ in (200, #"{"access_token":"a"}"#) }
        await #expect(throws: AuthorizationCodeExchangeError.invalidResponse) { _ = try await client.exchange(sampleGrant) }

        ExchangeURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: AuthorizationCodeExchangeError.transport) { _ = try await client.exchange(sampleGrant) }
    }
}

// MARK: - Helpers

private let sampleGrant = AuthorizationCodeGrant(
    code: "c1", codeVerifier: "v1",
    redirectURI: URL(string: "http://127.0.0.1:38617/auth/callback")!,
    clientID: "slashvibe-desktop")

private func testConfiguration(port: UInt16, timeout: Duration = .seconds(5)) -> BrowserSignInConfiguration {
    BrowserSignInConfiguration(
        authorizeURL: URL(string: "https://api.qas.slashvibe.ai/app/v1/auth/authorize")!,
        clientID: "slashvibe-desktop", callbackPort: port, callbackPath: "/auth/callback", timeout: timeout)
}

private func bindFreeListener() throws -> LoopbackRedirectListener {
    try LoopbackRedirectListener.bind(port: 0, path: "/auth/callback")
}

private func freePort() throws -> UInt16 {
    let listener = try bindFreeListener()
    let port = listener.port
    listener.close()
    return port
}

private func get(_ url: URL, query: [String: String]) async throws -> (Int, String) {
    var components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    if !query.isEmpty {
        components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
    }
    let request = URLRequest(url: try #require(components.url))
    let session = URLSession(configuration: .ephemeral)
    defer { session.finishTasksAndInvalidate() }
    let (data, response) = try await session.data(for: request, delegate: NoAuthRedirects())
    let http = try #require(response as? HTTPURLResponse)
    #expect(data.isEmpty)
    #expect(http.value(forHTTPHeaderField: "Referrer-Policy") == "no-referrer")
    return (http.statusCode, http.value(forHTTPHeaderField: "Location") ?? "")
}

private func queryDictionary(_ url: URL) -> [String: String] {
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
}

actor BrowserRedirects {
    private(set) var last: String?
    func append(_ location: String) { last = location }
}

private func waitUntil(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw CancellationError() }
        try await Task.sleep(for: .milliseconds(5))
    }
}

actor RecordingExchanger: AuthorizationCodeExchangePort {
    private let result: Result<AuthTokenPair, AuthorizationCodeExchangeError>
    private(set) var grant: AuthorizationCodeGrant?

    init(result: Result<AuthTokenPair, AuthorizationCodeExchangeError>) {
        self.result = result
    }

    func exchange(_ grant: AuthorizationCodeGrant) async throws -> AuthTokenPair {
        self.grant = grant
        return try result.get()
    }
}

actor AdoptedTokens {
    private(set) var tokens: AuthTokenPair?
    func set(_ tokens: AuthTokenPair) { self.tokens = tokens }
}

actor OpenedURL {
    private(set) var url: URL?
    func set(_ url: URL) { self.url = url }
}

actor CountingTokenProvider: AuthTokenSource {
    private(set) var calls = 0
    func currentToken() async throws -> String { calls += 1; return "t" }
    func refresh() async throws -> String { calls += 1; return "t" }
    let credentialState = LocalCredentialState.present
}

private func makeExchangeClient(base: String, policy: TokenRecipientPolicy) -> SlashVibeAuthClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ExchangeURLProtocol.self]
    return SlashVibeAuthClient(
        authBaseURL: URL(string: base)!,
        userBaseURL: URL(string: "https://api.qas.slashvibe.ai/app/v1/user")!,
        session: URLSession(configuration: configuration),
        recipientPolicy: policy)
}

private final class ExchangeURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, String))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (status, body) = try handler(request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

private extension URLRequest {
    /// The request URLProtocol receives has its httpBody converted to a stream.
    var bodyData: Data? {
        if let httpBody { return httpBody }
        guard let stream = httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
