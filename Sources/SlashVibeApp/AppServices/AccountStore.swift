import Combine
import Foundation
import SlashVibeApplication
import SlashVibeDomain

/// The sidebar, Settings and payment dialogs share one projection. A command can
/// finish before the observation task runs, so publish the latest commit before
/// handing its result to a dialog that may read the plan or close immediately.
@MainActor
final class AccountStore: ObservableObject {
    @Published private(set) var snapshot: AccountCoordinator.Snapshot
    private let coordinator: AccountCoordinator
    private var observation: Task<Void, Never>?
    private var pendingReset: Task<Void, Never>?
    private var session = 0
    private(set) var signedIn: Bool

    init(coordinator: AccountCoordinator, signedIn: Bool) {
        self.coordinator = coordinator
        self.signedIn = signedIn
        snapshot = signedIn ? coordinator.snapshot : .signedOut
        if signedIn { observe() } else { resetCoordinator() }
    }

    deinit { observation?.cancel() }

    /// Hide the old identity synchronously. A fast sign-in must join all earlier
    /// resets before subscribing or sending any new request.
    func setSignedIn(_ active: Bool) {
        guard signedIn != active else { return }
        signedIn = active
        session += 1
        if active {
            observe()
        } else {
            observation?.cancel()
            observation = nil
            resetCoordinator()
            snapshot = .signedOut
        }
    }

    private func resetCoordinator() {
        pendingReset = Task { [previous = pendingReset, coordinator] in
            await previous?.value
            await coordinator.reset()
        }
    }

    private func observe() {
        observation = Task { [weak self, coordinator, pendingReset, session] in
            await pendingReset?.value
            guard !Task.isCancelled else { return }
            for await _ in coordinator.makeSnapshotStream() {
                guard let self, !Task.isCancelled, session == self.session else { return }
                publishLatest()
            }
        }
    }

    private func publishLatest() {
        let latest = coordinator.snapshot
        if latest != snapshot { snapshot = latest }
    }

    private func read<Value>(
        or fallback: Value, _ operation: (AccountCoordinator) async -> Value
    ) async -> Value {
        let session = session
        guard signedIn else { return fallback }
        await pendingReset?.value
        guard session == self.session, !Task.isCancelled else { return fallback }
        let result = await operation(coordinator)
        guard session == self.session else { return fallback }
        publishLatest()
        return result
    }

    /// An old request can return while the new account is already on screen.
    /// In particular its bank challenge must never be presented to that user.
    private func request<Value>(
        ifReplaced failure: AccountClientError = .notSignedIn,
        _ operation: (AccountCoordinator) async throws(AccountClientError) -> Value
    ) async throws(AccountClientError) -> Value {
        let session = session
        guard signedIn else { throw .notSignedIn }
        await pendingReset?.value
        guard session == self.session else { throw .notSignedIn }
        let result: Result<Value, AccountClientError>
        do { result = .success(try await operation(coordinator)) }
        catch { result = .failure(error) }
        guard session == self.session else { throw failure }
        publishLatest()
        return try result.get()
    }

    func refreshSummary() async { await read(or: ()) { await $0.refreshSummary() } }
    func refreshCatalog() async { await read(or: ()) { await $0.refreshCatalog() } }
    func refreshInvoices() async { await read(or: ()) { await $0.refreshInvoices() } }

    func loadMoreInvoices() async throws(AccountClientError) {
        try await request { owner throws(AccountClientError) in try await owner.loadMoreInvoices() }
    }

    func preparePurchase(planKey: String, sku: String, expected: AccountSummary.Purchase)
        async throws(AccountClientError) -> AccountCoordinator.PurchaseStep {
        try await request { owner throws(AccountClientError) in
            try await owner.preparePurchase(planKey: planKey, sku: sku, expected: expected)
        }
    }

    func completeCheckout(sessionId: String) async throws(AccountClientError) -> Bool {
        try await request(ifReplaced: .resultUnknown) { owner throws(AccountClientError) in
            try await owner.completeCheckout(sessionId: sessionId)
        }
    }

    func confirmGiftPurchase(setupIntentId: String, sku: String, startsAt: Date)
        async throws(AccountClientError) -> AccountCoordinator.GiftConfirmation {
        try await request(ifReplaced: .resultUnknown) { owner throws(AccountClientError) in
            try await owner.confirmGiftPurchase(setupIntentId: setupIntentId, sku: sku, startsAt: startsAt)
        }
    }

    func cancelGiftPurchase(_ purchase: AccountSummary.GiftPurchase) async throws(AccountClientError) -> Bool {
        try await request(ifReplaced: .resultUnknown) { owner throws(AccountClientError) in
            try await owner.cancelGiftPurchase(purchase)
        }
    }

    func cancelSubscription() async throws(AccountClientError) -> Bool {
        try await request { owner throws(AccountClientError) in try await owner.cancelSubscription() }
    }

    func resumeSubscription() async throws(AccountClientError) -> Bool {
        try await request { owner throws(AccountClientError) in try await owner.resumeSubscription() }
    }

    func upgradeSubscription(price: AccountCatalog.Price) async throws(AccountClientError) -> AccountUpgradeResult {
        try await request(ifReplaced: .resultUnknown) { owner throws(AccountClientError) in
            try await owner.upgradeSubscription(price: price)
        }
    }

    func completeUpgrade(sku: String) async -> Bool {
        await read(or: false) { await $0.completeUpgrade(sku: sku) }
    }

    func startCardSetup() async throws(AccountClientError) -> AccountCardSetup {
        try await request { owner throws(AccountClientError) in try await owner.startCardSetup() }
    }

    func confirmCardSetup(setupIntentId: String, fallbackKey: String?) async throws(AccountClientError)
        -> AccountInvoiceRetryOutcome {
        try await request(ifReplaced: .resultUnknown) { owner throws(AccountClientError) in
            try await owner.confirmCardSetup(setupIntentId: setupIntentId, fallbackKey: fallbackKey)
        }
    }

    func retryOpenInvoices() async throws(AccountClientError) -> AccountInvoiceRetryOutcome {
        try await request(ifReplaced: .resultUnknown) { owner throws(AccountClientError) in
            try await owner.retryOpenInvoices()
        }
    }

    func settleRetriedInvoices(othersOutstanding: Bool) async -> AccountInvoiceSettlement {
        await read(or: .unknown) { await $0.settleRetriedInvoices(othersOutstanding: othersOutstanding) }
    }

    func updateBillingAddress(_ address: AccountSummary.BillingAddress) async throws(AccountClientError) {
        try await request { owner throws(AccountClientError) in try await owner.updateBillingAddress(address) }
    }
}
