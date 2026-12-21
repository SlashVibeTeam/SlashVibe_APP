import Combine
import Foundation
import Testing
import SlashVibeApplication
import SlashVibeDomain
@testable import SlashVibeApp

/// Counts summary reads; every other call is outside these tests and fails.
private actor SummaryCountingClient: AccountClient {
    private(set) var summaryCalls = 0

    func fetchSummary() async throws -> AccountSummary {
        summaryCalls += 1
        throw AccountClientError.unavailable
    }

    func fetchCatalog() async throws -> AccountCatalog { throw AccountClientError.unavailable }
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
    func fetchInvoices(startingAfter: String?) async throws -> AccountInvoicePage { throw AccountClientError.unavailable }
}

/// Source: docs/modules/Account/account-api.md, "Errors and refresh" ("When to refresh") and "Speech quota gate".
@MainActor
@Suite
struct AccountActivityBindingTests {
    @Test("voice refused by the quota gate rereads the account summary")
    func quotaRefusalRereadsSummary() async throws {
        let client = SummaryCountingClient()
        let refusals = PassthroughSubject<Void, Never>()
        let binding = AccountActivityBinding(
            account: AccountCoordinator(client: client), signedIn: true,
            signInChanges: Empty().eraseToAnyPublisher(), usageDidPersist: Empty().eraseToAnyPublisher(),
            quotaRefusals: refusals.eraseToAnyPublisher())
        try #require(await eventuallyHolds("signed in, the summary is read once") { await client.summaryCalls == 1 })

        refusals.send()
        await eventuallyHolds("the quota refusal reads the summary again") { await client.summaryCalls == 2 }
        withExtendedLifetime(binding) {}
    }
}
