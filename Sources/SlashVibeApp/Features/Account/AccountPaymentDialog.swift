import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

/// Bank verification (3DS) the backend asked for after it tried to charge: a small dialog, never the full-window
/// page.
enum AccountVerificationRequest: Equatable {
    /// The bank requires verification for an upgrade.
    case upgrade(sku: String, form: AccountStripeForm)
    /// The bank requires verification for a re-charge (after a card change or a retry). `othersOutstanding`: the
    /// retry left other invoices unpaid (``AccountInvoiceRetryOutcome/verify(_:othersOutstanding:)``).
    case invoice(form: AccountStripeForm, othersOutstanding: Bool)

    var form: AccountStripeForm {
        switch self {
        case .upgrade(_, let form), .invoice(let form, _): form
        }
    }
}

/// Bank verification (3DS) dialog: the issuing bank hosts the verification page, so its style cannot be changed. Once
/// it completes, the coordinator confirms the result (docs/modules/Account/account-api.md, sections "Upgrade" and
/// "Change card and failed renewals"); the dialog cannot be closed until then, because the result is reported here.
struct AccountPaymentDialog: View {
    let request: AccountVerificationRequest
    let account: AccountStore
    let onClose: () -> Void
    let onFinished: (String) -> Void

    @State private var phase = AccountPaymentPhase.loading
    @Environment(\.nightCanvasSize) private var canvasSize

    var body: some View {
        SVDialog(title: AppCopy.paymentVerifyTitle, subtitle: AppCopy.paymentVerifySubtitle,
                 width: .points(nightScaled(560)), dismissOnScrim: false, footnote: footnote,
                 onClose: phase == .finishing ? nil : onClose) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                ZStack {
                    // Once the challenge has closed the page is blank, so the view folds away (it stays mounted, its
                    // script untouched) and the phase note below carries the waiting message alone.
                    AccountStripeFormView(mode: .action, form: request.form, onEvent: handle)
                        .frame(height: showsChallenge ? challengeHeight : 0)
                        .opacity(phase == .ready ? 1 : 0)
                    if phase == .loading {
                        VStack(spacing: Theme.Spacing.sm) {
                            SVBusyIndicator()
                            Text(AppCopy.accountLoading)
                                .font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                        }
                    }
                }
                AccountPaymentPhaseNote(phase: phase, onDark: false, finishingMessage: finishingMessage)
            }
        } footer: {
            SVOverlayButton(title: CreatorCopy.cancel, disabled: phase == .finishing, action: onClose)
        }
    }

    /// Stripe lays the bank's challenge over the whole web view and shrinks it to fit, so the view is tall enough for
    /// a full challenge page (about 400×420) without inner scrolling. In a short window it gives way to the dialog's
    /// title, footer and paddings and to the 24-point margin every dialog keeps from the window edge.
    private var challengeHeight: CGFloat {
        let full = nightScaled(520)
        guard canvasSize != .zero else { return full }
        return max(nightScaled(240), min(full, canvasSize.height - nightScaled(256)))
    }

    /// The bank's page can be on screen only until the form reports completion or an error.
    private var showsChallenge: Bool { phase == .loading || phase == .ready }

    /// While the result is being confirmed: an upgrade waits for the plan to switch, a re-charge for the bill to clear.
    private var finishingMessage: String {
        switch request {
        case .upgrade: AppCopy.paymentActivating
        case .invoice: AppCopy.paymentConfirming
        }
    }

    /// What happens after verification: an upgrade carries on upgrading, a re-charge carries on charging.
    private var footnote: String {
        switch request {
        case .upgrade: AppCopy.paymentVerifyFootnoteUpgrade
        case .invoice: AppCopy.paymentVerifyFootnoteCharge
        }
    }

    private func handle(_ event: AccountStripeFormView.Event) {
        phase.handle(event) {
            Task { phase = await finish() }
        }
    }

    /// Returns `.finishing` once the dialog is closed and the user notified; a result the user must stay to see
    /// returns the matching phase.
    private func finish() async -> AccountPaymentPhase {
        switch request {
        case .upgrade(let sku, _):
            guard await account.completeUpgrade(sku: sku) else { return .pending(AppCopy.paymentActivationDelayed) }
            onFinished(AppCopy.paymentSucceeded)
        case .invoice(_, let othersOutstanding):
            switch await account.settleRetriedInvoices(othersOutstanding: othersOutstanding) {
            case .paid: onFinished(AppCopy.paymentSucceeded)
            case .stillUnpaid: return .failed(AppCopy.paymentStillUnpaid)
            case .unknown: return .pending(AppCopy.paymentResultUnknown)
            }
        }
        return .finishing
    }
}

/// Progress of the payment page or verification dialog.
enum AccountPaymentPhase: Equatable {
    case loading, ready, finishing
    case failed(String)
    /// The payment may already be taken but its result is not final (activation delayed, or result unknown).
    case pending(String)

    /// Lock before scheduling confirmation. Late web events cannot reopen the form or change its totals.
    mutating func handle(_ event: AccountStripeFormView.Event,
                         onTotals: (AccountStripeFormView.Totals) -> Void = { _ in },
                         onComplete: () -> Void) {
        guard !locksForm else { return }
        switch event {
        case .ready:
            if self == .loading { self = .ready }
        case .error(let message):
            self = .failed(AppCopy.paymentFormFailed(message))
        case .totals(let totals):
            onTotals(totals)
        case .complete:
            self = .finishing
            onComplete()
        }
    }

    /// While finishing or pending the form takes no second payment.
    var locksForm: Bool {
        switch self {
        case .finishing, .pending: true
        case .loading, .ready, .failed: false
        }
    }
}

/// Progress note: failures in red, waiting for activation in yellow.
struct AccountPaymentPhaseNote: View {
    let phase: AccountPaymentPhase
    /// The checkout page's left column has a fixed dark background, so the text does not follow the appearance.
    let onDark: Bool
    /// What the page or dialog is waiting for once the payment is submitted; each caller names its own.
    let finishingMessage: String

    var body: some View {
        switch phase {
        case .failed(let message):
            Text(message).font(Typography.caption()).foregroundStyle(Theme.Colors.error)
                .fixedSize(horizontal: false, vertical: true)
        case .pending(let message):
            Text(message).font(Typography.caption()).foregroundStyle(Theme.Colors.warning)
                .fixedSize(horizontal: false, vertical: true)
        case .finishing:
            HStack(spacing: Theme.Spacing.sm) {
                SVBusyIndicator()
                Text(finishingMessage).font(Typography.caption())
                    .foregroundStyle(onDark ? Theme.Colors.checkoutSummaryMuted : Theme.Colors.textMuted)
            }
        default:
            EmptyView()
        }
    }
}

/// User-facing copy for a failed payment action (account-api.md "Errors and refresh").
enum AccountActionError {
    static func message(_ error: AccountClientError) -> String {
        switch error {
        case .notSignedIn: AppCopy.accountSignInToView
        case .unavailable: AppCopy.accountActionUnavailable
        case .offline: AppCopy.accountOffline
        case .paymentFormUnavailable: AppCopy.paymentNotConfigured
        case .malformedResponse: AppCopy.accountMalformed
        case .resultUnknown: AppCopy.paymentResultUnknown
        case .server(_, let code, let message):
            switch code {
            case "ALREADY_SUBSCRIBED": AppCopy.paymentAlreadySubscribed
            case "SKU_UNAVAILABLE", "SKU_NOT_FOUND", "UPGRADE_NOT_ALLOWED": AppCopy.paymentPlanChanged
            case "PRICE_CHANGED": AppCopy.priceChanged
            case "GIFT_RESERVATION_CONFLICT": AppCopy.giftConflict
            case "GIFT_SETUP_INCOMPLETE": AppCopy.giftIncomplete
            case "INVALID_REQUEST": AppCopy.paymentRequestRejected
            case "UPGRADE_PENDING": AppCopy.paymentUpgradePending
            case "SUBSCRIPTION_PAST_DUE": AppCopy.paymentPastDue
            case "NO_OPEN_INVOICE": AppCopy.paymentNothingToRetry
            default: AppCopy.paymentServerError(message)
            }
        case .requestFailed: AppCopy.paymentServerError(error.localizedDescription)
        }
    }
}
