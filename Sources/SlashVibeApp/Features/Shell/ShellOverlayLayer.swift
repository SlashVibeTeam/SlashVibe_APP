import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure
import SwiftUI

/// Top layer of the main window: avatar menu, status panel and dialogs. Popovers close on an outside click without
/// dimming; dialogs dim the window and close on Esc.
struct ShellOverlayLayer: View {
    @EnvironmentObject private var appServices: AppServices
    @ObservedObject var account: AccountStore
    @ObservedObject var router: ShellRouter
    let accountName: String
    let accountEmail: String?
    var credentialState = LocalCredentialState.present
    var signIn = BrowserSignInSnapshot()
    var signInActions = BrowserSignInActions()
    let onSettings: () -> Void
    let onHelp: () -> Void
    let onUpdate: (UpdateBadgeKind) -> Void
    @State private var signingOut = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch router.overlay {
            case .accountMenu:
                popoverScrim
                AccountMenuPopover(
                    name: accountName, email: accountEmail, badge: AccountDisplay(account.snapshot).badge,
                    onClose: router.dismiss, onSettings: onSettings,
                    onContact: { router.present(.contact) }, onHelp: onHelp,
                    onGettingStarted: { router.present(.rerunGuide) },
                    credentialState: credentialState, signIn: signIn, signInActions: signInActions,
                    onSignOut: { router.present(.signOut) })
                    // The menu header must overlap the sidebar account row pixel for pixel, so this row does not jump on expansion:
                    // the sidebar row's top-left is at (xxl + xs, 48), and the menu header is at (outer margin + overlay inner padding + xs, outer margin + overlay inner padding + xxs).
                    .padding(.leading, Theme.Spacing.xxl - AccountMenuPopover.surfacePadding)
                    .padding(.top, n(48) - AccountMenuPopover.surfacePadding - Theme.Spacing.xxs)
                    // Esc closes, consistent with the dropdown menu (the transparent hit layer cannot get keyboard focus, so onExitCommand does not fire).
                    .background(SVModalEscapeAnchor(onEscape: router.dismiss))
                    .transition(OverlayMotion.popover(from: .top, reduceMotion: reduceMotion))
            case .statusPanel:
                popoverScrim
                VStack {
                    Spacer()
                    StatusPanelPopover(
                        account: AccountDisplay(account.snapshot),
                        updateBadge: appServices.updateBadgeStore.badge,
                        appVersion: appServices.updateBadgeStore.softwareSummary.availableVersionText,
                        device: appServices.screenPresentation,
                        onUpdate: onUpdate, onOpenPlans: { router.present(.plans) }, onClose: router.dismiss)
                }
                // The panel's bottom status row must match the sidebar's to the pixel so it does not jump on expanding:
                // the sidebar row's bottom-left corner is at (xxl, xxl), the panel row's at (outer margin + row leading
                // inset, outer margin + row bottom inset).
                .padding(.leading, Theme.Spacing.xxl - StatusPanelPopover.rowLeadingInset)
                .padding(.bottom, Theme.Spacing.xxl - StatusPanelPopover.rowBottomInset)
                .background(SVModalEscapeAnchor(onEscape: router.dismiss))
                .transition(OverlayMotion.popover(from: .bottom, reduceMotion: reduceMotion))
            case .plans:
                PlansDialog(account: account, router: router, onClose: router.dismiss)
                    .transition(dialogTransition)
            case .upgradeConfirm(let sku):
                AccountUpgradePage(sku: sku, account: account, onBack: { router.present(.plans) },
                                   onVerify: { router.present(.paymentVerification($0)) },
                                   onFinished: finishPayment(from: .upgradeConfirm(sku: sku)))
                    .transition(.opacity)
            case .paymentPage(let request):
                AccountCheckoutPage(request: request, account: account,
                                    onBack: { request.returnsToPlans ? router.present(.plans) : router.dismiss() },
                                    onVerify: { router.present(.paymentVerification($0)) },
                                    onFinished: finishPayment(from: .paymentPage(request)))
                    .id(request.stripe.form.clientSecret.hashValue)
                    .transition(.opacity)
            case .paymentVerification(let request):
                AccountPaymentDialog(request: request, account: account, onClose: router.dismiss,
                                     onFinished: finishPayment(from: .paymentVerification(request)))
                    .id(request.form.clientSecret.hashValue)
                    .transition(dialogTransition)
            case .billingAddress:
                BillingAddressDialog(account: account, onClose: router.dismiss,
                                     onFinished: finishPayment(from: .billingAddress))
                    .transition(dialogTransition)
            case .contact:
                SVDialog(title: CreatorCopy.contactUs, onClose: router.dismiss) {
                    ContactLinksView(onOpen: router.dismiss)
                } footer: {
                    SVOverlayButton(title: CreatorCopy.close, action: router.dismiss)
                }
                .transition(dialogTransition)
            case .signOut:
                SVDialog(title: L10n.AppMain.hostFooterLogout, subtitle: CreatorCopy.signOutHint, onClose: router.dismiss) {
                    EmptyView()
                } footer: {
                    SVOverlayButton(title: CreatorCopy.cancel, action: router.dismiss)
                    SVOverlayButton(title: L10n.AppMain.hostFooterLogout, kind: .danger, isBusy: signingOut) {
                        signOut(appServices.credentials.logout)
                    }
                }
                .transition(dialogTransition)
            case .rerunGuide:
                SVDialog(title: CreatorCopy.rerun, subtitle: CreatorCopy.rerunConfirm, onClose: router.dismiss) {
                    EmptyView()
                } footer: {
                    SVOverlayButton(title: CreatorCopy.cancel, action: router.dismiss)
                    SVOverlayButton(title: CreatorCopy.rerun, kind: .primary) {
                        router.dismiss()
                        Task { await Task.yield(); appServices.onboarding.resetForRerun() }
                    }
                }
                .transition(dialogTransition)
            case nil:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // The transition of each overlay and dialog carries its own duration and easing (OverlayMotion); here route changes merely trigger the transition.
        .animation(reduceMotion ? nil : OverlayMotion.dialogIn, value: router.overlay)
    }

    private var dialogTransition: AnyTransition { OverlayMotion.dialog(reduceMotion: reduceMotion) }

    /// The transparent hit layer under overlays: a click outside closes, without dimming the page.
    private var popoverScrim: some View {
        Color.clear.contentShape(Rectangle())
            .onTapGesture { router.dismiss() }
    }

    /// The result of a payment page or dialog: closes it only while it is still the open overlay (the result may
    /// arrive after the user moved on), and posts the message as a notice either way.
    private func finishPayment(from origin: ShellRouter.Overlay) -> (String) -> Void {
        { message in
            if router.overlay == origin { router.dismiss() }
            appServices.notices.post(key: "account.payment.\(UUID().uuidString)", page: "",
                                     NoticeCenter.Content(level: .info, icon: .asset("V2Card"), sourceName: AppCopy.plan,
                                                          sourceKind: AppCopy.plan, title: message))
        }
    }

    /// `step` is the whole sign-out, or only the revocation when a retry has nothing else left to do.
    private func signOut(_ step: @escaping @MainActor () async throws -> Void) {
        guard !signingOut else { return }
        signingOut = true
        let origin = router.overlay
        Task {
            await Task.yield()
            do {
                try await step()
            } catch {
                let retry = appServices.credentials.signOutRetry(after: error)
                appServices.notices.postOperationFailure(
                    icon: .asset("V2Home"), source: L10n.AppMain.hostFooterLogout,
                    title: CreatorCopy.signOutFailed, detail: String(describing: (error as? SessionRevocationError)?.underlying ?? error),
                    actions: [NoticeCenter.Action(title: L10n.Notices.Action.retry, isPrimary: true) { signOut(retry) }])
            }
            signingOut = false
            // The user may have opened another overlay while a retry was out.
            if router.overlay == origin { router.dismiss() }
        }
    }
}
