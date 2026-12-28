import SwiftUI

/// The account page's only card. While a browser sign-in is running or has failed, the card
/// carries its title and the line below carries what to do about it.
struct OnboardingAccountCard: View {
    @ObservedObject var credentials: BrowserSignInStore
    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    var body: some View {
        let status = credentials.signIn.status
        let unavailable = credentials.credentialState == .unavailable
        VStack(alignment: .leading, spacing: n(20)) {
            OnboardingPermissionCard(
                title: OnboardingCopy.account,
                hint: unavailable ? L10n.AppMain.credentialsUnavailable : status.copy?.title ?? L10n.AppVoice.voiceEngineCloudSignInHint,
                granted: credentials.isLoggedIn,
                actionLabel: unavailable ? AppCopy.tryAgain : AppCopy.signIn, grantedLabel: CreatorCopy.signedIn
            ) {
                if unavailable { credentials.retryCredentials() }
                else if status.isInProgress { credentials.reopenBrowserSignIn() } else { credentials.beginBrowserSignIn() }
            }
            if let detail = status.copy?.detail {
                Text(detail)
                    .font(Typography.onboarding(size: 18.2, weight: .light))
                    .foregroundStyle(.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, n(49))
            }
        }
    }
}
