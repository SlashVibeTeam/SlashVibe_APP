import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

/// The request stays fixed while the catalog, account and Stripe totals can change.
struct AccountCheckoutPage: View {
    let request: AccountPaymentPageRequest
    @ObservedObject var account: AccountStore
    let onBack: () -> Void
    let onVerify: (AccountVerificationRequest) -> Void
    let onFinished: (String) -> Void

    @State private var phase = AccountPaymentPhase.loading
    @State private var totals: AccountStripeFormView.Totals?

    var body: some View {
        let display = AccountCheckoutDisplay(request, snapshot: account.snapshot, totals: totals)
        AccountPaymentPageLayout(backTitle: display.backTitle, onBack: onBack, headline: display.headline,
                                 bigValue: display.bigValue, bigSuffix: display.bigSuffix, rows: display.rows,
                                 phase: phase, finishingMessage: display.finishingMessage,
                                 backDisabled: phase == .finishing) {
            formColumn(display)
        }
    }

    // MARK: - Right column

    private func formColumn(_ display: AccountCheckoutDisplay) -> some View {
        let inset = AccountStripeFormView.Inset.paymentPage
        let stripe = request.stripe
        return ZStack(alignment: .topLeading) {
            AccountStripeFormView(mode: stripe.mode, form: stripe.form, copy: display.formCopy,
                                  inset: inset, onEvent: handle)
                .opacity(phase == .loading ? 0 : 1)
            if phase == .loading {
                SVBusyIndicator().frame(width: inset.width).padding(.leading, inset.leading)
                    .padding(.top, inset.top + Theme.Layout.night(120))
            }
        }
        .disabled(phase.locksForm)
    }

    private func handle(_ event: AccountStripeFormView.Event) {
        phase.handle(event, onTotals: { totals = $0 }) {
            Task { phase = await finish() }
        }
    }

    /// After the form reports completion: check the result and wait for the backend to activate the plan, or move on
    /// to bank verification (docs/modules/Account/account-api.md, sections "Checkout and activation" and
    /// "Change card and failed renewals"). Returns `.finishing` once the page is closed and the user notified; a
    /// result the user must stay on the page to see returns the matching phase.
    func finish() async -> AccountPaymentPhase {
        do throws(AccountClientError) {
            switch request {
            case .checkout(_, let sessionId, _):
                let activated: Bool
                do {
                    activated = try await account.completeCheckout(sessionId: sessionId)
                } catch AccountClientError.resultUnknown {
                    return .pending(AppCopy.paymentResultUnknown)
                }
                guard activated else { return .pending(AppCopy.paymentActivationDelayed) }
                onFinished(AppCopy.paymentSucceeded)
            case .gift(_, let price, let startsAt, let setup):
                let confirmation = try await account.confirmGiftPurchase(
                    setupIntentId: setup.setupIntentId, sku: price.sku, startsAt: startsAt)
                switch confirmation {
                case .scheduled: onFinished(AppCopy.giftScheduled(AppFormat.shortDateTime(startsAt)))
                case .unconfirmed: return .pending(AppCopy.giftCheckBilling)
                }
            case .cardSetup(let setupIntentId, let form, _):
                let outcome: AccountInvoiceRetryOutcome
                do {
                    outcome = try await account.confirmCardSetup(setupIntentId: setupIntentId,
                                                                 fallbackKey: form.publishableKey)
                } catch AccountClientError.resultUnknown {
                    return .pending(AppCopy.paymentResultUnknown)
                }
                switch outcome {
                case .verify(let next, let othersOutstanding):
                    onVerify(.invoice(form: next, othersOutstanding: othersOutstanding))
                case .declined: onFinished(AppCopy.paymentCardUpdatedRetryFailed)
                case .unknown: return .pending(AppCopy.paymentCardUpdatedResultUnknown)
                case .verificationUnavailable: return .failed(AppCopy.paymentNotConfigured)
                case .nothingToRetry: onFinished(AppCopy.paymentCardUpdated)
                case .paid: onFinished(AppCopy.paymentSucceeded)
                }
            }
            return .finishing
        } catch {
            if case .gift = request {
                return .pending(error == .resultUnknown ? AppCopy.giftCheckBilling : AccountActionError.message(error))
            }
            return .failed(AccountActionError.message(error))
        }
    }
}

/// The originating request determines which endpoint receives Stripe’s completion.
enum AccountPaymentPageRequest: Equatable {
    /// First purchase (Checkout Elements).
    case checkout(sku: String, sessionId: String, form: AccountStripeForm)
    case gift(name: String, price: AccountCatalog.Price, startsAt: Date, setup: AccountCardSetup)
    /// Card change. `recovering` is a card change after a failed charge; once it is saved the backend charges again
    /// right away.
    case cardSetup(setupIntentId: String, form: AccountStripeForm, recovering: Bool)

    var stripe: (mode: AccountStripeFormView.Mode, form: AccountStripeForm) {
        switch self {
        case .checkout(_, _, let form): (.checkout, form)
        case .gift(_, _, _, let setup): (.setup, setup.form)
        case .cardSetup(_, let form, _): (.setup, form)
        }
    }

    var returnsToPlans: Bool {
        switch self {
        case .checkout, .gift: true
        case .cardSetup: false
        }
    }
}
