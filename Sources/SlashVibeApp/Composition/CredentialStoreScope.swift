import Foundation
import SlashVibeInfrastructure

/// Which copy of the app runs, as far as its backend credentials are concerned.
///
/// Every build carries the production bundle identifier, and a refresh, a sign-in or a sign-out replaces the stored credentials, so
/// copies that share one stored pair change each other's session (docs/modules/Auth/backend-auth.md, "Separate copies of the app").
/// Only the token pair and the profile cache are kept apart: every other preference stays shared, so a development copy keeps the
/// onboarding and consent of the machine it runs on.
enum CredentialStoreScope {
    /// A Release build outside a build products directory: the copy a user runs.
    case installed
    /// A Debug build wherever it is installed (`Scripts/dev.sh` installs one into /Applications), or any build run from a build
    /// products directory.
    case development
    /// A Debug launch with a preferences domain of its own: the profile cache stays in that domain and the token pair in memory.
    case endToEnd

    /// The preferences domain of the development copy's profile cache.
    static let developmentDomainName = AppBundleIdentity.expectedBundleIdentifier + ".isolated-credentials"

    /// The Keychain service the token pair is kept under; nil keeps it in memory.
    var keychainService: String? {
        let installedService = AppBundleIdentity.expectedBundleIdentifier + ".session"
        switch self {
        case .installed: return installedService
        case .development: return installedService + ".development"
        case .endToEnd: return nil
        }
    }

    /// `bundlePath` is the app bundle's path with symbolic links resolved.
    static func resolve(isDebugBuild: Bool, hasOwnPreferences: Bool, bundlePath: String) -> CredentialStoreScope {
        if hasOwnPreferences { return .endToEnd }
        return isDebugBuild || bundlePath.contains("/Build/Products/") ? .development : .installed
    }
}
