import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
import SwiftUI

/// Main window sidebar (design spec Page v2 "Shared · Sidebar"): account row, the three core pages, the plugin group
/// and the bottom status row.
/// `AppShellView` draws the avatar menu and the status panel as window-level overlays above the sidebar; this view only
/// sends the open actions.
struct Sidebar: View {

    @Environment(\.locale) private var interfaceLocale
    @EnvironmentObject private var appServices: AppServices
    let account: AccountDisplay
    @ObservedObject var plugins: DevicePluginStore
    let accountDisplayName: String
    var isSigningIn = false
    @Binding var selectedNavItem: NavItemID
    @Binding var selectedPlugin: String?
    var isAccountMenuOpen = false
    var onAccountMenu: () -> Void = {}
    var onStatusPanel: () -> Void = {}
    /// Nil: no bug button in the status row.
    var onReportBug: (() -> Void)?
    var onUpgrade: () -> Void = {}

    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    var body: some View {
        let _ = interfaceLocale
        VStack(alignment: .leading, spacing: 0) {
            SidebarAccountRow(name: accountDisplayName, badge: account.badge, showsUpgrade: account.showsUpgrade,
                              isOpen: isAccountMenuOpen,
                              isBusy: isSigningIn, onOpen: onAccountMenu, onUpgrade: onUpgrade)
                .padding(.leading, Theme.Spacing.xs)
                .padding(.bottom, Theme.Spacing.xxl)

            VStack(spacing: Theme.Spacing.md) {
                nav(.home, title: CreatorCopy.dashboard, icon: "V2Home")
                nav(.records, title: CreatorCopy.records, icon: "V2Records")
                nav(.dictionary, title: CreatorCopy.dictionary, icon: "V2Dictionary")
            }

            Text(AppCopy.pluginsGroup)
                .font(Typography.caption())
                .foregroundStyle(Theme.Colors.textMuted)
                .padding(.horizontal, Theme.Spacing.xs).padding(.top, Theme.Spacing.xxl).padding(.bottom, Theme.Spacing.sm)

            VStack(spacing: Theme.Spacing.md) {
                ForEach(plugins.pagePlugins, id: \.manifest.id) { status in
                    PluginSidebarItem(status: status,
                                      isSelected: selectedNavItem == .plugin && selectedPlugin == status.manifest.id) {
                        selectedPlugin = status.manifest.id
                        selectedNavItem = .plugin
                    }
                }
                // "Plugin Management" is permanently at the end of the plugin group: install/uninstall, enable/disable, configuration, logs.
                SVSidebarItem(title: AppCopy.managePlugins, icon: "V2Grid", isSelected: selectedNavItem == .plugins,
                                 muted: selectedNavItem != .plugins) {
                    selectedNavItem = .plugins
                }
            }

            Spacer(minLength: n(24))

            if let creditsOut = account.creditsOut {
                SidebarCreditsOutCard(state: creditsOut, onUpgrade: onUpgrade)
                    .padding(.bottom, Theme.Spacing.md)
                    .transition(.opacity.combined(with: .offset(y: n(8))))
            }
            SidebarStatusRow(account: account, updateBadge: appServices.updateBadgeStore.badge,
                             device: appServices.screenPresentation,
                             onOpen: onStatusPanel, onReportBug: onReportBug)
        }
        .animation(.easeOut(duration: 0.2), value: account.creditsOut)
        .padding(.leading, Theme.Spacing.xxl).padding(.trailing, Theme.Spacing.xxl)
        .padding(.top, n(48)).padding(.bottom, Theme.Spacing.xxl)
        .frame(width: Theme.Layout.sidebarWidth)
        .background(Theme.Colors.shellBackground)
    }

    private func nav(_ item: NavItemID, title: String, icon: String) -> some View {
        SVSidebarItem(title: title, icon: icon, isSelected: selectedNavItem == item) {
            selectedNavItem = item
        }
    }
}

/// Avatar, name, plan badge and disclosure arrow; a Free user also gets a filled Upgrade button after the name.
/// While sign-in is in progress and the menu is closed, a spinner takes the arrow's place.
struct SidebarAccountRow: View {
    let name: String
    /// nil: plan unknown (signed out, loading, or unreadable); no badge is drawn.
    var badge: AccountDisplay.Badge?
    var showsUpgrade = false
    var isOpen = false
    var isBusy = false
    var onOpen: () -> Void
    var onUpgrade: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    var body: some View {
        // The whole row is one button: avatar, name, the space between and the arrow all open the avatar menu. The row
        // is 27 high, short of 32, so the hit area extends above and below.
        // Free's Upgrade sits on top of the row and responds on its own, without opening the avatar menu.
        Button(action: onOpen) {
            HStack(spacing: Theme.Spacing.md) {
                LogoMark(size: n(26))
                Text(name)
                    .font(Typography.sectionTitle()).tracking(n(0.4))
                    .lineLimit(1).truncationMode(.tail)
                if let badge, !showsUpgrade { PlanBadge(badge: badge, size: 14) }
                if showsUpgrade { upgradeButton.hidden() }
                Spacer(minLength: 0)
                SVIcon(asset: "V2ChevronDown", size: n(20))
                    .rotationEffect(.degrees(isOpen ? 180 : 0))
                    // Same curve as the avatar menu expansion: the arrow in the menu header rotates by expansion progress, so the two arrows have the same angle frame by frame.
                    .animation(OverlayMotion.disclosure(expanding: isOpen, reduceMotion: reduceMotion), value: isOpen)
                    // The arrow stays in place and is merely not shown: when the menu expands again it still rotates along the same curve, lining up with the arrow in the menu header.
                    .opacity(showsSpinner ? 0 : 0.4)
                    .overlay { if showsSpinner { SVBusyIndicator() } }
                    .accessibilityHidden(true)
            }
            .foregroundStyle(Theme.Colors.inkSecondaryStrong)
            .frame(height: n(27))
            .padding(.vertical, hitOutset)
            .contentShape(Rectangle())
        }
        .buttonStyle(.svText)
        .padding(.vertical, -hitOutset)
        .accessibilityLabel(AppCopy.accountMenu)
        .overlay(alignment: .leading) {
            if showsUpgrade {
                HStack(spacing: Theme.Spacing.md) {
                    LogoMark(size: n(26)).hidden()
                    Text(name).font(Typography.sectionTitle()).tracking(n(0.4))
                        .lineLimit(1).truncationMode(.tail).hidden()
                    upgradeButton
                    Spacer(minLength: 0)
                    SVIcon(asset: "V2ChevronDown", size: n(20)).hidden()
                }
                .accessibilityElement(children: .contain)
            }
        }
    }

    private var upgradeButton: some View {
        Button(action: onUpgrade) {
            Text(AppCopy.upgrade)
                .font(Typography.caption(.semibold))
                .fixedSize()
                .foregroundStyle(Theme.Colors.onAccent)
                .padding(.horizontal, Theme.Spacing.sm).frame(height: n(21))
                .background(Theme.Colors.accentFill, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
        }
        .buttonStyle(.svSurface(Theme.Layout.night(6)))
    }

    /// Click area at least 32pt tall: the amount extended above and below.
    private var hitOutset: CGFloat { max(0, (32 - n(27)) / 2) }

    private var showsSpinner: Bool { isBusy && !isOpen }
}

/// Plan tier badge: the number of slashes is the tier (Free has none).
struct PlanBadge: View {
    let badge: AccountDisplay.Badge
    var size: CGFloat = 14

    var body: some View {
        HStack(spacing: Theme.Layout.night(size * 0.43)) {
            if badge.slashCount > 0 {
                HStack(spacing: Theme.Layout.night(size / 7)) {
                    ForEach(0..<badge.slashCount, id: \.self) { _ in
                        Image("NightBrandSlashMetadata").renderingMode(.template).resizable()
                            .frame(width: Theme.Layout.night(size * 0.44), height: Theme.Layout.night(size * 0.79))
                    }
                }
                .foregroundStyle(Theme.Colors.logoAccent)
            }
            Text(badge.name)
                .font(Typography.spaceGrotesk(size: size, weight: .medium)).tracking(Theme.Layout.night(size * 0.02))
                .foregroundStyle(Theme.Colors.textMuted)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppCopy.planAccessibility(badge.name))
    }
}

/// Credits ring: 18pt, a track ring plus brand-color progress; when credits run out only a warning-color ring remains.
struct CreditsRing: View {
    let fraction: Double?
    var exhausted = false
    var track: Color = Theme.Colors.statusCardBorder

    var body: some View {
        ZStack {
            Circle().stroke(exhausted ? Theme.Colors.warning : track, lineWidth: Theme.Layout.night(2.2))
            if !exhausted, let fraction {
                Circle().trim(from: 0, to: max(0, min(1, fraction)))
                    .stroke(Theme.Colors.logoAccent, style: StrokeStyle(lineWidth: Theme.Layout.night(2.2), lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: Theme.Layout.night(15.8), height: Theme.Layout.night(15.8))
        .frame(width: Theme.Layout.night(18), height: Theme.Layout.night(18))
    }
}

/// Sidebar bottom row: credits ring on the left, updates (a dot when an update can run now) on the right. Both open
/// the same status panel. The bug button, left of updates, has its own action and leaves the other two where they are.
struct SidebarStatusRow: View {
    let account: AccountDisplay
    let updateBadge: UpdateBadgeKind?
    /// A firmware update installs only while the device is connected, so the dot follows the connection state; it is
    /// observed here, within this row.
    @ObservedObject var device: ScreenPresentationModel
    let onOpen: () -> Void
    /// Nil: no bug button.
    let onReportBug: (() -> Void)?

    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    private var updateIsActionable: Bool {
        UpdateEntryAttention.isActionable(badge: updateBadge,
                                          deviceConnected: device.connectionState.acceptsFirmwareUpdate)
    }

    private var updateLabel: String {
        if updateIsActionable { return AppCopy.updateAvailable }
        return updateBadge == nil ? AppCopy.noUpdates : AppCopy.updateNeedsDevice
    }

    var body: some View {
        HStack {
            iconButton(label: account.creditsLabel, action: onOpen) {
                // With credits unknown draw only the track, no progress: unreadable is not 0.
                CreditsRing(fraction: account.credits?.planFraction, exhausted: account.creditsOut != nil)
            }
            Spacer()
            HStack(spacing: 0) {
                if let onReportBug {
                    iconButton(label: AppCopy.problemReportTitle, action: onReportBug) {
                        SVIcon(asset: "V2Bug", size: n(17))
                    }
                }
                iconButton(label: updateLabel, action: onOpen) {
                    SVIcon(asset: "V2Download", size: n(17))
                        .overlay(alignment: .topTrailing) {
                            if updateIsActionable {
                                Circle().fill(Theme.Colors.accentFill)
                                    .frame(width: n(6), height: n(6)).offset(x: n(1), y: n(-1))
                            }
                        }
                }
            }
        }
        .padding(.leading, Theme.Spacing.xxs).padding(.trailing, Theme.Spacing.xs)
        .frame(height: n(28))
    }

    private func iconButton<Label: View>(label: String, action: @escaping () -> Void,
                                         @ViewBuilder content: () -> Label) -> some View {
        Button(action: action) {
            content()
                .frame(width: n(28), height: n(28))
                .foregroundStyle(Theme.Colors.inkSecondaryStrong)
                .contentShape(Rectangle())
        }
        .buttonStyle(.svSurface(Theme.Layout.night(7)))
        .accessibilityLabel(label).help(label)
    }
}

/// The card at the bottom left of the sidebar when credits run out. Credit notices go in this card, never in a
/// notification. A paid tier shows the reset time; with no tier to upgrade to (already the top tier) there is no
/// "Upgrade".
struct SidebarCreditsOutCard: View {
    let state: AccountDisplay.CreditsOut
    let onUpgrade: () -> Void
    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    private var title: String {
        if case .paid = state { return AppCopy.paidCreditsUsedUp }
        return AppCopy.trialCreditsUsedUp
    }

    private var detail: String {
        if case .paid(let resetsAt, _) = state { return AppCopy.resets(AppFormat.monthDayTime(resetsAt)) }
        return AppCopy.cloudAIPaused
    }

    private var showsUpgrade: Bool {
        if case .paid(_, let canUpgrade) = state { return canUpgrade }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text(title).font(Typography.control())
                    .foregroundStyle(Theme.Colors.textPrimary)
                Text(detail).font(Typography.caption())
                    .foregroundStyle(Theme.Colors.textMuted)
            }
            if showsUpgrade {
                Button(action: onUpgrade) {
                    Text(AppCopy.upgrade).font(Typography.control(.semibold))
                        .foregroundStyle(Theme.Colors.onAccent)
                        .frame(maxWidth: .infinity).frame(height: n(30))
                        .background(Theme.Colors.accentFill, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                }
                .buttonStyle(.svSurface(Theme.Layout.night(7)))
            }
        }
        .padding(Theme.Spacing.md)
        .background(Theme.Colors.statusCard, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(Theme.Colors.statusCardBorder, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// One plugin in the sidebar: the icon comes from the plugin bundle; the plugin sets the badge with
/// `sv.sidebar.setBadge`.
private struct PluginSidebarItem: View {
    let status: DevicePluginStatus
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.md) {
                PluginIcon(status: status, size: Theme.Layout.night(20))
                Text(status.manifest.page?.title ?? status.manifest.displayName)
                    .font(Typography.sectionTitle(.regular)).tracking(Theme.Layout.night(0.32))
                    .lineLimit(1)
                Spacer(minLength: Theme.Layout.night(4))
                if status.engineIssue != nil || status.process == .launchFailed {
                    Circle().fill(Theme.Colors.warning).frame(width: 6, height: 6)
                        .accessibilityLabel(AppCopy.pluginNeedsAttention)
                } else if let badge = status.badge {
                    // A numeric badge (pending count) uses the accent color; descriptive badges such as time use gray text (design spec Meeting "14:00").
                    Text(badge).font(Typography.caption()).monospacedDigit()
                        .foregroundStyle(Int(badge) != nil ? Theme.Colors.accentGreen : Theme.Colors.textMuted)
                }
            }
            .foregroundStyle(isSelected ? Theme.Colors.navSelectedText : Theme.Colors.inkSecondaryStrong)
            .padding(.horizontal, Theme.Spacing.xs).frame(height: Theme.Layout.night(30))
            .background(isSelected ? Theme.Colors.navSelectedPillFill : (isHovered ? Theme.Colors.hoverFill : .clear),
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .contentShape(Rectangle())
        }
        .buttonStyle(.svPress)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
