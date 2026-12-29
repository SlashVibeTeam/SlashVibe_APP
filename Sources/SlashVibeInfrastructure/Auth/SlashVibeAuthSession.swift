import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

enum JWTPayloadReader {
    static func expirationDate(for token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }

        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 {
            base64.append("=")
        }

        guard let data = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }

        if let exp = json["exp"] as? TimeInterval {
            return Date(timeIntervalSince1970: exp)
        }
        if let exp = json["exp"] as? Int {
            return Date(timeIntervalSince1970: TimeInterval(exp))
        }
        return nil
    }
}

/// The session is cleared locally but the backend did not confirm its revocation; only
/// ``SlashVibeAuthSession/revokeSignedOutSession()`` is left to retry.
public struct SessionRevocationError: Error {
    public let underlying: any Error
}

/// JWT access/refresh dual-token session (`AuthTokenSource`).
/// `currentToken()` refreshes automatically when the token is about to expire (<60s); `refresh()` forces a refresh (the caller retries once after a 401).
/// A refresh failure (`AUTH_REFRESH_INVALID` and other session-invalid codes) → clear the local session and call back `onSessionInvalidated`.
/// Every refresh sent and every change to the stored pair leaves one log line (docs/modules/Auth/backend-auth.md, "Trace a sign-out").
public actor SlashVibeAuthSession: AuthTokenSource {
    private let credentials: LocalCredentialStore
    private var generation = 0
    private var pendingRevocation: String?
    nonisolated(unsafe) private let defaults: UserDefaults
    private let makeAuthClient: @Sendable () -> SlashVibeAuthClient
    private var ongoingRefresh: Task<String, Error>?
    private var onSessionInvalidated: (@Sendable (String) -> Void)?
    private let log: @Sendable (String, LogLevel) -> Void

    public init(
        credentials: LocalCredentialStore,
        makeAuthClient: @escaping @Sendable () -> SlashVibeAuthClient,
        onSessionInvalidated: (@Sendable (String) -> Void)? = nil,
        log: @escaping @Sendable (String, LogLevel) -> Void = { SlashVibeLog.log($0, category: .auth, level: $1) }
    ) {
        self.credentials = credentials
        self.defaults = credentials.defaults
        self.makeAuthClient = makeAuthClient
        self.onSessionInvalidated = onSessionInvalidated
        self.log = log
    }

    public func setOnSessionInvalidated(_ handler: (@Sendable (String) -> Void)?) {
        onSessionInvalidated = handler
    }

    public nonisolated var credentialState: LocalCredentialState {
        do {
            return try credentials.load() == nil ? .absent : .present
        } catch {
            SlashVibeLog.log("Session credentials unavailable", category: .auth, level: .error)
            return .unavailable
        }
    }

    public nonisolated var isLoggedIn: Bool { credentialState == .present }

    public nonisolated var displayUsername: String? {
        let username = defaults.string(forKey: InfrastructureStorageKeys.AuthProfile.username)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let username, !username.isEmpty else { return nil }
        return username
    }

    public nonisolated var displayName: String? {
        let name = defaults.string(forKey: InfrastructureStorageKeys.AuthProfile.displayName)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name, !name.isEmpty else { return nil }
        return name
    }

    /// Prefer backend `displayName`, then the signed-in account (`displayUsername`).
    public nonisolated var accountDisplayName: String? {
        displayName ?? displayUsername
    }

    /// Writes the token obtained from browser sign-in into the existing credential store; after the profile cache is cleared it is fetched again for the new account.
    public func adopt(_ tokens: AuthTokenPair) async throws {
        try Task.checkCancellation()
        try credentials.save(tokens)
        resetSessionState()
        logCredentials("stored", trigger: "browser_sign_in", tokens)
    }

    private func resetSessionState() {
        generation += 1
        ongoingRefresh?.cancel()
        ongoingRefresh = nil
        defaults.removeObject(forKey: InfrastructureStorageKeys.AuthProfile.username)
        defaults.removeObject(forKey: InfrastructureStorageKeys.AuthProfile.displayName)
    }

    /// Refreshes the cached email / displayName (`GET /app/v1/user/me`).
    /// A no-op when not signed in or on failure, keeping the existing cache.
    public func syncProfile() async {
        let started = generation
        guard isLoggedIn else { return }
        do {
            let accessToken = try await currentToken()
            let profile = try await makeAuthClient().fetchCurrentUser(accessToken: accessToken)
            guard generation == started else { return }
            apply(profile: profile)
        } catch {
            SlashVibeLog.log(
                "auth profile sync failed",
                category: .auth,
                level: .debug
            )
        }
    }

    /// Clears the local session, then revokes it. Throws ``SessionRevocationError`` when only the revocation failed.
    public func logout() async throws {
        let started = generation
        if let ongoingRefresh { _ = await ongoingRefresh.result }
        guard generation == started else { return }
        if let pair = try credentials.load() {
            try clearLocalSession()
            pendingRevocation = pair.refreshToken
            logCredentials("cleared", trigger: "sign_out", pair)
        }
        try await revokeSignedOutSession()
    }

    /// Submits the revocation a logout still owes; does nothing when none is owed. Never touches the stored
    /// credentials: they may belong to a session signed in since.
    public func revokeSignedOutSession() async throws {
        guard let token = pendingRevocation else { return }
        do {
            try await makeAuthClient().revoke(refreshToken: token)
            if pendingRevocation == token { pendingRevocation = nil }
        } catch {
            log(
                "auth revoke submitted=\(CredentialFingerprint.of(token)) result=\(Self.failureLabel(for: error)) store=\(credentials.storeDescription)",
                .warning)
            throw SessionRevocationError(underlying: error)
        }
    }

    public func clearLocalSession() throws {
        try credentials.save(nil)
        resetSessionState()
    }

    public func currentToken() async throws -> String {
        guard let pair = try credentials.load() else { throw AuthTokenError.notAuthenticated }
        if let expiry = JWTPayloadReader.expirationDate(for: pair.accessToken),
           expiry <= Date().addingTimeInterval(60) {
            return try await refreshAccessToken(forced: false)
        }
        return pair.accessToken
    }

    public func refresh() async throws -> String {
        try await refreshAccessToken(forced: true)
    }

    private func refreshAccessToken(forced: Bool) async throws -> String {
        if let ongoingRefresh {
            return try await ongoingRefresh.value
        }

        let started = generation
        let task = Task<String, Error> {
            guard let original = try credentials.load() else { throw AuthTokenError.notAuthenticated }
            do {
                let pair = try await submitRefresh(original.refreshToken, forced: forced)
                guard started == generation, let current = try credentials.load() else {
                    throw AuthTokenError.notAuthenticated
                }
                guard current == original else { return current.accessToken }
                try credentials.save(pair)
                logCredentials("stored", trigger: "refresh", pair)
                return pair.accessToken
            } catch let error as SlashVibeAuthError {
                guard started == generation else { throw AuthTokenError.notAuthenticated }
                if let current = try credentials.load(), current != original {
                    return current.accessToken
                }
                if error.isSessionInvalidating, case .server(let code, _) = error {
                    try clearLocalSession()
                    logCredentials("cleared", trigger: "refresh_rejected", original)
                    onSessionInvalidated?(code)
                    throw AuthTokenError.sessionInvalidated(code: code)
                }
                throw AuthTokenError.refreshFailed
            }
        }
        ongoingRefresh = task
        defer { if started == generation { ongoingRefresh = nil } }
        return try await task.value
    }

    /// Sends one refresh and leaves its log line; callers that joined the refresh in flight add none.
    private func submitRefresh(_ refreshToken: String, forced: Bool) async throws -> AuthTokenPair {
        let request = "auth refresh trigger=\(forced ? "unauthorized_retry" : "proactive") submitted=\(CredentialFingerprint.of(refreshToken))"
        do {
            let pair = try await makeAuthClient().refresh(refreshToken: refreshToken)
            log("\(request) result=success store=\(credentials.storeDescription)", .notice)
            return pair
        } catch {
            log("\(request) result=\(Self.failureLabel(for: error)) store=\(credentials.storeDescription)", .warning)
            throw error
        }
    }

    private func logCredentials(_ change: String, trigger: String, _ pair: AuthTokenPair) {
        log(
            "auth credentials \(change) trigger=\(trigger) refresh=\(CredentialFingerprint.of(pair.refreshToken)) store=\(credentials.storeDescription)",
            .notice)
    }

    /// Log lines are public, so an error answer is named by its code alone, without its message. The one exception is `AUTH_UNKNOWN`,
    /// which `SlashVibeAuthClient` gives an answer without an error code: that message is the client's own and holds the HTTP status.
    private static func failureLabel(for error: Error) -> String {
        switch error {
        case SlashVibeAuthError.server("AUTH_UNKNOWN", let message): return "AUTH_UNKNOWN(\(message))"
        case SlashVibeAuthError.server(let code, _): return code
        case let error as SlashVibeAuthError: return "\(error)"
        case let error as URLError: return "network(\(error.code.rawValue))"
        default: return "\(type(of: error))"
        }
    }

    private func apply(profile: SlashVibeUserProfile) {
        defaults.set(profile.email, forKey: InfrastructureStorageKeys.AuthProfile.username)
        defaults.set(profile.displayName, forKey: InfrastructureStorageKeys.AuthProfile.displayName)
    }
}
