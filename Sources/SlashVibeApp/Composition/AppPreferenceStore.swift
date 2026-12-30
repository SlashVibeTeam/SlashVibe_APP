import Foundation

/// The app's preference store: the one object every store and every `@AppStorage` reads and writes.
///
/// The product's store is the standard domain. In a Debug build, when `SLASHVIBE_DEBUG_PREFERENCES_DOMAIN` names another domain,
/// that domain is the store instead: the end-to-end run's way to give the app preferences of its own, which it deletes afterwards.
/// macOS answers `UserDefaults` from the user's real preferences whatever the home directory says, so a sandboxed home alone leaves
/// the app on the developer's own onboarding, account and switches; a domain of its own does not.
///
/// The backend profile cache is the one exception: `credentials` holds it, and `CredentialStoreScope` decides where that is.
enum AppPreferenceStore {
    static let environmentKey = "SLASHVIBE_DEBUG_PREFERENCES_DOMAIN"

    /// Opened once, at first use, and the same object for the whole process, as `.standard` is. `UserDefaults` is documented as
    /// thread-safe but is not marked `Sendable`, and stores and views reach it from any isolation, as they reached `.standard`.
    nonisolated(unsafe) static let current: UserDefaults = resolve(environment: ProcessInfo.processInfo.environment)

    /// Which copy of the app this process is, decided once.
    static let credentialScope: CredentialStoreScope = {
        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = false
        #endif
        return CredentialStoreScope.resolve(
            isDebugBuild: isDebugBuild,
            hasOwnPreferences: current !== UserDefaults.standard,
            bundlePath: Bundle.main.bundleURL.resolvingSymlinksInPath().path)
    }()

    /// The store of the backend profile cache; shares `current`'s isolation caveat.
    nonisolated(unsafe) static let credentials: UserDefaults = {
        guard credentialScope == .development else { return current }
        guard let suite = UserDefaults(suiteName: CredentialStoreScope.developmentDomainName) else {
            preconditionFailure("The credentials domain \(CredentialStoreScope.developmentDomainName) could not be opened")
        }
        return suite
    }()

    /// `makeDomain` opens the domain the environment names; a test hands in one that keeps nothing on disk.
    static func resolve(
        environment: [String: String],
        makeDomain: ((String) -> UserDefaults?)? = nil
    ) -> UserDefaults {
        #if DEBUG
        if let domain = environment[environmentKey], !domain.isEmpty {
            guard let suite = (makeDomain ?? { UserDefaults(suiteName: $0) })(domain) else {
                preconditionFailure("The debug preferences domain \(domain) could not be opened")
            }
            return suite
        }
        #else
        _ = makeDomain
        #endif
        return .standard
    }
}
