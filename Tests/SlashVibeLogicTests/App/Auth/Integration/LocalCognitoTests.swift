import Foundation
import Testing
import Security
import SlashVibeDomain
@testable import SlashVibeInfrastructure

/// Run only against a disposable admin server with SLASHVIBE_APP_AUTH_DEV_IDP enabled.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SLASHVIBE_TEST_COGNITO"] == "1"), .serialized)
struct LocalCognitoTests {
    private let origin = "http://127.0.0.1:3000"

    @Test(arguments: ["google", "apple"])
    func browserLoginRotatesAndRevokesTheSession(_ provider: String) async throws {
        let ephemeral = makeEphemeralDefaults()
        defer { ephemeral.cleanup() }
        let store = LocalCredentialStore(defaults: ephemeral.defaults, origin: nil, keychainService: nil)
        let client = SlashVibeAuthClient(
            authBaseURL: BackendEndpointConfiguration.Auth.refreshURL(from: origin).deletingLastPathComponent(),
            userBaseURL: BackendEndpointConfiguration.User.meURL(from: origin).deletingLastPathComponent())
        let session = SlashVibeAuthSession(credentials: store, makeAuthClient: { client })
        let config = BrowserSignInConfiguration.official(authOrigin: origin)
        let browserTask = BrowserTask()
        let language = provider == "apple" ? "zh-Hans" : "en"
        let flow = BrowserSignInFlow(
            configuration: BrowserSignInConfiguration(
                authorizeURL: config.authorizeURL, clientID: config.clientID,
                callbackPort: config.callbackPort, callbackPath: config.callbackPath, timeout: .seconds(15)),
            exchanger: client,
            adoptTokens: { try await session.adopt($0) },
            openURL: { url in
                await browserTask.start { try await authorize(url, provider: provider, language: language) }
                return true
            })
        try await flow.signIn(language: language)
        try await browserTask.finish()
        let original = try #require(try store.load())
        let profile = try await client.fetchCurrentUser(accessToken: original.accessToken)
        #expect(!profile.id.isEmpty)
        _ = try await session.refresh()
        let rotated = try #require(try store.load())
        let changed = rotated.refreshToken != original.refreshToken
        #expect(changed)
        let reopened = SlashVibeAuthSession(credentials: store, makeAuthClient: { client })
        let restored = try await client.fetchCurrentUser(accessToken: reopened.currentToken())
        #expect(restored.id == profile.id)
        let account = BackendAccountClient(
            origin: origin, authenticatedSession: AuthenticatedURLSession(accessTokenProvider: reopened))
        _ = try await account.fetchSummary()
        try await reopened.logout()
        #expect(!reopened.isLoggedIn)
        do {
            _ = try await client.refresh(refreshToken: rotated.refreshToken)
            Issue.record("Revoked session still refreshes")
        } catch let error as SlashVibeAuthError {
            #expect(error.isSessionInvalidating)
        }
    }

    @Test func keychainRestoresOnlyTheLatestPairAfterReopening() throws {
        let ephemeral = makeEphemeralDefaults()
        defer { ephemeral.cleanup() }
        // SSH test runners cannot prompt to unlock the login Keychain.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) }
        }
        let path = directory.appendingPathComponent("session.keychain").path
        let password = UUID().uuidString
        var created: SecKeychain?
        let status = password.withCString {
            SecKeychainCreate(path, UInt32(password.utf8.count), $0, false, nil, &created)
        }
        try #require(status == errSecSuccess)
        let keychain = try #require(created)
        defer { #expect(SecKeychainDelete(keychain) == errSecSuccess) }
        let store = LocalCredentialStore(
            defaults: ephemeral.defaults, origin: origin, keychainService: "installed", keychain: keychain)
        try store.save(AuthTokenPair(accessToken: "first", refreshToken: "previous"))
        let updated = AuthTokenPair(accessToken: "second", refreshToken: "current")
        try store.save(updated)
        let otherCopy = LocalCredentialStore(
            defaults: ephemeral.defaults, origin: origin, keychainService: "development", keychain: keychain)
        #expect(try otherCopy.load() == nil)
        let reopened = LocalCredentialStore(
            defaults: ephemeral.defaults, origin: origin, keychainService: "installed", keychain: keychain)
        #expect(try reopened.load() == updated)
        try reopened.save(nil)
        #expect(try store.load() == nil)
    }

    private func authorize(_ url: URL, provider: String, language: String) async throws {
        let browser = URLSession(configuration: .ephemeral)
        defer { browser.finishTasksAndInvalidate() }
        let browserLanguage = language == "en" ? "zh-CN" : "en"
        var chooser = URLRequest(url: url)
        chooser.setValue(browserLanguage, forHTTPHeaderField: "Accept-Language")
        let (page, _) = try await browser.data(for: chooser, delegate: NoAuthRedirects())
        #expect(String(decoding: page, as: UTF8.self).contains("<html lang=\"\(language)\">"))
        let path = "/app/v1/auth/start/" + provider
        guard String(decoding: page, as: UTF8.self).contains(path),
              var start = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw URLError(.badServerResponse)
        }
        start.path = path
        start.queryItems?.removeAll { $0.name == "ui_locales" }
        let redirect = try #require(start.queryItems?.first { $0.name == "redirect_uri" }?.value)
        let simulator = try await next(browser, URLRequest(url: #require(start.url)),
                                       expected: origin + "/app/v1/auth/dev-idp/oauth2/authorize")
        var form = URLRequest(url: simulator)
        form.httpMethod = "POST"
        form.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let fields = try #require(URLComponents(url: simulator, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        form.httpBody = Data((fields + "&decision=allow&email=mac-test%40example.com&email_verified=true&name=Mac").utf8)
        let callback = try await next(browser, form, expected: origin + "/app/v1/auth/callback/cognito")
        let local = try await next(browser, URLRequest(url: callback), expected: redirect)
        let (body, response) = try await browser.data(from: local, delegate: NoAuthRedirects())
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 303)
        #expect(body.isEmpty)
        let result = origin + "/app/v1/auth/result/success"
        try #require(http.value(forHTTPHeaderField: "Location") == result)
        #expect(http.value(forHTTPHeaderField: "Referrer-Policy") == "no-referrer")
        var request = URLRequest(url: try #require(URL(string: result)))
        request.setValue(browserLanguage, forHTTPHeaderField: "Accept-Language")
        let (html, pageResponse) = try await browser.data(for: request, delegate: NoAuthRedirects())
        try #require((pageResponse as? HTTPURLResponse)?.statusCode == 200)
        let text = String(decoding: html, as: UTF8.self)
        #expect(text.contains("<html lang=\"\(language)\">"))
        #expect(text.contains(language == "en" ? "<h1>You’re signed in</h1>" : "<h1>登录成功</h1>"))
        #expect(text.contains("slashvibe://open"))
        #expect(!text.contains("http-equiv"))
        let (_, reopened) = try await browser.data(for: request, delegate: NoAuthRedirects())
        #expect((reopened as? HTTPURLResponse)?.statusCode == 410)
    }

    private actor BrowserTask {
        private var task: Task<Void, Error>?

        func start(_ action: @escaping @Sendable () async throws -> Void) {
            task = Task { try await action() }
        }

        func finish() async throws {
            let running = try #require(task)
            try await running.value
        }
    }

    private func next(_ browser: URLSession, _ request: URLRequest, expected: String) async throws -> URL {
        let (_, response) = try await browser.data(for: request, delegate: NoAuthRedirects())
        guard let http = response as? HTTPURLResponse, http.statusCode == 302,
              let location = http.value(forHTTPHeaderField: "Location"),
              location.hasPrefix(expected + "?"), let url = URL(string: location) else {
            throw URLError(.badServerResponse)
        }
        return url
    }
}
