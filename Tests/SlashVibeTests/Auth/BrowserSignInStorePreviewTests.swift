import Combine
import Foundation
import SlashVibeApplication
import SlashVibeDeviceProtocols
import Testing
import SlashVibeDomain
import SlashVibeInfrastructure
@testable import SlashVibeApp

@Suite(.serialized)
@MainActor
struct BrowserSignInStorePreviewTests {

    @Test func normalInitializationRefreshesProfileAndAuthenticatedResources() async throws {
        let fixture = try makeFixture(refreshOnInitialization: true)
        defer { fixture.cleanup() }
        let deadline = Date().addingTimeInterval(2)
        while fixture.probe.snapshot.authenticatedCallbacks == 0 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(fixture.probe.snapshot.requests == ["/app/v1/user/me"])
        #expect(fixture.probe.snapshot.authenticatedCallbacks == 1)
        #expect(fixture.defaults.string(forKey: InfrastructureStorageKeys.AuthProfile.displayName) == "Fixture profile")
        #expect(fixture.service.isLoggedIn)
        #expect(fixture.service.displayName == "Fixture profile")
        #expect(fixture.service.accountEmail == "fixture@example.invalid")
        #expect(fixture.service.accountDisplayName == "Fixture profile")
    }

    @Test(.bug(id: "account-rapid-sign-in", "A sign-out and sign-in in one UI turn kept the old account visible"))
    func signingBackInBeforeRedrawStillClearsThePreviousCredits() async throws {
        let fixture = try makeFixture(refreshOnInitialization: false)
        defer { fixture.cleanup() }
        let account = AccountStore(coordinator: AccountCoordinator(client: StubAccountClient()), signedIn: true)
        let recording = RecordingStore(coordinator: makeTestVoiceCoordinator(), pushToTalkSource: OnScreenPushToTalkSource())
        let binding = AccountActivityBinding(account: account, credentials: fixture.service, recording: recording)
        defer { withExtendedLifetime(binding) {} }
        try #require(await eventuallyHolds { await account.snapshot.summary.value != nil })

        let pair = try #require(try fixture.credentials.load())
        try fixture.credentials.save(nil)
        fixture.service.objectWillChange.send()
        try fixture.credentials.save(pair)
        fixture.service.objectWillChange.send()
        #expect(account.snapshot == .signedOut)
        try #require(await eventuallyHolds { await account.snapshot.summary.value != nil })
    }

    private func makeFixture(refreshOnInitialization: Bool) throws -> Fixture {
        let id = UUID().uuidString.lowercased()
        let suite = "BrowserSignInStorePreviewTests.\(id)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let host = "\(id).invalid"
        let probe = CredentialPreviewProbe()
        CredentialPreviewURLProtocol.registry.set(probe, host: host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CredentialPreviewURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let credentials = LocalCredentialStore(defaults: defaults, origin: nil, keychainService: nil)
        try credentials.save(AuthTokenPair(accessToken: "fixture-token-without-expiration", refreshToken: "fixture-refresh"))
        defaults.set("Cached preview name", forKey: InfrastructureStorageKeys.AuthProfile.displayName)
        let authURL = try #require(URL(string: "https://\(host)/app/v1/auth"))
        let userURL = try #require(URL(string: "https://\(host)/app/v1/user"))
        let authSession = SlashVibeAuthSession(
            credentials: credentials,
            makeAuthClient: {
                SlashVibeAuthClient(authBaseURL: authURL, userBaseURL: userURL, session: session,
                                    recipientPolicy: TokenRecipientPolicy(allowedDomains: ["invalid"], allowsLoopback: false))
            }
        )
        let signInFlow = BrowserSignInFlow(
            configuration: .official(authOrigin: "https://\(host)"),
            exchanger: SlashVibeAuthClient(authBaseURL: authURL, userBaseURL: userURL, session: session,
                                           recipientPolicy: TokenRecipientPolicy(allowedDomains: ["invalid"], allowsLoopback: false)),
            adoptTokens: { tokens in try await authSession.adopt(tokens) },
            openURL: { _ in false })
        let service = BrowserSignInStore(authSession: authSession, signInFlow: signInFlow,
            refreshOnInitialization: refreshOnInitialization,
            onAuthenticated: { probe.recordAuthenticatedCallback() })
        return Fixture(service: service, credentials: credentials, defaults: defaults, probe: probe, cleanup: {
            session.invalidateAndCancel()
            CredentialPreviewURLProtocol.registry.set(nil, host: host)
            defaults.removePersistentDomain(forName: suite)
        })
    }

    private struct Fixture {
        let service: BrowserSignInStore
        let credentials: LocalCredentialStore
        let defaults: UserDefaults
        let probe: CredentialPreviewProbe
        let cleanup: () -> Void
    }
}

final class CredentialPreviewProbe: @unchecked Sendable {
    struct Snapshot {
        var requests: [String] = []
        var authenticatedCallbacks = 0
    }
    private let lock = NSLock()
    private var state = Snapshot()
    var snapshot: Snapshot {
        lock.lock(); defer { lock.unlock() }
        return state
    }
    func recordRequest(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        state.requests.append(path)
    }
    func recordAuthenticatedCallback() {
        lock.lock(); defer { lock.unlock() }
        state.authenticatedCallbacks += 1
    }
}

private final class CredentialPreviewProbeRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var probes: [String: CredentialPreviewProbe] = [:]
    func set(_ probe: CredentialPreviewProbe?, host: String) {
        lock.lock(); defer { lock.unlock() }
        probes[host] = probe
    }
    func probe(host: String) -> CredentialPreviewProbe? {
        lock.lock(); defer { lock.unlock() }
        return probes[host]
    }
}

/// Every request in this ephemeral session is intercepted; no fixture can fall
/// through to a live backend even if a production endpoint changes.
private final class CredentialPreviewURLProtocol: URLProtocol {
    static let registry = CredentialPreviewProbeRegistry()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let host = url.host, let probe = Self.registry.probe(host: host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        probe.recordRequest(url.path)
        guard url.path == "/app/v1/user/me",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let data = Data("""
        {"user":{"id":"fixture-user","email":"fixture@example.invalid","displayName":"Fixture profile","createdAt":1700000000}}
        """.utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
