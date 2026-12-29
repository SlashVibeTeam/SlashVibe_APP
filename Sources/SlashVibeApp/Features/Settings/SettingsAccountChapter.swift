import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

// Chapter of the settings page, design spec Page v2. Account name and email come from the sign-in profile; quota
// comes from `/app/v1/account/summary`.

/// Account profile, monthly and extra balances, entitlements and sign-in controls.
struct SettingsAccountChapter: View {
    @EnvironmentObject private var appServices: AppServices
    @EnvironmentObject private var router: ShellRouter
    @EnvironmentObject private var account: AccountStore

    var body: some View {
        switch appServices.credentials.credentialState {
        case .present: signedIn
        case .absent: signedOut
        case .unavailable:
            SVSettingsCard {
                SVSettingsRow(title: L10n.AppMain.credentialsUnavailable) {
                    SVSmallButton(title: AppCopy.tryAgain, action: appServices.credentials.retryCredentials)
                }
            }
        }
    }

    /// The Settings page has no avatar menu, so the sign-in process is in this row: the title and description are replaced by the process, and the right side is replaced by the matching button.
    private var signedOut: some View {
        let status = appServices.credentials.signIn.status
        let actions = BrowserSignInActions(appServices.credentials)
        return VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            SVSettingsGroupLabel(AppCopy.accountManagement)
            SVSettingsCard {
                SVSettingsRow(title: status.copy?.title ?? AppCopy.signInTitle,
                              hint: status.copy?.detail ?? AppCopy.signInHint, hintBelow: true) {
                    HStack(spacing: Theme.Spacing.sm) { signInControls(status, actions) }
                }
            }
        }
    }

    @ViewBuilder
    private func signInControls(_ status: BrowserSignInStatus, _ actions: BrowserSignInActions) -> some View {
        switch status {
        case .idle:
            SVSmallButton(title: AppCopy.signIn, action: actions.begin)
        case .waitingForBrowser:
            SVBusyIndicator()
            SVSmallButton(title: AppCopy.signInReopen, action: actions.reopen)
            SVSmallButton(title: CreatorCopy.cancel, action: actions.cancel)
        case .browserUnavailable:
            SVSmallButton(title: AppCopy.signInCopyLink, action: actions.copyLink)
            // Consistent with the same state as the avatar menu: closing is equivalent to abandoning this attempt.
            SVSmallButton(title: CreatorCopy.close, action: actions.cancel)
        case .failed:
            SVSmallButton(title: AppCopy.signInRetry, action: actions.begin)
        }
    }

    private var signedIn: some View {
        let display = AccountDisplay(account.snapshot)
        return VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            SVSettingsGroupLabel(CreatorCopy.profile)
            SVSettingsCard {
                SVSettingsRow(title: CreatorCopy.name) {
                    Text(appServices.credentials.displayName ?? CreatorCopy.notRetrieved).foregroundStyle(Theme.Colors.textMuted)
                }
                SVSettingsRow(title: CreatorCopy.account) {
                    Text(appServices.credentials.accountEmail ?? CreatorCopy.notRetrieved).foregroundStyle(Theme.Colors.textMuted)
                        .textSelection(.enabled)
                }
            }
            SVSettingsGroupLabel(AppCopy.credits)
            SVSettingsCard {
                if let credits = display.credits {
                    if display.freeDictation {
                        SVSettingsRow(title: AppCopy.entitlementDictationFree) {
                            Text(AppCopy.entitlementOn).foregroundStyle(Theme.Colors.logoAccent)
                        }
                    }
                    SVSettingsRow(title: AppCopy.creditsThisPeriod, hint: AppCopy.resets(AppFormat.monthDayTime(credits.nextResetAt)),
                                  hintBelow: true) {
                        Text(AppCopy.creditsFraction(credits.planRemaining, credits.total)).monospacedDigit()
                    }
                    if let fraction = credits.planFraction {
                        CreditsUsageBar(fraction: fraction, exhausted: display.creditsOut != nil)
                            .padding(.top, Theme.Spacing.xxs).padding(.bottom, Theme.Spacing.md)
                    }
                    SVSettingsRow(title: AppCopy.extraCredits) {
                        Text(credits.extraRemaining.formatted()).monospacedDigit()
                    }
                } else {
                    SVSettingsRow(title: AppCopy.creditsThisPeriod) {
                        Text(display.unknownReason ?? AppCopy.accountUnavailable).foregroundStyle(Theme.Colors.textMuted)
                        if account.snapshot.summary.error != nil {
                            SVSmallButton(title: AppCopy.tryAgain) { Task { await account.refreshSummary() } }
                        }
                    }
                }
            }
            if let entitlements = display.summary?.entitlements {
                SVSettingsGroupLabel(AppCopy.entitlementsGroup)
                SVSettingsCard {
                    ForEach(AccountFeature.allCases.filter { !display.freeDictation || $0 != .proDictationFree }, id: \.self) { feature in
                        entitlementRow(Self.title(feature),
                                       value: entitlements.feature(feature).value.map(Self.featureValue))
                    }
                    ForEach(entitlements.unrecognizedFeatureKeys, id: \.self) { key in
                        entitlementRow(key, value: entitlements.features[key].map(Self.featureValue))
                    }
                    ForEach(AccountLimit.allCases, id: \.self) { limit in
                        entitlementRow(Self.title(limit),
                                       value: entitlements.limit(limit).value.map(Self.limitValue(limit)))
                    }
                    ForEach(entitlements.unrecognizedLimitKeys, id: \.self) { key in
                        entitlementRow(key, value: entitlements.limits[key].map { $0.formatted() })
                    }
                }
            }
            SVSettingsGroupLabel(AppCopy.accountManagement)
            SVSettingsCard {
                SVSettingsRow(title: AppCopy.signOut) {
                    SVSmallButton(title: AppCopy.signOutEllipsis) { router.present(.signOut) }
                }
            }
        }
        .task { await account.refreshSummary() }
    }

    /// One entitlement row: the value the backend sent; a value it did not send shows "temporarily unavailable", not
    /// "not included".
    private func entitlementRow(_ title: String, value: String?) -> some View {
        SVSettingsRow(title: title) {
            Text(value ?? AppCopy.accountUnavailable).foregroundStyle(Theme.Colors.textMuted)
        }
    }

    private static func featureValue(_ enabled: Bool) -> String {
        enabled ? AppCopy.entitlementOn : AppCopy.entitlementOff
    }

    private static func title(_ limit: AccountLimit) -> String {
        switch limit {
        case .macLimit: AppCopy.entitlementMacLimit
        }
    }

    private static func limitValue(_ limit: AccountLimit) -> (Int) -> String {
        switch limit {
        case .macLimit: AppCopy.entitlementMacLimitValue
        }
    }

    private static func title(_ feature: AccountFeature) -> String {
        switch feature {
        case .cloudSync: AppCopy.entitlementCloudSync
        case .workBrief: AppCopy.entitlementWorkBrief
        case .proDictationFree: AppCopy.entitlementDictationFree
        case .oauthUsable: AppCopy.entitlementOtherApps
        }
    }
}

/// Only the monthly allocation resets.
struct CreditsUsageBar: View {
    let fraction: Double
    let exhausted: Bool

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: nightScaled(0)) {
                (exhausted ? Theme.Colors.warning : Theme.Colors.textPrimary)
                    .frame(width: proxy.size.width * fraction)
                Spacer(minLength: 0)
            }
            .background(Theme.Colors.nightControl)
            .clipShape(RoundedRectangle(cornerRadius: nightScaled(3)))
        }
        .frame(height: nightScaled(6))
        .accessibilityHidden(true)
    }
}
