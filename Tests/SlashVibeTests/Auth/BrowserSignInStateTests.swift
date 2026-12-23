import Foundation
import Testing
import SlashVibeDomain
import SlashVibeInfrastructure
@testable import SlashVibeApp

// Contract source: docs/modules/Auth/browser-sign-in.md "Sign-in state".

@Suite("BrowserSignInState")
@MainActor
struct BrowserSignInStateTests {
    @Test func beginWaitsForTheBrowser() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.service.beginBrowserSignIn()
        #expect(fixture.service.signIn.status == .waitingForBrowser)
        try await fixture.until { await fixture.flow.signInCalls == 1 }
        #expect(await fixture.flow.language == AppLocale.resolvedIdentifier)

        // Clicking again while already waiting does not start a second sign-in.
        fixture.service.beginBrowserSignIn()
        try await Task.sleep(for: .milliseconds(30))
        #expect(await fixture.flow.signInCalls == 1)
    }

    @Test func reopenOpensTheSameLinkWithoutStartingAnotherSignIn() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.service.beginBrowserSignIn()
        try await fixture.until { await fixture.flow.signInCalls == 1 }

        fixture.service.reopenBrowserSignIn()
        try await fixture.until { await fixture.flow.reopenCalls == 1 }
        #expect(await fixture.flow.signInCalls == 1)
        #expect(fixture.service.signIn.status == .waitingForBrowser)
    }

    @Test func browserThatCannotOpenKeepsTheSignInAliveAndOffersTheLink() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        await fixture.flow.setBrowserOpens(false)
        fixture.service.beginBrowserSignIn()
        try await fixture.until { fixture.service.signIn.status == .browserUnavailable }

        fixture.service.copySignInLink()
        #expect(fixture.copied == [FakeBrowserSignIn.link.absoluteString])

        // Retry opened again: back to waiting; this sign-in completes as usual.
        await fixture.flow.setBrowserOpens(true)
        fixture.service.reopenBrowserSignIn()
        try await fixture.until { fixture.service.signIn.status == .waitingForBrowser }
        await fixture.flow.complete(.success(()))
        try await fixture.untilSignedIn()
        #expect(fixture.service.signIn.status == .idle)
    }

    @Test func reopenThatFailsShowsBrowserUnavailable() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.service.beginBrowserSignIn()
        try await fixture.until { await fixture.flow.signInCalls == 1 }
        await fixture.flow.setBrowserOpens(false)
        fixture.service.reopenBrowserSignIn()
        try await fixture.until { fixture.service.signIn.status == .browserUnavailable }
    }

    @Test func cancelReturnsToIdleQuietlyAndAllowsANewAttempt() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.service.beginBrowserSignIn()
        try await fixture.until { await fixture.flow.signInCalls == 1 }

        fixture.service.cancelBrowserSignIn()
        #expect(fixture.service.signIn.status == .idle)
        try await fixture.until { await fixture.flow.cancelledCalls == 1 }
        #expect(!fixture.service.takeAccountMenuRequest())
        #expect(fixture.openedMainWindow == 0)

        fixture.service.beginBrowserSignIn()
        try await fixture.until { await fixture.flow.signInCalls == 2 }
        #expect(fixture.service.signIn.status == .waitingForBrowser)
    }

    @Test func successUpdatesTheMenuWithoutTakingFocusFromTheBrowser() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.service.beginBrowserSignIn()
        await fixture.flow.complete(.success(()))
        try await fixture.untilSignedIn()

        #expect(fixture.service.signIn == BrowserSignInSnapshot())
        #expect(fixture.openedMainWindow == 0)
        #expect(fixture.service.takeAccountMenuRequest())
        #expect(!fixture.service.takeAccountMenuRequest())
    }

    @Test(arguments: [
        (BrowserSignInError.timedOut, BrowserSignInFailure.timedOut),
        (.stateMismatch, .incomplete),
        (.missingAuthorizationCode, .incomplete),
        (.exchangeFailed(.invalidGrant), .incomplete),
        (.callbackListenerFailed(reason: "x"), .incomplete),
        (.authorizationDenied(reason: "server_error"), .incomplete),
        (.authorizationDenied(reason: "account_disabled"), .accountDisabled),
        (.authorizationDenied(reason: "account_not_allowed"), .accountNotAllowed),
        (.exchangeFailed(.transport), .network),
        (.exchangeFailed(.rejected(code: "AUTH_SERVICE_UNAVAILABLE")), .serviceUnavailable),
        (.exchangeFailed(.invalidResponse), .serviceUnavailable),
        (.exchangeFailed(.recipientNotAllowed(host: "example.test")), .serviceUnavailable),
        (.callbackPortInUse(port: 38617), .callbackPortInUse(38617)),
    ])
    func failureIsShownWithItsReason(error: BrowserSignInError, failure: BrowserSignInFailure) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.service.beginBrowserSignIn()
        await fixture.flow.complete(.failure(error))
        try await fixture.until { fixture.service.signIn.status == .failed(failure) }

        #expect(!fixture.service.isLoggedIn)
        #expect(fixture.openedMainWindow == (error == .timedOut ? 1 : 0))
        #expect(fixture.service.takeAccountMenuRequest())
    }

    @Test func declineInTheBrowserIsNotAFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.service.beginBrowserSignIn()
        await fixture.flow.complete(.failure(.authorizationDenied(reason: "access_denied")))
        try await fixture.until { fixture.service.signIn.status == .idle }

        #expect(fixture.openedMainWindow == 0)
        #expect(fixture.service.takeAccountMenuRequest())
    }

    @Test func failureCanBeDismissedOrRetried() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.service.beginBrowserSignIn()
        await fixture.flow.complete(.failure(.timedOut))
        try await fixture.until { fixture.service.signIn.status == .failed(.timedOut) }

        fixture.service.dismissSignInFailure()
        #expect(fixture.service.signIn.status == .idle)

        fixture.service.beginBrowserSignIn()
        await fixture.flow.complete(.failure(.timedOut))
        try await fixture.until { fixture.service.signIn.status == .failed(.timedOut) }
        fixture.service.beginBrowserSignIn()
        #expect(fixture.service.signIn.status == .waitingForBrowser)
        try await fixture.until { await fixture.flow.signInCalls == 3 }
    }

    @Test func expiredSessionIsMarkedUntilSignInSucceedsAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        try await fixture.expireSession()
        #expect(!fixture.service.isLoggedIn)
        #expect(fixture.service.signIn.sessionNotice == AppCopy.signInSessionExpired)

        fixture.service.beginBrowserSignIn()
        #expect(fixture.service.signIn.sessionExpired)
        await fixture.flow.complete(.success(()))
        try await fixture.untilSignedIn()
        #expect(!fixture.service.signIn.sessionExpired)
    }

    @Test func eachChangePublishesOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        var publishes = 0
        let subscription = fixture.service.objectWillChange.sink { publishes += 1 }
        defer { subscription.cancel() }

        fixture.service.beginBrowserSignIn()
        #expect(publishes == 1)
        await fixture.flow.complete(.failure(.timedOut))
        try await fixture.until { fixture.service.signIn.status == .failed(.timedOut) }
        #expect(publishes == 2)
        fixture.service.dismissSignInFailure()
        #expect(publishes == 3)
    }

    @Test(.bug(id: "sign-out-retry-ends-new-session", "Retrying a sign-out that had failed offline signed the user out of the session they had started since"))
    func retryingAFailedSignOutKeepsTheUserSignedInAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.saveTokens()
        // The fixture's backend rejects the revocation, so only the local half of the sign-out succeeds.
        let failure = await #expect(throws: SessionRevocationError.self) { try await fixture.service.logout() }
        #expect(!fixture.service.isLoggedIn)
        fixture.saveTokens()

        _ = try? await fixture.service.signOutRetry(after: try #require(failure))()

        #expect(fixture.service.isLoggedIn)
    }

    @MainActor
    private final class Fixture {
        let service: BrowserSignInStore
        let flow: FakeBrowserSignIn
        var openedMainWindow: Int { recorder.openedMainWindow }
        var copied: [String] { recorder.copied }
        let cleanup: () -> Void
        private let authSession: SlashVibeAuthSession
        let saveTokens: @Sendable () -> Void
        private let recorder = Recorder()

        init() throws {
            let suite = "BrowserSignInStateTests.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            let credentials = LocalCredentialStore(defaults: defaults, origin: nil, keychainService: nil)
            saveTokens = {
                do {
                    try credentials.save(AuthTokenPair(accessToken: "access-token", refreshToken: "refresh-token"))
                } catch {
                    Issue.record(error)
                }
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RejectedRefreshURLProtocol.self]
            let session = URLSession(configuration: configuration)
            let client = SlashVibeAuthClient(
                authBaseURL: URL(string: TestFixtures.authBaseURL)!,
                userBaseURL: URL(string: TestFixtures.userBaseURL)!,
                session: session,
                recipientPolicy: TestFixtures.recipientPolicy)
            authSession = SlashVibeAuthSession(
                credentials: credentials, makeAuthClient: { client })
            flow = FakeBrowserSignIn(onSuccess: saveTokens)
            service = BrowserSignInStore(
                authSession: authSession, signInFlow: flow,
                openMainWindow: { [recorder] in recorder.openedMainWindow += 1 },
                copyToPasteboard: { [recorder] in recorder.copied.append($0) },
                refreshOnInitialization: false)
            cleanup = {
                session.invalidateAndCancel()
                defaults.removePersistentDomain(forName: suite)
            }
        }

        /// Makes the backend reject refresh, so the session is invalidated. The service registers the invalidation callback asynchronously after construction, and it cannot receive an invalidation that happened before registration,
        /// so repeat "put the token back and refresh" until the service marks it expired.
        func expireSession() async throws {
            try await until {
                self.saveTokens()
                _ = try? await self.authSession.refresh()
                try? await Task.sleep(for: .milliseconds(10))
                return self.service.signIn.sessionExpired
            }
        }

        /// Waits for a successful sign-in to settle. The sign-in port stores the tokens before the service writes its snapshot, so `isLoggedIn` alone already
        /// holds while `signIn` still shows the attempt in progress; the predicate includes the snapshot the assertions read.
        func untilSignedIn() async throws {
            try await until { self.service.isLoggedIn && self.service.signIn.status == .idle }
        }

        func until(_ condition: @MainActor () async -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await condition()) {
                guard ContinuousClock.now < deadline else {
                    Issue.record("condition not met within 3s")
                    throw CancellationError()
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    @MainActor
    private final class Recorder {
        var openedMainWindow = 0
        var copied: [String] = []
    }
}

/// A sign-in port controlled by the test: `signIn` waits until the test gives a result or the task is cancelled.
actor FakeBrowserSignIn: BrowserSignInPort {
    static let link = URL(string: "https://auth.example.test/app/v1/auth/authorize?state=fixture")!

    private(set) var signInCalls = 0
    private(set) var language: String?
    private(set) var reopenCalls = 0
    private(set) var cancelledCalls = 0
    private var browserOpens = true
    private var result: Result<Void, BrowserSignInError>?
    private let onSuccess: @Sendable () -> Void

    init(onSuccess: @escaping @Sendable () -> Void) {
        self.onSuccess = onSuccess
    }

    func setBrowserOpens(_ opens: Bool) { browserOpens = opens }
    func complete(_ result: Result<Void, BrowserSignInError>) { self.result = result }

    func signIn(language: String, onAuthorizationPage: @escaping @Sendable (BrowserAuthorizationPage) async -> Void) async throws {
        self.language = language
        signInCalls += 1
        await onAuthorizationPage(BrowserAuthorizationPage(url: Self.link, didOpen: browserOpens))
        while true {
            if Task.isCancelled {
                cancelledCalls += 1
                throw BrowserSignInError.cancelled
            }
            if let result {
                self.result = nil
                if case .success = result { onSuccess() }
                return try result.get()
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    func reopenAuthorizationPage() async -> Bool {
        reopenCalls += 1
        return browserOpens
    }
}

/// The refresh endpoint always replies "refresh token is invalid", to trigger session invalidation.
private final class RejectedRefreshURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"code":"AUTH_REFRESH_INVALID","message":"refresh token invalid"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
