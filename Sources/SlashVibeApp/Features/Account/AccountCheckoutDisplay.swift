import Foundation
import SlashVibeApplication
import SlashVibeDomain

/// Recompute for each render so prices, tax and localized copy follow the current inputs.
struct AccountCheckoutDisplay {
    private typealias Row = AccountPaymentSummaryRow

    let backTitle: String
    let headline: String
    let bigValue: String
    let bigSuffix: String?
    let rows: [AccountPaymentSummaryRow]
    let finishingMessage: String
    let formCopy: AccountStripeFormView.Copy

    init(_ request: AccountPaymentPageRequest, snapshot: AccountCoordinator.Snapshot,
         totals: AccountStripeFormView.Totals? = nil) {
        let catalog = snapshot.catalog.value
        let summary = snapshot.summary.value
        backTitle = request.returnsToPlans ? AppCopy.checkoutBackToPlans : AppCopy.checkoutBackToBilling

        switch request {
        case .checkout(let sku, _, _):
            let offer = catalog?.price(sku: sku)
            headline = AppCopy.checkoutSubscribeTo(offer?.plan.name ?? AppCopy.planUnknown)
            bigValue = offer.map { AppFormat.money($0.price.unitAmount, currency: $0.price.currency) }
                ?? AppCopy.accountUnavailable
            bigSuffix = offer.map { $0.price.isYearly ? AppCopy.checkoutPerYear : AppCopy.checkoutPerMonth }
            rows = Self.checkoutRows(offer, totals: totals)
            finishingMessage = AppCopy.paymentActivating
            let terms = switch offer?.price.isYearly {
            case true?: AppCopy.checkoutFootnoteYearly
            case false?: AppCopy.checkoutFootnoteMonthly
            case nil: AppCopy.checkoutFootnoteNoInterval
            }
            formCopy = .init(title: AppCopy.checkoutFormTitle, addressTitle: AppCopy.billingAddress,
                             submitLabel: AppCopy.checkoutSubmit, footnote: terms)
        case .gift(let name, let price, let startsAt, _):
            headline = AppCopy.reservePlan(name)
            bigValue = AccountDisplay.listPrice(price)
            bigSuffix = price.isYearly ? AppCopy.checkoutPerYear : AppCopy.checkoutPerMonth
            rows = [
                Row(title: AppCopy.firstCharge, value: AppFormat.shortDateTime(startsAt)),
                Row(title: AppCopy.checkoutTax, value: AppCopy.checkoutTaxPending, muted: true),
                Row(title: AppCopy.cardNoChargeToday, value: AppFormat.money(0, currency: price.currency),
                    emphasized: true),
            ]
            finishingMessage = AppCopy.giftConfirming
            formCopy = .init(title: AppCopy.cardNewTitle, submitLabel: AppCopy.giftAuthorize, footnote: AppCopy.giftTerms)
        case .cardSetup(_, _, false):
            headline = AppCopy.cardChangeTitle
            bigValue = AccountDisplay.cardTitle(summary?.subscription)
            bigSuffix = AccountDisplay.cardExpiry(summary?.subscription)
            rows = Self.replaceRows(summary, catalog: catalog)
            finishingMessage = AppCopy.cardSaving
            formCopy = .init(title: AppCopy.cardNewTitle, submitLabel: AppCopy.cardSave, footnote: AppCopy.cardFootnoteReplace)
        case .cardSetup(_, _, true):
            // The server chooses which invoices to retry and supplies no total.
            headline = AppCopy.cardRecoverTitle
            bigValue = AccountDisplay.pausedPlanName(summary?.subscription, catalog: catalog)
            bigSuffix = AppCopy.cardRecoverDue
            rows = [
                Row(title: AppCopy.cardCurrentCard(AccountDisplay.cardTitle(summary?.subscription)),
                    value: AppCopy.cardChargeFailed, valueIsError: true),
                Row(title: AppCopy.cardRecoverOnSave, emphasized: true),
            ]
            finishingMessage = AppCopy.paymentConfirming
            formCopy = .init(title: AppCopy.cardNewTitle, submitLabel: AppCopy.cardSaveAndPay,
                             footnote: AppCopy.cardFootnoteRecover)
        }
    }

    private static func checkoutRows(_ offer: (plan: AccountCatalog.Plan, price: AccountCatalog.Price)?,
                                     totals: AccountStripeFormView.Totals?) -> [Row] {
        guard let (plan, price) = offer else {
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
            // Stripe names a local tax and its rate even where it collects nothing, and the session does not say why.
            Row(title: taxReady && totals?.tax != 0 ? taxTitle : AppCopy.checkoutTax,
                value: taxReady ? (totals?.tax.map { AppFormat.money($0, currency: currency) } ?? AppCopy.accountUnavailable)
                    : AppCopy.checkoutTaxPending,
                muted: true),
            Row(title: AppCopy.checkoutDueToday,
                value: taxReady ? (totals?.total.map { AppFormat.money($0, currency: currency) } ?? AppCopy.accountUnavailable)
                    : AppCopy.checkoutTaxPending,
                emphasized: true),
        ]
    }

    private static func replaceRows(_ summary: AccountSummary?, catalog: AccountCatalog?) -> [Row] {
        guard let subscription = summary?.subscription else { return [] }
        let price = subscription.sku.flatMap { catalog?.price(sku: $0) }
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
}
