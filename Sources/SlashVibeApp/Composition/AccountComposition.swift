import Foundation
import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure

/// Composition point for account, quota and payment: the real client calls the backend's `/app/v1/account/*`.
/// Debug builds can switch to the fake client with the preference `account.preview.useFake`; Release builds do not
/// contain the fake client.
@MainActor
enum AccountComposition {
    static func makeCoordinator(authenticatedSession: AuthenticatedURLSession) -> AccountCoordinator {
        AccountCoordinator(client: makeClient(authenticatedSession: authenticatedSession))
    }

    private static func makeClient(authenticatedSession: AuthenticatedURLSession) -> any AccountClient {
        #if DEBUG
        if AppPreferenceStore.current.bool(forKey: AppPreferenceKeys.AccountPreview.useFake) {
            return PreviewAccountClient(defaults: AppPreferenceStore.current)
        }
        #endif
        return BackendAccountClient(origin: BackendEndpointConfiguration.defaultUserOrigin,
                                    authenticatedSession: authenticatedSession)
    }
}
