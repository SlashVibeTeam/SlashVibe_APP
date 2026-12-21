import Foundation
import SlashVibeApplication
import SlashVibeDomain

/// Account display projection shared by the sidebar, status panel and settings page. When nothing can be read it
/// gives an "unknown" reason instead of passing off 0 or Free.
struct AccountDisplay: Equatable {
    struct Badge: Equatable {
        let name: String
        /// The number of slashes in the membership badge is the tier (design spec "membership tier badge"); an
        /// unknown plan draws no slashes.
        let slashCount: Int
    }

    let summary: AccountSummary?
    /// Why the summary is unavailable (loading / sign in to view / temporarily unavailable); nil once loaded.
    let unknownReason: String?

    init(_ snapshot: AccountCoordinator.Snapshot) {
        summary = snapshot.summary.value
        switch snapshot.summary {
        case .loaded: unknownReason = nil
        case .notLoaded, .loading: unknownReason = AppCopy.accountLoading
        case .failed(let error): unknownReason = Self.reason(error)
        }
    }

    static func reason(_ error: AccountClientError) -> String {
        switch error {
        case .notSignedIn: AppCopy.accountSignInToView
        case .offline: AppCopy.accountOffline
        case .malformedResponse: AppCopy.accountMalformed
        default: AppCopy.accountUnavailable
        }
    }

    /// When the backend gives no plan name, show "unknown plan" instead of building a name from the key.
    static func badge(for plan: AccountSummary.Plan) -> Badge {
        badge(name: plan.name ?? AppCopy.planUnknown, planKey: plan.key)
    }

    /// The badge for a plan key, wherever the plan comes from (summary or catalog).
    static func badge(name: String, planKey: String) -> Badge {
        Badge(name: name, slashCount: ["lite": 1, "pro": 2][planKey] ?? 0)
    }

    /// The explanation for a failed renewal charge: falling back to Free and keeping the tier through a gift period
    /// or support extension are worded differently.
    static func renewalFailureDetail(_ failure: AccountSummary.RenewalFailure) -> String {
        switch failure {
        case .backToFree:
            return AppCopy.paymentFailedHint
        case .coveredByPlan(let name, let source):
            let plan = name ?? AppCopy.planUnknown
            switch source {
            case "gift": return AppCopy.paymentFailedCoveredGift(plan)
            case "manual": return AppCopy.paymentFailedCoveredManual(plan)
            default: return AppCopy.paymentFailedCoveredOther(plan)
            }
        }
    }

    /// The payment card line, "Visa •••• 4242"; an unreadable card and no card are worded differently.
    static func cardTitle(_ subscription: AccountSummary.Subscription?) -> String {
        guard let subscription else { return AppCopy.accountUnavailable }
        switch subscription.paymentMethod {
        case .known(let card):
            // l10n-exempt: card brand and last-four format are not translated
            return "\(card.brand.capitalized) •••• \(card.last4)"
        case .none: return AppCopy.cardNoCardYet
        case .unknown: return AppCopy.paymentCardUnknown
        }
    }

    /// The card's expiry month ("Expires 08/28"); nil when no card can be read.
    static func cardExpiry(_ subscription: AccountSummary.Subscription?) -> String? {
        subscription?.paymentMethod.card.map { AppCopy.expires(String(format: "%02d/%02d", $0.expMonth, $0.expYear % 100)) }
    }

    static func listPrice(_ price: AccountCatalog.Price) -> String {
        [AppFormat.money(price.unitAmount, currency: price.currency), price.currency.uppercased()].joined(separator: " ")
    }

    /// Tax rate (a percentage from Stripe, such as 8.875).
    static func percent(_ value: Double) -> String {
        (value / 100).formatted(.percent.precision(.fractionLength(0...3)).locale(AppLocale.resolutionLocale))
    }

    /// "Pro · Monthly"; when the interval cannot be read, only the plan name.
    static func planWithInterval(_ summary: AccountSummary?, price: AccountCatalog.Price?) -> String {
        guard let summary else { return AppCopy.accountUnavailable }
        let name = summary.plan.name ?? AppCopy.planUnknown
        let interval = summary.subscription?.interval ?? price?.interval
        guard let interval else { return name }
        // l10n-exempt: joins two already localized strings with a middle dot
        return "\(name) · \(interval == "year" ? AppCopy.planIntervalYearly : AppCopy.planIntervalMonthly)"
    }

    /// Receipt description column: built from `billingReason` and `planKey` (account-api.md
    /// "Purchase inside the App", row "Invoice plan"), without exposing Stripe's raw English value.
    static func receiptDescription(_ invoice: AccountInvoice, catalog: AccountCatalog?) -> String {
        let plan = invoice.planKey.flatMap { key in catalog?.plan(key: key)?.name }
        switch invoice.billingReason {
        case "subscription_create": return plan.map(AppCopy.receiptFirst) ?? AppCopy.receiptFirstNoPlan
        case "subscription_cycle": return plan.map(AppCopy.receiptRenewal) ?? AppCopy.receiptRenewalNoPlan
        case "subscription_update": return plan.map(AppCopy.receiptUpgrade) ?? AppCopy.receiptUpgradeNoPlan
        default: return AppCopy.receiptOther
        }
    }

    /// Receipt status: nothing for paid; other statuses get localized wording, and an unknown status reads
    /// "status unknown".
    static func receiptStatus(_ invoice: AccountInvoice) -> String? {
        switch invoice.status {
        case "paid": nil
        case _ where invoice.isUnpaid: AppCopy.receiptUnpaid
        case "void": AppCopy.receiptVoid
        case "draft": AppCopy.receiptPending
        default: AppCopy.receiptStatusUnknown
        }
    }

    /// Receipt amount: the amount paid when paid, the amount due otherwise (both include tax).
    static func receiptAmount(_ invoice: AccountInvoice) -> Int {
        invoice.status == "paid" ? invoice.amountPaid : invoice.amountDue
    }

    /// Billing address on one line: "350 5th Ave, New York, NY 10118".
    static func addressLine(_ address: AccountSummary.BillingAddress) -> String {
        let cityLine = [address.state, address.postalCode].compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: " ")
        return [address.line1, address.line2, address.city, cityLine.isEmpty ? nil : cityLine]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: ", ")
    }

    /// The paid plan a failed renewal paused, named from the subscription's SKU: by then the summary's plan may be
    /// Free, or a gift or support tier (``AccountSummary/renewalFailure``).
    static func pausedPlanName(_ subscription: AccountSummary.Subscription?, catalog: AccountCatalog?) -> String {
        subscription?.sku.flatMap { catalog?.price(sku: $0)?.plan.name } ?? AppCopy.planUnknown
    }

    /// The hint line under the plan card on the billing page (renewal, expiry, gift period, paused after a failed
    /// charge).
    static func planHint(_ summary: AccountSummary, catalog: AccountCatalog?) -> String {
        if let purchase = summary.giftPurchase {
            let date = AppFormat.shortDateTime(purchase.startsAt)
            let status = switch purchase.status {
            case .scheduled: AppCopy.giftScheduled(date)
            case .unknown: AppCopy.giftUnknown(date)
            case .paymentPending: AppCopy.giftPending(date)
            }
            guard let offer = catalog?.price(sku: purchase.sku) else {
                return [purchase.sku, AppCopy.accountUnavailable, status].joined(separator: " · ")
            }
            let amount = listPrice(offer.price)
            let rate = offer.price.isYearly ? AppCopy.priceYearly(amount) : AppCopy.priceMonthly(amount)
            return [offer.plan.name, AppCopy.giftListPrice(rate), status].joined(separator: " · ")
        }
        guard let subscription = summary.subscription else {
            // Gift period / support extension: show the end time and that the plan then becomes Free
            // (account-api.md "Purchase inside the App", row "Plan end date"); when the backend gives no end
            // time, say it cannot be read rather than invent a default.
            switch summary.plan.source {
            case "gift":
                return summary.plan.expiresAt.map { AppCopy.planGiftEnds(AppFormat.shortDateTime($0)) }
                    ?? AppCopy.planGiftEndsUnknown
            case "manual":
                return summary.plan.expiresAt.map { AppCopy.planManualEnds(AppFormat.shortDateTime($0)) }
                    ?? AppCopy.planManualEndsUnknown
            case nil: return AppCopy.planSourceUnknown
            default: return AppCopy.resets(AppFormat.monthDayTime(summary.credits.nextResetAt))
            }
        }
        if subscription.paymentFailed {
            return AppCopy.planPausedUntilCharged(pausedPlanName(subscription, catalog: catalog))
        }
        guard let periodEnd = subscription.currentPeriodEnd else { return AppCopy.planPeriodEndUnknown }
        let end = AppFormat.shortDateTime(periodEnd)
        if subscription.cancelAtPeriodEnd { return AppCopy.planEndsOn(end) }
        guard let price = subscription.sku.flatMap({ catalog?.price(sku: $0)?.price }) else {
            return AppCopy.renewsOn(end)
        }
        let amount = AppFormat.money(price.unitAmount, currency: price.currency)
        return price.isYearly ? AppCopy.renewsYearly(amount, end) : AppCopy.renews(amount, end)
    }

    /// Months saved by paying yearly instead of monthly: shown only when every paid tier yields the same positive
    /// whole number; otherwise not shown.
    static func yearlyMonthsSaved(_ catalog: AccountCatalog) -> Int? {
        let saved = Set(catalog.plans.compactMap { plan -> Int? in
            guard let monthly = plan.monthly, let yearly = plan.yearly, monthly.unitAmount > 0,
                  monthly.currency == yearly.currency else { return nil }
            let difference = monthly.unitAmount * 12 - yearly.unitAmount
            guard difference > 0, difference % monthly.unitAmount == 0 else { return -1 }
            return difference / monthly.unitAmount
        })
        guard saved.count == 1, let months = saved.first, months > 0 else { return nil }
        return months
    }

    var credits: AccountSummary.Credits? { summary?.credits }

    var badge: Badge? { summary.map { Self.badge(for: $0.plan) } }

    /// Show Upgrade only when the plan is confirmed Free; hide it when unknown so a paying user is not misled.
    var showsUpgrade: Bool { summary?.plan.isFree == true && summary?.giftPurchase == nil }

    var freeDictation: Bool { summary?.entitlements.feature(.proDictationFree) == .known(true) }

    static func currentBenefits(_ summary: AccountSummary) -> String {
        let name = summary.plan.name ?? AppCopy.planUnknown
        let credits = AppCopy.currentAllowance(name, summary.credits.total.formatted())
        var values = [credits]
        if summary.entitlements.feature(.proDictationFree) == .known(true) {
            values.insert(AppCopy.entitlementDictationFree, at: 0)
        }
        return values.joined(separator: " · ")
    }

    static func currentValue(_ summary: AccountSummary, key: String) -> String {
        if let enabled = summary.entitlements.features[key] {
            return enabled ? AppCopy.entitlementOn : AppCopy.entitlementOff
        }
        if let limit = summary.entitlements.limits[key] {
            return key == AccountLimit.macLimit.rawValue ? AppCopy.entitlementMacLimitValue(limit) : limit.formatted()
        }
        return AppCopy.accountUnavailable
    }

    /// The sidebar card shown when the credits run out.
    enum CreditsOut: Equatable {
        /// The Free trial credits are used up.
        case trial
        /// A paid tier's credits for this period are used up; `canUpgrade` means the backend offered an SKU to
        /// upgrade to.
        case paid(resetsAt: Date, canUpgrade: Bool)
    }

    var creditsOut: CreditsOut? {
        guard let summary, !freeDictation, summary.credits.exhausted else { return nil }
        if summary.giftPurchase != nil {
            return .paid(resetsAt: summary.credits.nextResetAt, canUpgrade: false)
        }
        if summary.plan.isFree { return .trial }
        return .paid(resetsAt: summary.credits.nextResetAt,
                     canUpgrade: summary.subscription?.upgradeOptions.isEmpty == false)
    }

    var creditsLabel: String {
        guard let credits else { return unknownReason ?? AppCopy.accountUnavailable }
        var lines = [AppCopy.creditsLeft(credits.planRemaining, credits.total),
                     AppCopy.extraBalance(credits.extraRemaining.formatted())]
        if freeDictation { lines.insert(AppCopy.entitlementDictationFree, at: 0) }
        return lines.joined(separator: ", ")
    }
}

extension AppFormat {
    /// Backend prices (minor currency units) formatted in the interface language; whole amounts show no decimals.
    /// Uses the narrow currency symbol: US dollars show as "$" in the Chinese interface, not "US$".
    static func money(_ minorUnits: Int, currency: String) -> String {
        let amount = Decimal(minorUnits) / 100
        let whole = minorUnits % 100 == 0
        return amount.formatted(.currency(code: currency.uppercased())
            .presentation(.narrow)
            .precision(.fractionLength(whole ? 0 : 2))
            .locale(AppLocale.resolutionLocale))
    }
}
