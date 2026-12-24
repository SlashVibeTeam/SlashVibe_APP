import Foundation
import SlashVibeDomain

/// Runtime source of truth for the account: period credits, plan, subscription overview and the paid catalog. The
/// UI reads only ``snapshot`` and runs paid actions through the commands here; after a successful action the
/// summary is fetched again, so credits and plan always come from the backend.
public actor AccountCoordinator {
    /// Read state of one piece of remote data. A failure keeps no old value; "cannot read" never poses as a number.
    public enum Load<Value: Equatable & Sendable>: Equatable, Sendable {
        case notLoaded
        case loading
        case loaded(Value)
        case failed(AccountClientError)

        public var value: Value? {
            if case .loaded(let value) = self { return value }
            return nil
        }

        public var error: AccountClientError? {
            if case .failed(let error) = self { return error }
            return nil
        }
    }

    public struct Snapshot: Equatable, Sendable {
        public var summary: Load<AccountSummary> = .notLoaded
        public var catalog: Load<AccountCatalog> = .notLoaded
        /// Loaded invoices (possibly several pages joined); `hasMore` follows the last page.
        public var invoices: Load<AccountInvoicePage> = .notLoaded

        public init() {}

        public static var signedOut: Self {
            var snapshot = Self()
            snapshot.summary = .failed(.notSignedIn)
            return snapshot
        }

        /// Whether a feature is available: gating reads only this, never infers from the plan name. An unread
        /// summary gives `unknown`, not "no".
        public func feature(_ feature: AccountFeature) -> AccountEntitlement<Bool> {
            summary.value?.entitlements.feature(feature) ?? .unknown
        }

        /// A limit: `unknown` when the summary cannot be read, never 0.
        public func limit(_ limit: AccountLimit) -> AccountEntitlement<Int> {
            summary.value?.entitlements.limit(limit) ?? .unknown
        }
    }

    // The actor is the only writer. A command's caller may need the committed value
    // before the next redraw, even when its stream consumer has not run yet.
    private nonisolated let snapshots = EndpointStreamFanout<Snapshot>(retainsLatest: true)

    public nonisolated var snapshot: Snapshot {
        guard let latest = snapshots.retainedValue else { preconditionFailure("Missing initial account snapshot") }
        return latest
    }

    public nonisolated func makeSnapshotStream() -> AsyncStream<Snapshot> {
        snapshots.subscribe(.bufferingNewest(1))
    }

    private let client: any AccountClient
    private let activationPollInterval: Duration
    private let activationPollTimeout: Duration
    // A payment can span several summary refreshes, but never a sign-out.
    private var accountGeneration = 0
    private var summaryGeneration = 0
    private var catalogGeneration = 0
    private var invoicesGeneration = 0

    public init(client: any AccountClient, activationPollInterval: Duration = .seconds(2),
                activationPollTimeout: Duration = .seconds(30)) {
        self.client = client
        self.activationPollInterval = activationPollInterval
        self.activationPollTimeout = activationPollTimeout
        snapshots.yield(Snapshot())
    }

    /// Fetches the summary; existing data stays on screen during the refresh and the result is committed once.
    public func refreshSummary() async {
        _ = await reloadSummary()
    }

    private func reloadSummary() async -> AccountSummary? {
        summaryGeneration += 1
        let generation = summaryGeneration
        guard let result = await reload(\.summary, isCurrent: { generation == self.summaryGeneration },
                                        { try await self.client.fetchSummary() }) else { return nil }
        let signedOut = result.error == .notSignedIn
        if signedOut { invoicesGeneration += 1 }
        commit {
            $0.summary = result
            if signedOut { $0.invoices = .notLoaded }
        }
        return result.value
    }

    public func refreshCatalog() async {
        catalogGeneration += 1
        let generation = catalogGeneration
        guard let result = await reload(\.catalog, isCurrent: { generation == self.catalogGeneration },
                                        { try await self.client.fetchCatalog() }) else { return }
        commit { $0.catalog = result }
    }

    /// Refetches the first page and drops any later pages already loaded.
    public func refreshInvoices() async {
        invoicesGeneration += 1
        let generation = invoicesGeneration
        guard let result = await reload(\.invoices, isCurrent: { generation == self.invoicesGeneration },
                                        { try await self.client.fetchInvoices(startingAfter: nil) }) else { return }
        commit { $0.invoices = result }
    }

    /// Appends the next page (`startingAfter`, docs/modules/Account/account-api.md "Endpoints"). On failure the loaded
    /// invoices stay and the error goes to the caller to report.
    public func loadMoreInvoices() async throws(AccountClientError) {
        guard let cursor = snapshot.invoices.value?.nextCursor else { return }
        let generation = invoicesGeneration
        let next = try await mapped { try await self.client.fetchInvoices(startingAfter: cursor) }
        guard generation == invoicesGeneration, let current = snapshot.invoices.value,
              current.nextCursor == cursor else { return }
        commit { $0.invoices = .loaded(current.appending(next)) }
    }

    /// Not signed in or signed out: clears all data of the previous account and records the summary as not signed
    /// in, so the UI prompts for sign-in instead of waiting forever.
    public func reset() {
        accountGeneration += 1
        summaryGeneration += 1
        catalogGeneration += 1
        invoicesGeneration += 1
        commit { $0 = .signedOut }
    }

    public enum PurchaseStep: Sendable, Equatable {
        case checkout(AccountCheckoutSession)
        case billingAddress
        case reserve(AccountCardSetup, startsAt: Date)
        case upgrade
        case changed
    }

    /// Never switch a deferred authorization to an immediate charge if the gift ended since selection.
    public func preparePurchase(planKey: String, sku: String, expected: AccountSummary.Purchase)
        async throws(AccountClientError) -> PurchaseStep {
        guard let summary = await reloadSummary() else { throw snapshot.summary.error ?? .unavailable }
        guard !Task.isCancelled, summary.purchase(planKey: planKey, sku: sku) == expected else { return .changed }
        switch expected {
        case .upgrade: return .upgrade
        case .checkout:
            return .checkout(try await action { try await self.client.startCheckout(sku: sku) })
        case .reserve(let startsAt):
            switch summary.billingAddress {
            case .unknown: throw .unavailable
            case .none: return .billingAddress
            case .known(let address):
                guard address.country?.count == 2 else { return .billingAddress }
            }
            let setup = try await chargeAction { try await self.client.startGiftPurchase(sku: sku) }
            return .reserve(setup, startsAt: startsAt)
        }
    }

    public enum GiftConfirmation: Sendable, Equatable {
        case scheduled
        case unconfirmed
    }

    public func confirmGiftPurchase(setupIntentId: String, sku: String, startsAt: Date)
        async throws(AccountClientError) -> GiftConfirmation {
        let account = accountGeneration
        let purchase = try await chargeAction { try await self.client.confirmGiftPurchase(setupIntentId: setupIntentId) }
        await refreshSummary()
        guard account == accountGeneration else { throw .resultUnknown }
        return purchase.confirms(sku: sku, startsAt: startsAt) ? .scheduled : .unconfirmed
    }

    /// False means the reservation changed or the first charge is already due. No write was sent.
    public func cancelGiftPurchase(_ purchase: AccountSummary.GiftPurchase) async throws(AccountClientError) -> Bool {
        let account = accountGeneration
        guard let summary = await reloadSummary() else { throw snapshot.summary.error ?? .unavailable }
        guard summary.giftPurchase == purchase, purchase.canCancel(at: Date()) else { return false }
        try await chargeAction { try await self.client.cancelGiftPurchase() }
        await refreshSummary()
        guard account == accountGeneration else { throw .resultUnknown }
        return true
    }

    /// Called when the Stripe form reports completion: checks the checkout result. The backend webhook grants
    /// entitlements, so per account-api.md "Checkout and activation" the summary is refetched every
    /// ``activationPollInterval`` until a paid subscription appears or the timeout passes. Returns false when payment
    /// is complete but entitlements are not granted yet (the UI asks to refresh later).
    ///
    /// The form has already confirmed the payment, so a result that cannot be read, or a session the backend does not
    /// report complete, throws ``AccountClientError/resultUnknown`` after rereading subscription and invoices
    /// (account-api.md "Errors and refresh"): the money may already be taken, so this is neither success nor failure.
    /// The adapter logs both the read failure and a status other than `complete`.
    public func completeCheckout(sessionId: String) async throws(AccountClientError) -> Bool {
        let account = accountGeneration
        let status = try? await client.checkoutStatus(sessionId: sessionId)
        guard account == accountGeneration else { throw .resultUnknown }
        guard status?.isComplete == true else {
            await refreshAfterCharge()
            throw AccountClientError.resultUnknown
        }
        let activated = await pollUntil { $0.subscription != nil && !$0.plan.isFree }
        guard account == accountGeneration else { throw .resultUnknown }
        return activated
    }

    /// Cancels renewal at the end of the period. The summary, the only state shown, follows the backend's webhook,
    /// so it is read every ``activationPollInterval`` until it shows the change (account-api.md "Errors and
    /// refresh"). Returns false when the wait ran out first: the change is made but not shown yet.
    public func cancelSubscription() async throws(AccountClientError) -> Bool {
        let account = accountGeneration
        try await action { try await self.client.cancelSubscription() }
        let shown = await pollUntil { $0.subscription?.cancelAtPeriodEnd == true }
        guard account == accountGeneration else { throw .notSignedIn }
        return shown
    }

    /// Resumes renewal; waits for the summary as ``cancelSubscription()`` does.
    public func resumeSubscription() async throws(AccountClientError) -> Bool {
        let account = accountGeneration
        try await action { try await self.client.resumeSubscription() }
        let shown = await pollUntil { $0.subscription?.cancelAtPeriodEnd == false }
        guard account == accountGeneration else { throw .notSignedIn }
        return shown
    }

    /// Upgrade. With `requiresAction` the user still has to finish bank authentication in the Stripe form, then
    /// call ``completeUpgrade(sku:)``.
    public func upgradeSubscription(price: AccountCatalog.Price) async throws(AccountClientError) -> AccountUpgradeResult {
        let account = accountGeneration
        let result = try await chargeAction { try await self.client.upgradeSubscription(price: price) }
        if result == .upgraded { await refreshSummary() }
        guard account == accountGeneration else { throw .resultUnknown }
        return result
    }

    /// After the upgrade's bank authentication completes, waits for the subscription to switch to the target SKU.
    public func completeUpgrade(sku: String) async -> Bool {
        await pollUntil { $0.subscription?.sku == sku }
    }

    public func startCardSetup() async throws(AccountClientError) -> AccountCardSetup {
        try await action { try await self.client.startCardSetup() }
    }

    /// Saves the new card; the backend then re-charges the past-due invoices at once. Returns what comes next for
    /// them (``settled(_:)``). `fallbackKey`: the confirmation carries no publishable key, so the card form's own key
    /// serves for a verification.
    public func confirmCardSetup(setupIntentId: String, fallbackKey: String?) async throws(AccountClientError)
        -> AccountInvoiceRetryOutcome {
        let retried = try await chargeAction { try await self.client.confirmCardSetup(setupIntentId: setupIntentId) }
        return try await settled(AccountInvoiceRetryOutcome(retried, fallbackKey: fallbackKey))
    }

    /// "Retry" after a failed charge: charges the current card again
    /// (account-api.md "Purchase inside the App", row "Invoice retry"). Returns what comes next (``settled(_:)``).
    public func retryOpenInvoices() async throws(AccountClientError) -> AccountInvoiceRetryOutcome {
        let retried = try await chargeAction { try await self.client.retryOpenInvoices() }
        return try await settled(AccountInvoiceRetryOutcome(retried, fallbackKey: nil))
    }

    /// A re-charge the backend reports paid is paid for the user only once the summary shows it: until the webhook
    /// lands, the summary, and every page drawn from it, still shows the failed renewal. So `.paid` waits like a
    /// verified invoice (``settleRetriedInvoices(othersOutstanding:)``) and becomes `.unknown` when the wait runs out;
    /// any other outcome rereads summary and receipts once.
    private func settled(_ outcome: AccountInvoiceRetryOutcome) async throws(AccountClientError) -> AccountInvoiceRetryOutcome {
        let account = accountGeneration
        guard outcome == .paid else {
            await refreshAfterCharge()
            guard account == accountGeneration else { throw .resultUnknown }
            return outcome
        }
        return await settleRetriedInvoices(othersOutstanding: false) == .paid ? .paid : .unknown
    }

    /// Saves the billing address (account-api.md "Purchase inside the App", row "Billing address update");
    /// later renewals compute tax from the new address.
    public func updateBillingAddress(_ address: AccountSummary.BillingAddress) async throws(AccountClientError) {
        let account = accountGeneration
        _ = try await action { try await self.client.updateBillingAddress(address) }
        await refreshSummary()
        guard account == accountGeneration else { throw .notSignedIn }
    }

    /// After a re-charge was paid, directly or once the bank verified it: the backend's webhook clears the failed
    /// renewal a few seconds later, so the summary is read every ``activationPollInterval`` until the subscription is
    /// no longer past due (account-api.md "Change card and failed renewals"). Whether the bill is settled is the
    /// summary's alone; the receipts are not consulted. A summary still past due when the wait runs out may only be
    /// late, so the result is unknown, not unpaid. `othersOutstanding`: the retry left another invoice declined or
    /// awaiting verification, so this verification alone cannot settle the bill.
    public func settleRetriedInvoices(othersOutstanding: Bool) async -> AccountInvoiceSettlement {
        let account = accountGeneration
        guard !othersOutstanding else {
            await refreshAfterCharge()
            return account == accountGeneration ? .stillUnpaid : .unknown
        }
        let settled = await pollUntil { $0.subscription?.paymentFailed != true }
        guard account == accountGeneration else { return .unknown }
        await refreshInvoices()
        return account == accountGeneration && settled ? .paid : .unknown
    }

    /// When a charge result is unknown: rereads subscription status and invoices from the backend.
    public func refreshAfterCharge() async {
        let account = accountGeneration
        async let invoices: Void = refresh(.invoices, for: account)
        await refreshSummary()
        await invoices
    }

    private enum RelatedRead { case invoices, catalog }

    /// A child read may first enter the actor after sign-out. Bind the generation
    /// when scheduling it, before it can replace the new account's first page.
    private func refresh(_ resource: RelatedRead, for account: Int) async {
        guard account == accountGeneration else { return }
        switch resource {
        case .invoices: await refreshInvoices()
        case .catalog: await refreshCatalog()
        }
    }

    private func pollUntil(_ done: (AccountSummary) -> Bool) async -> Bool {
        let account = accountGeneration
        let deadline = ContinuousClock.now + activationPollTimeout
        while account == accountGeneration {
            await refreshSummary()
            guard account == accountGeneration else { return false }
            if let summary = snapshot.summary.value, done(summary) { return true }
            guard ContinuousClock.now + activationPollInterval <= deadline else { return false }
            do {
                try await Task.sleep(for: activationPollInterval)
            } catch {
                return false
            }
        }
        return false
    }

    private func commit(_ mutate: (inout Snapshot) -> Void) {
        let previous = snapshot
        var next = previous
        mutate(&next)
        if next != previous { snapshots.yield(next) }
    }

    /// Loads one piece of the snapshot, showing `loading` only when nothing is shown yet. Returns nil, committing
    /// nothing, when `isCurrent` says a newer load superseded this one. A load that fails because its task was
    /// cancelled (the view that started it went away) learned nothing about the account: it puts back what was shown
    /// before instead of a failure (docs/architecture/layer-guidance.md §6), and returns nil. A `loading` left by a
    /// superseded load is put back as `notLoaded`, since that load never commits.
    private func reload<Value>(_ field: WritableKeyPath<Snapshot, Load<Value>>, isCurrent: () -> Bool,
                               _ operation: @Sendable () async throws -> Value) async -> Load<Value>? {
        let shown = snapshot[keyPath: field]
        if shown.value == nil { commit { $0[keyPath: field] = .loading } }
        let result: Load<Value>
        do {
            result = .loaded(try await operation())
        } catch {
            result = .failed(Self.translate(error))
        }
        guard isCurrent() else { return nil }
        if result.error != nil, Task.isCancelled {
            commit { $0[keyPath: field] = shown == .loading ? .notLoaded : shown }
            return nil
        }
        return result
    }

    /// Paid action: when it fails with an error saying the local catalog or subscription is stale
    /// (account-api.md "Errors and refresh"), summary and catalog are refetched before the error is thrown to the UI.
    private func action<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async throws(AccountClientError)
        -> Value {
        let account = accountGeneration
        let result: Value
        do {
            result = try await mapped(operation)
        } catch {
            guard account == accountGeneration else { throw .notSignedIn }
            if error.invalidatesAccountState {
                async let catalog: Void = refresh(.catalog, for: account)
                await refreshSummary()
                await catalog
                guard account == accountGeneration else { throw .notSignedIn }
            }
            throw error
        }
        guard account == accountGeneration else { throw .notSignedIn }
        return result
    }

    /// An action that charges money: with no definite answer (5xx, transport failure, or a 2xx whose body cannot be
    /// read) the money may already be taken, so it reports ``AccountClientError/resultUnknown`` and rereads
    /// subscription and invoices; the UI then points the user to the billing page to check (account-api.md "Errors and
    /// refresh"). A 503 `ACCOUNT_UNAVAILABLE` is returned by the backend before it calls Stripe, so it is still a
    /// definite failure. A response that lacks the publishable key is a definite failure too, but the backend may have
    /// acted, so the summary is reread.
    private func chargeAction<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async throws(AccountClientError)
        -> Value {
        let account = accountGeneration
        do {
            return try await action(operation)
        } catch {
            guard account == accountGeneration else { throw .resultUnknown }
            let unknown: Bool
            switch error {
            case .server(let status, _, _): unknown = status >= 500
            case .requestFailed, .malformedResponse, .resultUnknown: unknown = true
            case .paymentFormUnavailable:
                await refreshSummary()
                guard account == accountGeneration else { throw .resultUnknown }
                unknown = false
            default: unknown = false
            }
            guard unknown else { throw error }
            await refreshAfterCharge()
            throw AccountClientError.resultUnknown
        }
    }

    private func mapped<Value: Sendable>(_ operation: @Sendable () async throws -> Value) async throws(AccountClientError)
        -> Value {
        do {
            return try await operation()
        } catch {
            throw Self.translate(error)
        }
    }

    /// Adapters promise to throw only ``AccountClientError``; any other error is one the adapter failed to
    /// translate and is shown as a transport failure.
    private static func translate(_ error: Error) -> AccountClientError {
        if let error = error as? AccountClientError { return error }
        if error is CancellationError { return .requestFailed("cancelled") }
        return .requestFailed(error.localizedDescription)
    }
}
