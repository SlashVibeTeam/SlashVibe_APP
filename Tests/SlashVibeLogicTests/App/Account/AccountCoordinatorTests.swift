import Foundation
import Testing
@testable import SlashVibeApplication
import SlashVibeDomain

private let upgradePrice = AccountCatalog.Price(sku: "pro_monthly", interval: "month", currency: "usd",
                                                unitAmount: 2_400, compareAtAmount: nil)

private actor StubAccountClient: AccountClient {
    var summaries: [Result<AccountSummary, AccountClientError>]
    var checkout: Result<AccountCheckoutStatus, AccountClientError> = .success(AccountCheckoutStatus(status: "complete"))
    var checkoutError: AccountClientError?
    var invoicePages: [String?: AccountInvoicePage] = [:]
    private(set) var upgrades: [AccountCatalog.Price] = []
    private(set) var reservations: [String] = []
    var upgradeError: AccountClientError?
    var retried = AccountInvoiceRetry(invoices: [], publishableKey: nil)
    /// Reads of summary and catalog wait until their task is cancelled, as URLSession does for a closed screen.
    var readsHang = false
    private(set) var summaryCalls = 0
    private(set) var catalogCalls = 0
    private(set) var invoiceCursors: [String?] = []

    init(summaries: [Result<AccountSummary, AccountClientError>]) {
        self.summaries = summaries
    }

    func fetchSummary() async throws -> AccountSummary {
        summaryCalls += 1
        if readsHang { try await Task.sleep(for: .seconds(60)) }
        let next = summaries.count > 1 ? summaries.removeFirst() : summaries[0]
        return try next.get()
    }

    func fetchCatalog() async throws -> AccountCatalog {
        catalogCalls += 1
        if readsHang { try await Task.sleep(for: .seconds(60)) }
        return AccountCatalog(plans: [])
    }

    func startCheckout(sku: String) async throws -> AccountCheckoutSession {
        throw checkoutError ?? AccountClientError.unavailable
    }

    func setCheckoutError(_ error: AccountClientError) { checkoutError = error }
    func setInvoicePages(_ pages: [String?: AccountInvoicePage]) { invoicePages = pages }
    func setUpgradeError(_ error: AccountClientError) { upgradeError = error }
    func setReadsHang(_ hang: Bool) { readsHang = hang }
    func setCheckout(_ result: Result<AccountCheckoutStatus, AccountClientError>) { checkout = result }
    func setRetried(_ retry: AccountInvoiceRetry) { retried = retry }

    func checkoutStatus(sessionId: String) async throws -> AccountCheckoutStatus { try checkout.get() }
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
    private(set) var giftWrites: [String] = []
    func confirmGiftPurchase(setupIntentId: String) async throws -> AccountSummary.GiftPurchase {
        giftWrites.append(setupIntentId)
        throw AccountClientError.server(status: 504, code: "ACCOUNT_RESULT_UNKNOWN", message: "timeout")
    }
    func cancelGiftPurchase() async throws { giftWrites.append("cancel") }
    func startCardSetup() async throws -> AccountCardSetup { throw AccountClientError.unavailable }
    func confirmCardSetup(setupIntentId: String) async throws -> AccountInvoiceRetry { retried }
    func retryOpenInvoices() async throws -> AccountInvoiceRetry { retried }
    func updateBillingAddress(_ address: AccountSummary.BillingAddress) async throws -> AccountSummary.BillingAddress {
        address
    }
    func fetchInvoices(startingAfter: String?) async throws -> AccountInvoicePage {
        invoiceCursors.append(startingAfter)
        return invoicePages[startingAfter] ?? AccountInvoicePage(items: [], hasMore: false)
    }
}

private func summary(plan: String, subscribed: Bool, status: String = "active",
                     cancelAtPeriodEnd: Bool = false) -> AccountSummary {
    let date = Date(timeIntervalSince1970: 1_767_312_000)
    return AccountSummary(
        plan: AccountSummary.Plan(key: plan, name: plan.capitalized, source: subscribed ? "paid" : "free"),
        credits: AccountSummary.Credits(total: 200, used: 20, planRemaining: 180, extraRemaining: 0,
                                        remaining: 180, exhausted: false,
                                        periodStart: date, nextResetAt: date),
        subscription: subscribed ? AccountSummary.Subscription(
            status: status, sku: "\(plan)_monthly", interval: "month", cancelAtPeriodEnd: cancelAtPeriodEnd,
            currentPeriodStart: date, currentPeriodEnd: date, upgradeOptions: [], pendingUpgrade: false,
            paymentMethod: .none) : nil,
        entitlements: AccountEntitlements(features: ["cloud_sync": subscribed], limits: ["mac_limit": 3]))
}

private func invoice(_ id: String, status: String = "paid") -> AccountInvoice {
    AccountInvoice(id: id, status: status, billingReason: nil, currency: "usd", amountDue: 1_000,
                   amountPaid: status == "paid" ? 1_000 : 0, created: Date(timeIntervalSince1970: 1_764_633_600),
                   invoicePdf: nil)
}

/// Behaviour follows docs/modules/Account/account-api.md, sections "Entitlements", "Checkout and activation",
/// "Change card and failed renewals", "Receipts and billing address", "Errors and refresh", and row "Payment action
/// timeout" of "Purchase inside the App".
@MainActor
@Suite("AccountCoordinator")
struct AccountCoordinatorTests {
    @Test("A manual Pro gift allows Pro and Lite reservations only after collecting a tax address")
    func giftAuthorization() async throws {
        let end = Date.distantFuture
        func gift(_ address: AccountSummary.BillingAddressState, source: String = "manual") -> AccountSummary {
            let base = summary(plan: "pro", subscribed: false)
            return AccountSummary(plan: .init(key: "pro", name: "Pro", source: source, expiresAt: end),
                                  credits: base.credits, subscription: nil, entitlements: base.entitlements,
                                  billingAddress: address)
        }
        let saved = gift(.known(.init(line1: nil, line2: nil, city: nil, state: nil, postalCode: nil, country: "FR")))
        let device = gift(.none, source: "gift")
        #expect(device.purchase(planKey: "pro", sku: "pro_yearly") == nil)
        #expect(device.purchase(planKey: "lite", sku: "lite_yearly") == .checkout)
        for key in ["pro", "lite"] {
            let sku = key + "_yearly"
            let client = StubAccountClient(summaries: [.success(gift(.none)), .success(saved), .success(device)])
            let coordinator = AccountCoordinator(client: client)
            let intent = try #require(saved.purchase(planKey: key, sku: sku))
            #expect(intent == .reserve(startsAt: end))
            let first = try await coordinator.preparePurchase(planKey: key, sku: sku, expected: intent)
            #expect(first == .billingAddress)
            #expect(await client.reservations.isEmpty)
            let second = try await coordinator.preparePurchase(planKey: key, sku: sku, expected: intent)
            guard case .reserve(_, let startsAt) = second else { Issue.record("Expected authorization"); return }
            #expect(startsAt == end)
            #expect(coordinator.snapshot.summary.value?.plan.key == "pro")
            let expired = try await coordinator.preparePurchase(planKey: key, sku: sku, expected: intent)
            #expect(expired == .changed)
            #expect(await client.reservations == [sku])
        }
    }

    @Test("An uncertain gift confirmation is reconciled once and cancelling keeps the original gift")
    func giftReconciliation() async throws {
        let end = Date.distantFuture
        let purchase = AccountSummary.GiftPurchase(sku: "lite_monthly", startsAt: end, status: .unknown)
        func gift(_ reservation: AccountSummary.GiftPurchase?) -> AccountSummary {
            let base = summary(plan: "pro", subscribed: false)
            return AccountSummary(plan: .init(key: "pro", name: "Pro", source: "manual", expiresAt: end),
                                  credits: base.credits, subscription: nil, entitlements: base.entitlements,
                                  giftPurchase: reservation)
        }
        let client = StubAccountClient(summaries: [.success(gift(purchase)), .success(gift(purchase)), .success(gift(nil))])
        let coordinator = AccountCoordinator(client: client)
        await #expect(throws: AccountClientError.resultUnknown) {
            try await coordinator.confirmGiftPurchase(setupIntentId: "seti_g")
        }
        #expect(coordinator.snapshot.summary.value == gift(purchase))
        #expect(try await coordinator.cancelGiftPurchase(purchase))
        #expect(coordinator.snapshot.summary.value == gift(nil))
        #expect(try await coordinator.cancelGiftPurchase(purchase) == false)
        #expect(await client.giftWrites == ["seti_g", "cancel"])
    }

    @Test("an unreachable backend drops the previous credits instead of showing the stale value")
    func failureReplacesStaleSummary() async {
        let client = StubAccountClient(summaries: [.success(summary(plan: "free", subscribed: false)),
                                                   .failure(.unavailable)])
        let coordinator = AccountCoordinator(client: client)
        await coordinator.refreshSummary()
        #expect(coordinator.snapshot.summary.value?.plan.key == "free")
        await coordinator.refreshSummary()
        #expect(coordinator.snapshot.summary == .failed(.unavailable))
        #expect(coordinator.snapshot.summary.value == nil)
    }

    @Test("a refresh cancelled because its screen closed keeps the summary and catalog already shown")
    func cancelledRefreshKeepsShownData() async throws {
        let client = StubAccountClient(summaries: [.success(summary(plan: "lite", subscribed: true))])
        let coordinator = AccountCoordinator(client: client)
        await coordinator.refreshSummary()
        await coordinator.refreshCatalog()
        await client.setReadsHang(true)
        let refresh = Task {
            async let summary: Void = coordinator.refreshSummary()
            async let catalog: Void = coordinator.refreshCatalog()
            _ = await (summary, catalog)
        }
        try #require(await eventuallyHolds("both reads are in flight") {
            let summaryCalls = await client.summaryCalls
            let catalogCalls = await client.catalogCalls
            return summaryCalls == 2 && catalogCalls == 2
        })
        refresh.cancel()
        await refresh.value
        #expect(coordinator.snapshot.summary.value?.plan.key == "lite")
        #expect(coordinator.snapshot.catalog == .loaded(AccountCatalog(plans: [])))
    }

    @Test("one refresh commits one snapshot (no flash back to loading when data is already shown)")
    func refreshCommitsOnce() async {
        let client = StubAccountClient(summaries: [.success(summary(plan: "lite", subscribed: true))])
        let coordinator = AccountCoordinator(client: client)
        await coordinator.refreshSummary()
        var publishes = 0
        let token = coordinator.objectWillChange.sink { publishes += 1 }
        await coordinator.refreshSummary()
        #expect(publishes == 0, "no publish when the data has not changed")
        token.cancel()
    }

    @Test("after payment, summary is polled until the webhook-granted paid subscription appears")
    func completeCheckoutPollsUntilActivated() async throws {
        let client = StubAccountClient(summaries: [.success(summary(plan: "free", subscribed: false)),
                                                   .success(summary(plan: "free", subscribed: false)),
                                                   .success(summary(plan: "lite", subscribed: true))])
        let coordinator = AccountCoordinator(client: client, activationPollInterval: .milliseconds(10),
                                             activationPollTimeout: .seconds(5))
        let activated = try await coordinator.completeCheckout(sessionId: "cs_test")
        #expect(activated)
        #expect(coordinator.snapshot.summary.value?.plan.key == "lite")
        #expect(await client.summaryCalls == 3)
    }

    @Test("still not activated at the timeout returns false instead of pretending success")
    func completeCheckoutTimesOut() async throws {
        let client = StubAccountClient(summaries: [.success(summary(plan: "free", subscribed: false))])
        let coordinator = AccountCoordinator(client: client, activationPollInterval: .milliseconds(10),
                                             activationPollTimeout: .milliseconds(50))
        #expect(try await coordinator.completeCheckout(sessionId: "cs_test") == false)
    }

    @Test("after the form completes, an unreadable or incomplete checkout is result unknown, neither failed nor paid",
          arguments: [Result<AccountCheckoutStatus, AccountClientError>.failure(
                          .server(status: 502, code: "HTTP_502", message: "HTTP 502")),
                      .success(AccountCheckoutStatus(status: "open"))])
    func unconfirmedCheckoutIsResultUnknown(checkout: Result<AccountCheckoutStatus, AccountClientError>) async {
        let client = StubAccountClient(summaries: [.success(summary(plan: "free", subscribed: false))])
        await client.setCheckout(checkout)
        let coordinator = AccountCoordinator(client: client, activationPollInterval: .milliseconds(10),
                                             activationPollTimeout: .milliseconds(50))
        await #expect(throws: AccountClientError.resultUnknown) {
            try await coordinator.completeCheckout(sessionId: "cs_test")
        }
        #expect(await client.summaryCalls == 1, "subscription is reread once, not polled for activation")
        #expect(await client.invoiceCursors == [nil])
    }

    @Test("an upgrade with no definite answer (5xx, or a 2xx body that cannot be read) is result unknown and rereads subscription and invoices, not failure",
          .bug(id: "account-write-3s-timeout", "500 after a ~3 s backend timeout on upgrade or card confirm; may already be charged"),
          arguments: [AccountClientError.server(status: 500, code: "HTTP_500", message: "HTTP 500"),
                      .malformedResponse("missing clientSecret")])
    func chargeWithoutAnswerIsResultUnknown(error: AccountClientError) async throws {
        let client = StubAccountClient(summaries: [.success(summary(plan: "lite", subscribed: true))])
        await client.setUpgradeError(error)
        let coordinator = AccountCoordinator(client: client)
        await #expect(throws: AccountClientError.resultUnknown) {
            try await coordinator.upgradeSubscription(price: upgradePrice)
        }
        #expect(await client.summaryCalls == 1)
        #expect(await client.invoiceCursors == [nil])
        #expect(coordinator.snapshot.summary.value?.plan.key == "lite")
    }

    @Test("An unavailable checkout or upgrade only reads the pre-purchase summary")
    func unavailableStaysDefiniteWithoutReload() async throws {
        let client = StubAccountClient(summaries: [.success(summary(plan: "free", subscribed: false))])
        await client.setUpgradeError(.unavailable)
        let coordinator = AccountCoordinator(client: client)
        await #expect(throws: AccountClientError.unavailable) { try await coordinator.preparePurchase(planKey: "lite", sku: "lite_monthly", expected: .checkout) }
        await #expect(throws: AccountClientError.unavailable) {
            try await coordinator.upgradeSubscription(price: upgradePrice)
        }
        #expect(await client.summaryCalls == 1)
        #expect(await client.invoiceCursors.isEmpty)
    }

    @Test("after cancelling or resuming, the summary is reread until it shows the change; when the wait runs out the coordinator says it is not shown yet",
          arguments: [(true, [false, true], true), (true, [false], false),
                      (false, [true, false], true), (false, [true], false)])
    func renewalChangeWaitsForTheSummary(cancel: Bool, cancelFlags: [Bool], shown: Bool) async throws {
        let client = StubAccountClient(summaries: cancelFlags.map {
            .success(summary(plan: "lite", subscribed: true, cancelAtPeriodEnd: $0))
        })
        let coordinator = AccountCoordinator(client: client, activationPollInterval: .milliseconds(10),
                                             activationPollTimeout: .milliseconds(300))
        let changeShown = cancel ? try await coordinator.cancelSubscription()
                                 : try await coordinator.resumeSubscription()
        #expect(changeShown == shown)
        #expect(coordinator.snapshot.summary.value?.subscription?.cancelAtPeriodEnd == (cancel == shown))
    }

    @Test("after a re-charge reports paid, directly or once the bank verifies it, paid only once the summary leaves past due, unknown when the wait runs out or the summary cannot be read, still unpaid only when another invoice is known unpaid; the receipts are not consulted",
          arguments: [
              (["past_due", "active"], false, AccountInvoiceSettlement.paid),
              (["past_due"], false, .unknown),
              (["past_due", "unreadable"], false, .unknown),
              (["active"], true, .stillUnpaid),
          ])
    func retriedInvoiceSettlement(statuses: [String], othersOutstanding: Bool,
                                  expected: AccountInvoiceSettlement) async {
        let client = StubAccountClient(summaries: statuses.map {
            $0 == "unreadable" ? .failure(.unavailable) : .success(summary(plan: "lite", subscribed: true, status: $0))
        })
        // An open invoice of an old subscription stays in the receipts and must not decide the result.
        await client.setInvoicePages([nil: AccountInvoicePage(items: [invoice("in_old", status: "open")],
                                                              hasMore: false)])
        let coordinator = AccountCoordinator(client: client, activationPollInterval: .milliseconds(10),
                                             activationPollTimeout: .milliseconds(300))
        #expect(await coordinator.settleRetriedInvoices(othersOutstanding: othersOutstanding) == expected)
    }

    @Test("a card change or Retry that the backend reports paid is paid only once the summary drops the failed renewal, so Billing never shows the success next to the red notice; unknown when the wait runs out",
          .bug(id: "paid-recharge-kept-failure-card",
               "After \"Save and pay\" Billing showed \"Payment complete\" while the red renewal-failed notice stayed until the page was reopened"),
          arguments: [
              (true, ["past_due", "active"], AccountInvoiceRetryOutcome.paid),
              (false, ["past_due", "active"], .paid),
              (false, ["past_due"], .unknown),
          ])
    func paidRechargeWaitsForSummary(cardChange: Bool, statuses: [String],
                                     expected: AccountInvoiceRetryOutcome) async throws {
        let client = StubAccountClient(summaries: statuses.map {
            .success(summary(plan: "lite", subscribed: true, status: $0))
        })
        await client.setRetried(AccountInvoiceRetry(
            invoices: [AccountRetriedInvoice(status: .paid, amountDue: 1_000, currency: "usd")], publishableKey: nil))
        let coordinator = AccountCoordinator(client: client, activationPollInterval: .milliseconds(10),
                                             activationPollTimeout: .milliseconds(300))
        let outcome = cardChange
            ? try await coordinator.confirmCardSetup(setupIntentId: "seti_1", fallbackKey: "pk_test")
            : try await coordinator.retryOpenInvoices()
        #expect(outcome == expected)
        #expect((coordinator.snapshot.summary.value?.renewalFailure == nil) == (expected == .paid))
    }

    @Test("signing out clears all data of the previous account")
    func resetClearsEverything() async {
        let client = StubAccountClient(summaries: [.success(summary(plan: "pro", subscribed: true))])
        let coordinator = AccountCoordinator(client: client)
        await coordinator.refreshSummary()
        coordinator.reset()
        #expect(coordinator.snapshot.summary == .failed(.notSignedIn))
        #expect(coordinator.snapshot.catalog == .notLoaded)
        #expect(coordinator.snapshot.invoices == .notLoaded)
    }

    @Test("load more pages by the previous page's last invoice; hasMore follows the last page")
    func loadMoreInvoicesAppends() async throws {
        let client = StubAccountClient(summaries: [.success(summary(plan: "lite", subscribed: true))])
        await client.setInvoicePages([
            nil: AccountInvoicePage(items: [invoice("in_2"), invoice("in_1")], hasMore: true),
            "in_1": AccountInvoicePage(items: [invoice("in_0")], hasMore: false),
        ])
        let coordinator = AccountCoordinator(client: client)
        await coordinator.refreshInvoices()
        try await coordinator.loadMoreInvoices()
        let page = try #require(coordinator.snapshot.invoices.value)
        #expect(page.items.map(\.id) == ["in_2", "in_1", "in_0"])
        #expect(page.hasMore == false)
        try await coordinator.loadMoreInvoices()
        #expect(await client.invoiceCursors == [nil, "in_1"], "no request once there is no next page")
    }

    @Test("Changed prices and unavailable SKUs refresh the offer and wait for another user action",
          arguments: ["PRICE_CHANGED", "SKU_UNAVAILABLE"])
    func staleStateErrorRefreshesSummaryAndCatalog(code: String) async {
        let upgrade = code == "PRICE_CHANGED"
        let client = StubAccountClient(summaries: [.success(summary(plan: upgrade ? "lite" : "free", subscribed: upgrade))])
        let changed = AccountClientError.server(status: 409, code: code, message: "changed")
        let coordinator = AccountCoordinator(client: client)
        if upgrade {
            await client.setUpgradeError(changed)
            await #expect(throws: changed) { try await coordinator.upgradeSubscription(price: upgradePrice) }
            #expect(await client.upgrades == [upgradePrice])
        } else {
            await client.setCheckoutError(changed)
            await #expect(throws: changed) {
                try await coordinator.preparePurchase(planKey: "lite", sku: "lite_monthly", expected: .checkout)
            }
        }
        #expect(await client.summaryCalls == (upgrade ? 1 : 2))
        #expect(await client.catalogCalls == 1)
    }

    @Test("an unread summary or a missing key gives unknown entitlements, not off or 0")
    func entitlementQueriesKeepUnknownDistinct() async {
        let client = StubAccountClient(summaries: [.success(summary(plan: "lite", subscribed: true)),
                                                   .failure(.unavailable)])
        let coordinator = AccountCoordinator(client: client)
        #expect(coordinator.snapshot.feature(.cloudSync) == .unknown)
        await coordinator.refreshSummary()
        #expect(coordinator.snapshot.feature(.cloudSync) == .known(true))
        #expect(coordinator.snapshot.feature(.workBrief) == .unknown, "a key the backend did not send is unknown")
        #expect(coordinator.snapshot.limit(.macLimit) == .known(3))
        await coordinator.refreshSummary()
        #expect(coordinator.snapshot.feature(.cloudSync) == .unknown)
        #expect(coordinator.snapshot.limit(.macLimit) == .unknown)
    }
}
