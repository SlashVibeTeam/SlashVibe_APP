#if DEBUG
import Foundation
import SlashVibeDomain

/// Fake membership and quota client for UI previews, offline demos in Debug builds and UI tests; sends no requests.
/// Compiled into Debug builds only.
/// The preference `AppPreferenceKeys.AccountPreview` picks the state (plan, failed payment, quota used up, backend
/// unreachable).
/// Every paid action reports `unavailable`: a fake client cannot demonstrate a real charge.
struct PreviewAccountClient: AccountClient {
    private typealias Key = AppPreferenceKeys.AccountPreview

    nonisolated(unsafe) private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func fetchSummary() async throws -> AccountSummary {
        if defaults.bool(forKey: Key.unavailable) { throw AccountClientError.unavailable }
        let planKey = defaults.string(forKey: Key.plan) ?? "pro"
        let exhausted = defaults.bool(forKey: Key.creditsOut)
        let failed = defaults.string(forKey: Key.billing) == "failed"
        let now = Date()
        let periodStart = Calendar(identifier: .gregorian).date(byAdding: .day, value: -12, to: now) ?? now
        let nextReset = Calendar(identifier: .gregorian).date(byAdding: .month, value: 1, to: periodStart) ?? now
        let total = ["free": 200, "lite": 2_000, "pro": 5_000][planKey] ?? 200
        let used = exhausted ? total : total * 37 / 100
        let plan = Self.catalog.plan(key: planKey)
        let subscription: AccountSummary.Subscription? = planKey == "free" ? nil : AccountSummary.Subscription(
            status: failed ? "past_due" : "active", sku: "\(planKey)_monthly", interval: "month",
            cancelAtPeriodEnd: false, currentPeriodStart: periodStart, currentPeriodEnd: nextReset,
            upgradeOptions: planKey == "lite" ? ["pro_monthly"] : [],
            pendingUpgrade: false,
            paymentMethod: .known(AccountSummary.PaymentCard(brand: "visa", last4: "4242", expMonth: 8, expYear: 2028)))
        return AccountSummary(
            plan: AccountSummary.Plan(key: planKey, name: plan?.name ?? planKey,
                                      source: planKey == "free" ? "free" : "paid"),
            credits: AccountSummary.Credits(total: total, used: used, planRemaining: total - used, extraRemaining: 0,
                                            remaining: total - used, exhausted: exhausted,
                                            periodStart: periodStart, nextResetAt: nextReset),
            subscription: subscription,
            entitlements: AccountEntitlements(
                features: ["cloud_sync": planKey != "free", "work_brief": planKey != "free",
                           "pro_dictation_free": planKey == "pro", "oauth_usable": false],
                limits: ["mac_limit": planKey == "free" ? 1 : 3]))
    }

    func fetchCatalog() async throws -> AccountCatalog {
        if defaults.bool(forKey: Key.unavailable) { throw AccountClientError.unavailable }
        return Self.catalog
    }

    func startCheckout(sku: String) async throws -> AccountCheckoutSession { throw AccountClientError.unavailable }
    func checkoutStatus(sessionId: String) async throws -> AccountCheckoutStatus { throw AccountClientError.unavailable }
    func cancelSubscription() async throws { throw AccountClientError.unavailable }
    func resumeSubscription() async throws { throw AccountClientError.unavailable }
    func upgradeSubscription(price: AccountCatalog.Price) async throws -> AccountUpgradeResult { throw AccountClientError.unavailable }
    func startGiftPurchase(sku: String) async throws -> AccountCardSetup { throw AccountClientError.unavailable }
    func confirmGiftPurchase(setupIntentId: String) async throws -> AccountSummary.GiftPurchase { throw AccountClientError.unavailable }
    func cancelGiftPurchase() async throws { throw AccountClientError.unavailable }
    func startCardSetup() async throws -> AccountCardSetup { throw AccountClientError.unavailable }
    func confirmCardSetup(setupIntentId: String) async throws -> AccountInvoiceRetry {
        throw AccountClientError.unavailable
    }
    func retryOpenInvoices() async throws -> AccountInvoiceRetry { throw AccountClientError.unavailable }
    func updateBillingAddress(_ address: AccountSummary.BillingAddress) async throws -> AccountSummary.BillingAddress {
        throw AccountClientError.unavailable
    }

    func fetchInvoices(startingAfter: String?) async throws -> AccountInvoicePage {
        let now = Date()
        let items = (0..<3).map { index in
            AccountInvoice(id: "in_preview_\(index)", status: "paid",
                           billingReason: "subscription_cycle", currency: "usd", amountDue: 2_400, amountPaid: 2_400,
                           created: now.addingTimeInterval(-Double(index) * 30 * 86_400), invoicePdf: nil)
        }
        return AccountInvoicePage(items: startingAfter == nil ? items : [], hasMore: false)
    }

    // Catalog copy is English only (docs/modules/Account/account-api.md "Catalog"); a row uses one key across tiers.
    // l10n-exempt: the fake catalog mimics the backend's English configuration
    static let catalog = AccountCatalog(plans: [
        AccountCatalog.Plan(key: "free", name: "Free", badge: nil, highlights: [
            .init(text: "About 2 hours", included: true, key: "meeting"),
            .init(text: "Dictation uses credits", included: true),
            .init(text: "50 handoffs", included: true, key: "agent"),
            .init(text: "Cloud sync", included: false, key: "cloud_sync"),
            .init(text: "Work Brief", included: false, key: "work_brief"),
        ], prices: [], credits: 200),
        AccountCatalog.Plan(key: "lite", name: "Lite", badge: nil, highlights: [
            .init(text: "About 20 hours of meetings", included: true, key: "meeting"),
            .init(text: "Dictation uses credits", included: true),
            .init(text: "1,000 agent handoffs", included: true, key: "agent"),
            .init(text: "Cloud sync", included: true, key: "cloud_sync"),
            .init(text: "Work Brief", included: true, key: "work_brief"),
        ], prices: [
            .init(sku: "lite_monthly", interval: "month", currency: "usd", unitAmount: 1_000, compareAtAmount: nil),
            .init(sku: "lite_yearly", interval: "year", currency: "usd", unitAmount: 10_000, compareAtAmount: 12_000),
        ], credits: 2_000),
        AccountCatalog.Plan(key: "pro", name: "Pro", badge: "Recommended", highlights: [
            .init(text: "About 50 hours of meetings", included: true, key: "meeting"),
            .init(text: "Unlimited dictation*", included: true, key: "pro_dictation_free"),
            .init(text: "2,500 agent handoffs", included: true, key: "agent"),
            .init(text: "Cloud sync", included: true, key: "cloud_sync"),
            .init(text: "Work Brief", included: true, key: "work_brief"),
        ], prices: [
            .init(sku: "pro_monthly", interval: "month", currency: "usd", unitAmount: 2_400, compareAtAmount: nil),
            .init(sku: "pro_yearly", interval: "year", currency: "usd", unitAmount: 24_000, compareAtAmount: 28_800),
        ], credits: 5_000),
    ])
}
#endif
