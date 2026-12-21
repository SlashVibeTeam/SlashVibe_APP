import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

/// Full-window checkout page: amount breakdown in the left column (drawn by us), card form in the right column
/// (Stripe Elements, card payments only). A first purchase, a routine card change, and a card change that charges
/// the open bill after a failed payment all share this page; the skeleton is shared with the upgrade page
/// (`AccountPaymentPageLayout`).
/// Amounts come from the Stripe session and the backend; a figure that cannot be read shows "calculated from the
/// billing address" or "temporarily unavailable", never a default.
struct AccountCheckoutPage: View {
    let request: AccountPaymentPageRequest
    @ObservedObject var account: AccountCoordinator
    let onBack: () -> Void
    let onVerify: (AccountVerificationRequest) -> Void
    let onFinished: (String) -> Void

    @State private var phase = AccountPaymentPhase.loading
    @State private var totals: AccountStripeFormView.Totals?

    private typealias Row = AccountPaymentSummaryRow

    var body: some View {
        AccountPaymentPageLayout(backTitle: backTitle, onBack: onBack, headline: headline, bigValue: bigValue,
                                 bigSuffix: bigSuffix, rows: rows, phase: phase, finishingMessage: finishingMessage,
                                 backDisabled: phase == .finishing) {
            formColumn
        }
    }

    // MARK: - Right column

    private var formColumn: some View {
        let inset = AccountStripeFormView.Inset.paymentPage
        return ZStack(alignment: .topLeading) {
            AccountStripeFormView(mode: request.isCheckout ? .checkout : .setup, form: request.form, copy: formCopy,
                                  inset: inset, onEvent: handle)
                .opacity(phase == .loading ? 0 : 1)
            if phase == .loading {
                SVBusyIndicator().frame(width: inset.width).padding(.leading, inset.leading)
                    .padding(.top, inset.top + Theme.Layout.night(120))
            }
        }
        .disabled(phase.locksForm)
    }

    private var formCopy: AccountStripeFormView.Copy {
        switch request {
        case .checkout:
            AccountStripeFormView.Copy(title: AppCopy.checkoutFormTitle, addressTitle: AppCopy.billingAddress,
                                       submitLabel: AppCopy.checkoutSubmit, footnote: checkoutFootnote)
        case .gift:
            AccountStripeFormView.Copy(title: AppCopy.cardNewTitle, submitLabel: AppCopy.giftAuthorize,
                                       footnote: AppCopy.giftTerms)
        case .cardSetup(_, _, let recovering):
            AccountStripeFormView.Copy(
                title: AppCopy.cardNewTitle,
                submitLabel: recovering ? AppCopy.cardSaveAndPay : AppCopy.cardSave,
                footnote: recovering ? AppCopy.cardFootnoteRecover : AppCopy.cardFootnoteReplace)
        }
    }

    /// The terms name the billing interval only when the price is read; an unread price promises no interval.
    private var checkoutFootnote: String {
        switch checkoutPrice?.price.isYearly {
        case true?: AppCopy.checkoutFootnoteYearly
        case false?: AppCopy.checkoutFootnoteMonthly
        case nil: AppCopy.checkoutFootnoteNoInterval
        }
    }

    private func handle(_ event: AccountStripeFormView.Event) {
        guard !phase.locksForm else { return }
        switch event {
        case .ready:
            if phase == .loading { phase = .ready }
        case .totals(let next):
            totals = next
        case .error(let message):
            phase = .failed(AppCopy.paymentFormFailed(message))
        case .complete:
            phase = .finishing
            Task { phase = await finish() }
        }
    }

    /// After the form reports completion: check the result and wait for the backend to activate the plan, or move on
    /// to bank verification (docs/modules/Account/account-api.md, sections "Checkout and activation" and
    /// "Change card and failed renewals"). Returns `.finishing` once the page is closed and the user notified; a
    /// result the user must stay on the page to see returns the matching phase.
    private func finish() async -> AccountPaymentPhase {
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
                let purchase = try await account.confirmGiftPurchase(setupIntentId: setup.setupIntentId)
                guard purchase.status == .scheduled, purchase.sku == price.sku, purchase.startsAt == startsAt else {
                    return .pending(AppCopy.giftCheckBilling)
                }
                onFinished(AppCopy.giftScheduled(AppFormat.shortDateTime(purchase.startsAt)))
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

    // MARK: - Left column content

    /// While the result is being confirmed: a purchase waits for the plan to start, a card change for the card to
    /// save, a card change after a failed renewal for the re-charge to clear (the same wait the verification dialog
    /// names for a re-charge).
    private var finishingMessage: String {
        switch request {
        case .gift: AppCopy.giftConfirming
        case .checkout: AppCopy.paymentActivating
        case .cardSetup(_, _, let recovering): recovering ? AppCopy.paymentConfirming : AppCopy.cardSaving
        }
    }

    private var summary: AccountSummary? { account.snapshot.summary.value }

    private var checkoutPrice: (plan: AccountCatalog.Plan, price: AccountCatalog.Price)? {
        guard case .checkout(let sku, _, _) = request else { return nil }
        return account.snapshot.catalog.value?.price(sku: sku)
    }

    private var backTitle: String {
        request.returnsToPlans ? AppCopy.checkoutBackToPlans : AppCopy.checkoutBackToBilling
    }

    private var headline: String {
        switch request {
        case .gift(let name, _, _, _): AppCopy.reservePlan(name)
        case .checkout:
            AppCopy.checkoutSubscribeTo(checkoutPrice?.plan.name ?? AppCopy.planUnknown)
        case .cardSetup(_, _, let recovering):
            recovering ? AppCopy.cardRecoverTitle : AppCopy.cardChangeTitle
        }
    }

    private var bigValue: String {
        switch request {
        case .gift(_, let price, _, _):
            return AccountDisplay.listPrice(price)
        case .checkout:
            guard let price = checkoutPrice?.price else { return AppCopy.accountUnavailable }
            return AppFormat.money(price.unitAmount, currency: price.currency)
        case .cardSetup(_, _, true):
            // Which invoices the backend charges again is its rule and it sends no total, so the page names the plan
            // and shows no amount (account-api.md "Change card and failed renewals").
            return AccountDisplay.pausedPlanName(summary?.subscription, catalog: account.snapshot.catalog.value)
        case .cardSetup:
            return AccountDisplay.cardTitle(summary?.subscription)
        }
    }

    private var bigSuffix: String? {
        switch request {
        case .gift(_, let price, _, _):
            return price.isYearly ? AppCopy.checkoutPerYear : AppCopy.checkoutPerMonth
        case .checkout:
            guard let price = checkoutPrice?.price else { return nil }
            return price.isYearly ? AppCopy.checkoutPerYear : AppCopy.checkoutPerMonth
        case .cardSetup(_, _, true):
            return AppCopy.cardRecoverDue
        case .cardSetup:
            return AccountDisplay.cardExpiry(summary?.subscription)
        }
    }

    private var rows: [Row] {
        switch request {
        case .gift(_, let price, let startsAt, _):
            [
                Row(title: AppCopy.firstCharge, value: AppFormat.shortDateTime(startsAt)),
                Row(title: AppCopy.checkoutTax, value: AppCopy.checkoutTaxPending, muted: true),
                Row(title: AppCopy.cardNoChargeToday, value: AppFormat.money(0, currency: price.currency),
                    emphasized: true),
            ]
        case .checkout: checkoutRows
        case .cardSetup(_, _, let recovering): recovering ? recoverRows : replaceRows
        }
    }

    private var checkoutRows: [Row] {
        guard let (plan, price) = checkoutPrice else {
            return [Row(title: AppCopy.checkoutPlanMissing, value: "", muted: true)]
        }
        let currency = totals?.currency ?? price.currency
        let taxReady = totals?.taxReady == true
        let taxTitle = totals?.taxName.map { name in
            AppCopy.checkoutTaxNamed(totals?.taxPercentage.map { "\(name) \(AccountDisplay.percent($0))" } ?? name)
        } ?? AppCopy.checkoutTax
        return [
            // l10n-exempt: product name plus plan name
            Row(title: "SlashVibe \(plan.name)",
                detail: price.isYearly ? AppCopy.checkoutBilledYearly : AppCopy.checkoutBilledMonthly,
                value: AppFormat.money(totals?.subtotal ?? price.unitAmount, currency: currency)),
            Row(title: taxReady ? taxTitle : AppCopy.checkoutTax,
                value: taxReady ? (totals?.tax.map { AppFormat.money($0, currency: currency) } ?? AppCopy.accountUnavailable)
                    : AppCopy.checkoutTaxPending,
                muted: true),
            Row(title: AppCopy.checkoutDueToday,
                value: taxReady ? (totals?.total.map { AppFormat.money($0, currency: currency) } ?? AppCopy.accountUnavailable)
                    : AppCopy.checkoutTaxPending,
                emphasized: true),
        ]
    }

    private var replaceRows: [Row] {
        guard let subscription = summary?.subscription else { return [] }
        let price = subscription.sku.flatMap { account.snapshot.catalog.value?.price(sku: $0) }
        var rows = [Row(title: AppCopy.plan, value: AccountDisplay.planWithInterval(summary, price: price?.price))]
        if !subscription.cancelAtPeriodEnd {
            rows.append(Row(title: AppCopy.cardNextCharge(subscription.currentPeriodEnd.map { AppFormat.shortDate($0) }
                                                          ?? AppCopy.accountUnavailable),
                            value: price.map { AppCopy.pricePlusTax(AppFormat.money($0.price.unitAmount,
                                                                                    currency: $0.price.currency)) }
                                ?? AppCopy.accountUnavailable))
        }
        rows.append(Row(title: AppCopy.cardNoChargeToday,
                        value: price.map { AppFormat.money(0, currency: $0.price.currency) } ?? "",
                        emphasized: true))
        return rows
    }

    private var recoverRows: [Row] {
        [Row(title: AppCopy.cardCurrentCard(AccountDisplay.cardTitle(summary?.subscription)),
             value: AppCopy.cardChargeFailed, valueIsError: true),
         Row(title: AppCopy.cardRecoverOnSave, emphasized: true)]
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

    var form: AccountStripeForm {
        switch self {
        case .gift(_, _, _, let setup): setup.form
        case .checkout(_, _, let form), .cardSetup(_, let form, _): form
        }
    }

    var returnsToPlans: Bool {
        if case .cardSetup = self { return false }
        return true
    }

    var isCheckout: Bool {
        if case .checkout = self { return true }
        return false
    }
}
