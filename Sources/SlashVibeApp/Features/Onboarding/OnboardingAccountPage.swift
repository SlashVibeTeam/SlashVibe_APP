import SwiftUI

/// One row of the preparation pages: what is asked for, why, and the button that grants it.
struct OnboardingPermissionCard: View {
    let title: String
    let hint: String
    let granted: Bool
    var actionLabel = OnboardingCopy.enable
    var grantedLabel = OnboardingCopy.enabled
    let action: () -> Void
    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    var body: some View {
        HStack(spacing: n(24)) {
            VStack(alignment: .leading, spacing: n(8)) {
                Text(title).font(Typography.onboarding(size: 28, weight: .medium))
                Text(hint).font(Typography.onboarding(size: 18.2, weight: .light))
            }
            Spacer()
            Button(granted ? grantedLabel : actionLabel, action: action)
                .font(Typography.onboarding(size: 16, weight: .bold))
                .buttonStyle(OnboardingGlowButtonStyle(capsule: true, completed: granted))
                .frame(width: n(120), height: n(42)).disabled(granted)
        }
        .padding(.horizontal, n(49)).frame(height: n(126))
        .background(Color(hex: 0x111111), in: RoundedRectangle(cornerRadius: n(20)))
    }
}

/// The account page's only card. While a browser sign-in is running or has failed, the card
/// carries its title and the line below carries what to do about it.
struct OnboardingAccountCard: View {
    @ObservedObject var credentials: BrowserSignInStore
    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    var body: some View {
        let status = credentials.signIn.status
        VStack(alignment: .leading, spacing: n(20)) {
            OnboardingPermissionCard(
                title: OnboardingCopy.account,
                hint: status.copy?.title ?? L10n.AppVoice.voiceEngineCloudSignInHint,
                granted: credentials.isLoggedIn,
                actionLabel: AppCopy.signIn, grantedLabel: CreatorCopy.signedIn
            ) {
                if status.isInProgress { credentials.reopenBrowserSignIn() } else { credentials.beginBrowserSignIn() }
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
