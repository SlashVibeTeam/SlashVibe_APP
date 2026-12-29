import Foundation
import SlashVibeDomain

actor StubAccountClient: AccountClient {
    var summaries: [Result<AccountSummary, AccountClientError>]
    var checkout: Result<AccountCheckoutStatus, AccountClientError> = .success(AccountCheckoutStatus(status: "complete"))
    var checkoutError: AccountClientError?
    private(set) var checkedSessions: [String] = []
    var invoicePages: [String?: AccountInvoicePage] = [:]
    private(set) var upgrades: [AccountCatalog.Price] = []
    private(set) var reservations: [String] = []
    private var giftConfirmation: Result<AccountSummary.GiftPurchase, AccountClientError> = .failure(.unavailable)
    private(set) var giftWrites: [String] = []
    private(set) var cardConfirmations: [String] = []
    private var invoiceRetries = 0
    var immediatePaymentRequests: Int { upgrades.count + cardConfirmations.count + invoiceRetries }
    var upgradeError: AccountClientError?
    var retried = AccountInvoiceRetry(invoices: [], publishableKey: nil)
    /// Reads of summary and catalog wait until their task is cancelled, as URLSession does for a closed screen.
    var readsHang = false
    private(set) var summaryCalls = 0
    private(set) var catalogCalls = 0
    private(set) var invoiceCursors: [String?] = []
    private var holdReply = false
    private var pending: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { pending != nil }

    func holdNextReply() { holdReply = true }
    func releaseReply() {
        pending?.resume()
        pending = nil
    }

    private func waitIfRequested() async {
        guard holdReply else { return }
        holdReply = false
        await withCheckedContinuation { pending = $0 }
    }

    init() {
        let free = AccountSummary(
            plan: .init(key: "free", name: "Free", source: "free"),
            credits: .init(total: 20, used: 1, planRemaining: 19, extraRemaining: 0, remaining: 19,
                           exhausted: false, periodStart: .distantPast, nextResetAt: .distantFuture),
            subscription: nil, entitlements: .init(features: [:], limits: [:]))
        summaries = [.success(free)]
    }

    init(summaries: [Result<AccountSummary, AccountClientError>]) {
        self.summaries = summaries
    }

    func fetchSummary() async throws -> AccountSummary {
        summaryCalls += 1
        if readsHang { try await Task.sleep(for: .seconds(60)) }
        let next = summaries.count > 1 ? summaries.removeFirst() : summaries[0]
        await waitIfRequested()
        return try next.get()
    }

    func fetchCatalog() async throws -> AccountCatalog {
        catalogCalls += 1
        if readsHang { try await Task.sleep(for: .seconds(60)) }
        await waitIfRequested()
        return AccountCatalog(plans: [])
    }

    func startCheckout(sku: String) async throws -> AccountCheckoutSession {
        throw checkoutError ?? AccountClientError.unavailable
    }

    func setGiftConfirmation(_ result: Result<AccountSummary.GiftPurchase, AccountClientError>) {
        giftConfirmation = result
    }
    func setCheckoutError(_ error: AccountClientError) { checkoutError = error }
    func setInvoicePages(_ pages: [String?: AccountInvoicePage]) { invoicePages = pages }
    func setUpgradeError(_ error: AccountClientError) { upgradeError = error }
    func setReadsHang(_ hang: Bool) { readsHang = hang }
    func setCheckout(_ result: Result<AccountCheckoutStatus, AccountClientError>) { checkout = result }
    func setRetried(_ retry: AccountInvoiceRetry) { retried = retry }

    func checkoutStatus(sessionId: String) async throws -> AccountCheckoutStatus {
        checkedSessions.append(sessionId)
        await waitIfRequested()
        return try checkout.get()
    }
    func cancelSubscription() async throws {}
    func resumeSubscription() async throws {}
    func upgradeSubscription(price: AccountCatalog.Price) async throws -> AccountUpgradeResult {
        upgrades.append(price)
        if let upgradeError { throw upgradeError }
        return .upgraded
    }
    func startGiftPurchase(sku: String) async throws -> AccountCardSetup {
        reservations.append(sku)
        return AccountCardSetup(setupIntentId: "seti_g", form: .init(clientSecret: "test", publishableKey: "test"))
    }

    func confirmGiftPurchase(setupIntentId: String) async throws -> AccountSummary.GiftPurchase {
        giftWrites.append(setupIntentId)
        return try giftConfirmation.get()
    }
    func cancelGiftPurchase() async throws { giftWrites.append("cancel") }
    func startCardSetup() async throws -> AccountCardSetup { throw AccountClientError.unavailable }
    func confirmCardSetup(setupIntentId: String) async throws -> AccountInvoiceRetry {
        cardConfirmations.append(setupIntentId)
        return retried
    }
    func retryOpenInvoices() async throws -> AccountInvoiceRetry {
        invoiceRetries += 1
        await waitIfRequested()
        return retried
    }
    func updateBillingAddress(_ address: AccountSummary.BillingAddress) async throws -> AccountSummary.BillingAddress {
        address
    }
    func fetchInvoices(startingAfter: String?) async throws -> AccountInvoicePage {
        invoiceCursors.append(startingAfter)
        let page = invoicePages[startingAfter] ?? AccountInvoicePage(items: [], hasMore: false)
        if startingAfter != nil { await waitIfRequested() }
        return page
    }
}
