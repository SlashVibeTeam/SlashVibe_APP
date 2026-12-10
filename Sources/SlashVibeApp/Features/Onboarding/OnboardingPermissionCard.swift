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
