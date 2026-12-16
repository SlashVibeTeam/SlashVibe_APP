import Foundation
import SlashVibeDomain

/// Browser sign-in parameters. A public client (RFC 8252): only a client ID, no client secret.
public struct BrowserSignInConfiguration: Equatable, Sendable {
    public let authorizeURL: URL
    public let clientID: String
    public let callbackPort: UInt16
    public let callbackPath: String
    public let timeout: Duration

    public init(authorizeURL: URL, clientID: String, callbackPort: UInt16, callbackPath: String, timeout: Duration) {
        self.authorizeURL = authorizeURL
        self.clientID = clientID
        self.callbackPort = callbackPort
        self.callbackPath = callbackPath
        self.timeout = timeout
    }

    /// Port zero asks the kernel for an available loopback port; see docs/modules/Auth/browser-sign-in.md.
    public static let callbackPort: UInt16 = 0
    public static let callbackPath = "/auth/callback"
    public static let clientID = "slashvibe-desktop"
    /// The link the backend result page opens; the scheme must match `CFBundleURLSchemes` in Info.plist.
    public static let appLinkScheme = "slashvibe"
    public static let appLink = "\(appLinkScheme)://open"

    enum Outcome: String {
        case success, cancelled, failed
    }

    /// Only the configured backend receives the outcome. Never forward the callback query.
    func resultURL(_ outcome: Outcome) -> URL {
        let base = authorizeURL.deletingLastPathComponent().appendingPathComponent("result")
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            preconditionFailure("Invalid sign-in origin")
        }
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { preconditionFailure("Invalid sign-in result URL") }
        return url.appendingPathComponent(outcome.rawValue)
    }

    /// The authorization page hangs on the auth origin injected at build time (currently the test environment).
    public static func official(authOrigin: String = BackendEndpointConfiguration.defaultAuthOrigin) -> BrowserSignInConfiguration {
        BrowserSignInConfiguration(
            authorizeURL: BackendEndpointConfiguration.Auth.authorizeURL(from: authOrigin),
            clientID: clientID,
            callbackPort: callbackPort,
            callbackPath: callbackPath,
            timeout: .seconds(300))
    }
}

/// One browser sign-in: generate PKCE and state → start the loopback listener → open the authorization page → wait for the callback →
/// verify state → exchange the token → write to the credential store → answer the browser. Only one at a time; each state is accepted only once.
/// Only a saved session can redirect the browser to the success page.
public actor BrowserSignInFlow: BrowserSignInPort {
    private let configuration: BrowserSignInConfiguration
    private let exchanger: any AuthorizationCodeExchangePort
    private let adoptTokens: @Sendable (AuthTokenPair) async throws -> Void
    private let openURL: @Sendable (URL) async -> Bool
    private let bindListener: @Sendable (UInt16, String) throws -> LoopbackRedirectListener
    /// The authorization page address of the sign-in in progress; cleared when sign-in ends.
    private var authorizationURL: URL?
    private var isRunning = false

    public init(
        configuration: BrowserSignInConfiguration,
        exchanger: any AuthorizationCodeExchangePort,
        adoptTokens: @escaping @Sendable (AuthTokenPair) async throws -> Void,
        openURL: @escaping @Sendable (URL) async -> Bool,
        bindListener: @escaping @Sendable (UInt16, String) throws -> LoopbackRedirectListener = { port, path in
            try LoopbackRedirectListener.bind(port: port, path: path)
        }
    ) {
        self.configuration = configuration
        self.exchanger = exchanger
        self.adoptTokens = adoptTokens
        self.openURL = openURL
        self.bindListener = bindListener
    }

    /// Throws ``BrowserSignInError`` on failure. The browser failing to open does not count as failure: the listener keeps waiting for the callback, a timeout or task cancellation.
    public func signIn(
        language: String,
        onAuthorizationPage: @escaping @Sendable (BrowserAuthorizationPage) async -> Void = { _ in }
    ) async throws {
        guard !isRunning else { throw BrowserSignInError.alreadyInProgress }
        isRunning = true
        defer {
            isRunning = false
            authorizationURL = nil
        }
        guard !Task.isCancelled else { throw BrowserSignInError.cancelled }

        let pkce = PKCEPair.generate()
        let state = PKCEPair.generateState()
        let listener: LoopbackRedirectListener
        do {
            listener = try bindListener(configuration.callbackPort, configuration.callbackPath)
        } catch LoopbackRedirectError.portInUse(let port) {
            throw BrowserSignInError.callbackPortInUse(port: port)
        } catch {
            throw BrowserSignInError.callbackListenerFailed(reason: String(describing: error))
        }
        defer { listener.close() }

        let authorizeURL = Self.authorizeURL(
            configuration: configuration, redirectURI: listener.redirectURI, challenge: pkce.challenge, state: state,
            language: language)
        authorizationURL = authorizeURL
        let didOpen = await openURL(authorizeURL)
        await onAuthorizationPage(BrowserAuthorizationPage(url: authorizeURL, didOpen: didOpen))

        let callback: LoopbackRedirectCallback
        do {
            callback = try await listener.nextCallback(timeout: configuration.timeout)
        } catch LoopbackRedirectError.timedOut {
            throw BrowserSignInError.timedOut
        } catch {
            throw BrowserSignInError.cancelled
        }

        let tokens: AuthTokenPair
        do {
            let code = try Self.authorizationCode(from: callback, expectedState: state)
            tokens = try await exchange(AuthorizationCodeGrant(
                code: code, codeVerifier: pkce.verifier,
                redirectURI: listener.redirectURI, clientID: configuration.clientID))
        } catch let error as BrowserSignInError {
            listener.redirect(to: configuration.resultURL(error.isUserDeclined || Task.isCancelled ? .cancelled : .failed))
            throw error
        }
        guard !Task.isCancelled else {
            listener.redirect(to: configuration.resultURL(.cancelled))
            throw BrowserSignInError.cancelled
        }
        do {
            try await adoptTokens(tokens)
            listener.redirect(to: configuration.resultURL(.success))
        } catch {
            listener.redirect(to: configuration.resultURL(.failed))
            throw BrowserSignInError.exchangeFailed(.invalidResponse)
        }
    }

    private func exchange(_ grant: AuthorizationCodeGrant) async throws -> AuthTokenPair {
        do {
            return try await exchanger.exchange(grant)
        } catch let error as AuthorizationCodeExchangeError {
            throw BrowserSignInError.exchangeFailed(error)
        } catch {
            throw BrowserSignInError.exchangeFailed(.invalidResponse)
        }
    }

    public func reopenAuthorizationPage() async -> Bool {
        guard let authorizationURL else { return false }
        return await openURL(authorizationURL)
    }

    static func authorizeURL(
        configuration: BrowserSignInConfiguration, redirectURI: URL, challenge: String, state: String, language: String
    ) -> URL {
        guard var components = URLComponents(url: configuration.authorizeURL, resolvingAgainstBaseURL: false) else {
            preconditionFailure("Invalid authorize URL: \(configuration.authorizeURL)")
        }
        components.queryItems = (components.queryItems ?? []) + [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: configuration.clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI.absoluteString),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: PKCEPair.method),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "ui_locales", value: language),
        ]
        guard let url = components.url else {
            preconditionFailure("Invalid authorize URL components: \(components)")
        }
        return url
    }

    /// state is verified before error: a callback whose state does not match was not sent back by this authorization page, so its content is not trusted at all.
    static func authorizationCode(from callback: LoopbackRedirectCallback, expectedState: String) throws -> String {
        guard let state = callback.value("state"), state == expectedState else {
            throw BrowserSignInError.stateMismatch
        }
        if callback.queryItems.contains(where: { $0.name == "error" }) {
            guard let error = callback.value("error"), !error.isEmpty else {
                throw BrowserSignInError.missingAuthorizationCode
            }
            if error == "access_denied", let reason = callback.value("error_description"),
               ["account_disabled", "account_not_allowed"].contains(reason) {
                throw BrowserSignInError.authorizationDenied(reason: reason)
            }
            throw BrowserSignInError.authorizationDenied(reason: error)
        }
        guard let code = callback.value("code"), !code.isEmpty else {
            throw BrowserSignInError.missingAuthorizationCode
        }
        return code
    }
}
