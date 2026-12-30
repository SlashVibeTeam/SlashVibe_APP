import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

/// Avatar menu (design mock "Avatar menu expanded"): expands in place on the account row, width 238, left-aligned with the sidebar content.
/// When not signed in, clicking "Sign in" does not collapse the menu, and the area below the divider is replaced by the sign-in process (`AccountMenuSignInPanel`).
struct AccountMenuPopover: View {
    let name: String
    let email: String?
    var badge: AccountDisplay.Badge?
    let onClose: () -> Void
    let onSettings: () -> Void
    let onContact: () -> Void
    let onHelp: () -> Void
    let onGettingStarted: () -> Void
    let credentialState: LocalCredentialState
    private var isSignedIn: Bool { credentialState == .present }
    var signIn = BrowserSignInSnapshot()
    var signInActions = BrowserSignInActions()
    let onSignOut: () -> Void
    @AppStorage(AppAppearance.preferenceKey, store: AppPreferenceStore.current) private var appearance = AppAppearance.Selection.dark.rawValue
    @Environment(\.popoverPresentation) private var presentation

    /// Default inner padding of `SVPopoverSurface`; the outer layer aligns the header to the sidebar account row according to it.
    static let surfacePadding: CGFloat = 6
    /// Width of the header (avatar, name, arrow), the same width as the sidebar account row: sidebar width − xxl on both sides − account row left inner padding xs.
    static let headerContentWidth = Theme.Layout.sidebarWidth - 2 * Theme.Spacing.xxl - Theme.Spacing.xs

    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    var body: some View {
        SVPopoverSurface(padding: Self.surfacePadding) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Button(action: onClose) {
                    HStack(spacing: Theme.Spacing.md) {
                        LogoMark(size: n(26))
                        Text(name).font(Typography.sectionTitle()).tracking(n(0.4))
                            .lineLimit(1)
                        if let badge { PlanBadge(badge: badge, size: 14) }
                        Spacer(minLength: 0)
                        // Overlaps the sidebar account row's arrow at the same position: rotates from pointing down to pointing up by expansion progress, and reverses on collapse.
                        SVIcon(asset: "V2ChevronDown", size: n(20))
                            .rotationEffect(.degrees(180 * (presentation ?? 1))).opacity(0.4)
                    }
                    .frame(width: Self.headerContentWidth)
                    .foregroundStyle(Theme.Colors.inkSecondaryStrong)
                    .padding(.leading, Theme.Spacing.xs).padding(.trailing, Theme.Spacing.xs).frame(height: n(27)).padding(.top, Theme.Spacing.xxs)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.svText)
                .accessibilityLabel(AppCopy.accountMenu)
                .accessibilityAddTraits(.isSelected)
                if credentialState == .unavailable {
                    accountLine(L10n.AppMain.credentialsUnavailable, color: Theme.Colors.warning)
                } else if showsSessionExpired {
                    accountLine(signIn.sessionNotice, color: Theme.Colors.warning)
                } else if let email {
                    accountLine(email, color: Theme.Colors.textMuted)
                }
                SVPopoverMenuSeparator()
                if isSignedIn || signIn.status == .idle { menuItems } else {
                    AccountMenuSignInPanel(status: signIn.status, actions: signInActions)
                }
            }
            // Width takes the larger of the header and each row's ideal width: the header has fixed width, and the menu is at least as wide as it; when some row's copy is longer (English
            // "Appearance" plus a segmented control) the menu grows to the right and the header still overlaps the sidebar account row in place. The whole block must not be given a fixed width —
            // when content exceeds the fixed width it overflows centered and the header shifts left with it.
            .fixedSize(horizontal: true, vertical: false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(AppCopy.accountMenu)
    }

    private var showsSessionExpired: Bool { !isSignedIn && signIn.sessionExpired }

    /// A line of small text below the name (email, or "Sign-in expired"), with its left edge aligned to the name.
    private func accountLine(_ text: String, color: Color) -> some View {
        Text(text).font(Typography.caption())
            .foregroundStyle(color)
            .lineLimit(1).truncationMode(.middle)
            .frame(width: Self.headerContentWidth - n(26) - Theme.Spacing.md, alignment: .leading)
            .padding(.leading, Theme.Spacing.xs + n(26) + Theme.Spacing.md).padding(.top, Theme.Spacing.xs).padding(.bottom, Theme.Spacing.xxs)
    }

    @ViewBuilder
    private var menuItems: some View {
        // No item is pre-highlighted on open: only the row under the mouse hover has a background.
        SVPopoverMenuItem(title: CreatorCopy.settings, icon: "V2Settings", action: onSettings)
        SVPopoverMenuItem(title: AppCopy.appearance, icon: "V2Moon") {
            SVSegmented(options: [(AppAppearance.Selection.dark.rawValue, AppCopy.appearanceDark),
                                  (AppAppearance.Selection.light.rawValue, AppCopy.appearanceLight)],
                        selection: $appearance)
        }
        SVPopoverMenuSeparator()
        SVPopoverMenuItem(title: CreatorCopy.contactUs, icon: "V2Mail", action: onContact)
        SVPopoverMenuItem(title: AppCopy.help, icon: "V2Help", action: onHelp)
        SVPopoverMenuItem(title: CreatorCopy.gettingStarted, icon: "V2Book", action: onGettingStarted)
        SVPopoverMenuSeparator()
        if isSignedIn {
            SVPopoverMenuItem(title: AppCopy.signOut, icon: "V2Logout", action: onSignOut)
        } else if credentialState == .absent {
            SVPopoverMenuItem(title: signIn.sessionExpired ? AppCopy.signInAgain : AppCopy.signIn, icon: "V2User",
                       action: signInActions.begin)
        }
    }
}

/// Status panel: expands upward in place from the sidebar bottom, 320 wide, on the same floating surface as the avatar
/// menu (corner radius 12, padding 6, row text 13, captions 12). Two sections: updates and credits.
struct StatusPanelPopover: View {
    let account: AccountDisplay
    let updateBadge: UpdateBadgeKind?
    /// The available app version; empty when the update service has not reported one.
    let appVersion: String
    /// A firmware update installs only with the device connected: while disconnected there is no Update button, and
    /// the caption asks to connect first.
    @ObservedObject var device: ScreenPresentationModel
    let onUpdate: (UpdateBadgeKind) -> Void
    let onOpenPlans: () -> Void
    let onClose: () -> Void
    /// Nil: no bug button in the status row.
    let onReportBug: (() -> Void)?

    static let width: CGFloat = nightScaled(320)
    /// Distance from the panel's bottom status row to the panel's leading and bottom edges.
    static let rowLeadingInset: CGFloat = nightScaled(10)
    static let rowBottomInset: CGFloat = nightScaled(11)
    /// The panel's bottom status row sits exactly over the sidebar's bottom status row, so expanding does not jump:
    /// same width (sidebar width minus xxl on each side). The outer layer places the panel at the sidebar's xxl
    /// margin minus the two insets above (see `ShellOverlayLayer`).
    static let rowWidth: CGFloat = Theme.Layout.sidebarWidth - 2 * Theme.Spacing.xxl

    var body: some View {
        VStack(spacing: nightScaled(0)) {
            VStack(alignment: .leading, spacing: nightScaled(0)) {
                if let updateBadge {
                    sectionHeader(AppCopy.updates)
                    row(icon: updateBadge == .app ? "V2Download" : "V2Chip") {
                        Text(updateTitle(updateBadge))
                    } trailing: {
                        if UpdateEntryAttention.isActionable(
                            badge: updateBadge, deviceConnected: device.connectionState.acceptsFirmwareUpdate) {
                            SVButton(title: updateBadge == .app ? AppCopy.restart : AppCopy.update, size: .compact) {
                                onUpdate(updateBadge)
                            }
                        } else {
                            Text(AppCopy.firmwareConnectToUpdate).font(Typography.caption())
                                .foregroundStyle(Theme.Colors.textMuted).fixedSize()
                        }
                    }
                    SVPopoverMenuSeparator()
                }
                sectionHeader(AppCopy.monthlyBalance)
                row(icon: "V2Gauge", alignTop: true) {
                    if let credits = account.credits {
                        VStack(alignment: .leading, spacing: nightScaled(0)) {
                            if account.freeDictation {
                                Text(AppCopy.entitlementDictationFree).foregroundStyle(Theme.Colors.logoAccent)
                            }
                            Text(AppCopy.creditsFraction(credits.planRemaining, credits.total)).monospacedDigit()
                            if let fraction = credits.planFraction {
                                GeometryReader { proxy in
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Theme.Colors.popoverLine)
                                        Capsule().fill(Theme.Colors.logoAccent)
                                            .frame(width: proxy.size.width * fraction)
                                    }
                                }
                                .frame(height: nightScaled(4))
                                .padding(.top, nightScaled(5)).padding(.bottom, nightScaled(4))
                            }
                            Text(AppCopy.resets(AppFormat.monthDayTime(credits.nextResetAt)))
                                .font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                            Text(AppCopy.extraBalance(credits.extraRemaining.formatted()))
                                .monospacedDigit().padding(.top, Theme.Spacing.sm)
                        }
                    } else {
                        Text(account.creditsLabel).foregroundStyle(Theme.Colors.textMuted)
                    }
                } trailing: {
                    SVButton(title: AppCopy.viewPlans, size: .compact, action: onOpenPlans)
                }
            }
            .padding(nightScaled(6))
            Rectangle().fill(Theme.Colors.popoverLine).frame(height: 1).padding(.top, Theme.Spacing.xs)
            SidebarStatusRow(account: account, updateBadge: updateBadge, device: device, onOpen: onClose,
                             onReportBug: onReportBug)
                .frame(width: Self.rowWidth)
                .padding(.leading, Self.rowLeadingInset)
                .padding(.top, Theme.Spacing.sm).padding(.bottom, Self.rowBottomInset)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: Self.width)
        .floatingSurface(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.StatusBar.status)
    }

    /// The firmware row names no version: the firmware set has no single version to show.
    private func updateTitle(_ badge: UpdateBadgeKind) -> String {
        switch badge {
        case .app: appVersion.isEmpty ? CreatorCopy.softwareUpdateSection : AppCopy.appVersion(appVersion)
        case .firmware: CreatorCopy.firmwareUpdateAvailableTitle
        }
    }

    /// Section header (`.ib-h`): height 28, muted text 12, horizontal padding 10.
    private func sectionHeader(_ title: String) -> some View {
        HStack {
            Text(title).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
            Spacer()
        }
        .padding(.horizontal, nightScaled(10)).frame(height: nightScaled(28))
    }

    /// One row (`.ib-r`): 16-wide icon, body text 13, trailing button; at least 36 tall.
    private func row<C: View, T: View>(icon: String, alignTop: Bool = false,
                                       @ViewBuilder content: () -> C, @ViewBuilder trailing: () -> T) -> some View {
        HStack(alignment: alignTop ? .top : .center, spacing: nightScaled(10)) {
            SVIcon(asset: icon, size: nightScaled(13))
                .foregroundStyle(Theme.Colors.textMuted)
                .frame(width: nightScaled(16))
                .padding(.top, alignTop ? nightScaled(3) : 0)
            content()
                .font(Typography.control()).foregroundStyle(Theme.Colors.textPrimary)
                .lineLimit(2).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .padding(.horizontal, nightScaled(10)).padding(.vertical, nightScaled(6))
        .frame(minHeight: nightScaled(36))
        .contentShape(Rectangle())
    }
}

extension View {
    /// Day-mode link: black text with a 2pt neon-green underline (the design mock's `.db-lnk` day rule); night mode uses green text only.
    func v2LinkUnderline() -> some View { modifier(SVLinkUnderline()) }
}

private struct SVLinkUnderline: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if colorScheme == .light {
                Rectangle().fill(Theme.Colors.accentFill).frame(height: nightScaled(2)).offset(y: nightScaled(3))
            }
        }
    }
}
