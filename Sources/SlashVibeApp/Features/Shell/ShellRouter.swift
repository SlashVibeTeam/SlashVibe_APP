import SlashVibeDomain
import SwiftUI

/// The dialog / overlay of which only one is open at a time in the main window (design mock "Dialogs and overlays": only one dialog open at a time).
/// The sidebar, Settings page, and plugin page only send open actions, and `AppShellView` draws them uniformly at the top layer of the window.
@MainActor
final class ShellRouter: ObservableObject {
    enum Overlay: Equatable {
        case accountMenu
        case statusPanel
        case plans
        /// Full-window upgrade page (new price, credits, proration rule, the bound card); charges only on confirm.
        case upgradeConfirm(sku: String)
        /// Full-window checkout or card change, opened from the plans sheet or Settings.
        case paymentPage(AccountPaymentPageRequest)
        /// Bank verification dialog after an upgrade or a re-charge.
        case paymentVerification(AccountVerificationRequest)
        /// Edit the billing address.
        case billingAddress
        case contact
        case problemReport
        case signOut
        case rerunGuide
    }

    @Published private(set) var overlay: Overlay?
    private var accountMenuAfterReport = false

    func present(_ overlay: Overlay) {
        // Replacing the report with a browser sign-in result would discard the draft or cancel the upload.
        if overlay == .accountMenu {
            accountMenuAfterReport = self.overlay == .problemReport
            if accountMenuAfterReport { return }
        }
        self.overlay = overlay
    }

    func toggle(_ overlay: Overlay) {
        if self.overlay == overlay { dismiss() }
        else { present(overlay) }
    }

    func dismiss() {
        let next: Overlay? = accountMenuAfterReport ? .accountMenu : nil
        accountMenuAfterReport = false
        overlay = next
    }

    func applyMenuNavigation(
        _ menu: AppMenuNavigation, showPage: (NavItemID) -> Void, showSettings: (SettingsChapter) -> Void
    ) {
        // Keep the latest menu request in its owner until the user closes the report, including its receipt.
        guard overlay != .problemReport, let destination = menu.destination else { return }
        switch destination {
        case .page(let page):
            showPage(page)
        case .settings(let chapter):
            dismiss()
            showSettings(chapter)
        case .rerun:
            present(.rerunGuide)
        #if DEBUG
        case .preview, .diagnostics:
            return
        #endif
        }
        menu.destination = nil
    }

    /// What a "Report a bug" entry does. Nil in a build without problem reports, and an entry without an action is not
    /// drawn.
    func reportBugAction(_ makeModel: (@MainActor () -> ProblemReportModel)?) -> (() -> Void)? {
        guard makeModel != nil else { return nil }
        return { [weak self] in self?.present(.problemReport) }
    }
}

private struct ShellRouterKey: EnvironmentKey {
    static let defaultValue: ShellRouter? = nil
}

extension EnvironmentValues {
    /// Takes only a reference and does not subscribe to changes: the shell only sends open / close actions in callbacks and does not redraw as a whole when an overlay toggles.
    /// Views that need to refresh with overlay state subscribe separately with `@ObservedObject`.
    var shellRouter: ShellRouter? {
        get { self[ShellRouterKey.self] }
        set { self[ShellRouterKey.self] = newValue }
    }
}
