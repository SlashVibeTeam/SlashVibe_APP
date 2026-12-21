import Foundation

/// Port for account, credits and billing (the backend's `/app/v1/account/*`, docs/modules/Account/account-api.md
/// "Endpoints"). Implemented by an Infrastructure adapter, which translates transport and server errors into
/// ``AccountClientError``; Bearer auth and the 401 retry happen inside the adapter.
public protocol AccountClient: Sendable {
    func fetchSummary() async throws -> AccountSummary
    func fetchCatalog() async throws -> AccountCatalog
    func startCheckout(sku: String) async throws -> AccountCheckoutSession
    func checkoutStatus(sessionId: String) async throws -> AccountCheckoutStatus
    func cancelSubscription() async throws
    func resumeSubscription() async throws
    func upgradeSubscription(price: AccountCatalog.Price) async throws -> AccountUpgradeResult
    func startGiftPurchase(sku: String) async throws -> AccountCardSetup
    func confirmGiftPurchase(setupIntentId: String) async throws -> AccountSummary.GiftPurchase
    func cancelGiftPurchase() async throws
    func startCardSetup() async throws -> AccountCardSetup
    func confirmCardSetup(setupIntentId: String) async throws -> AccountInvoiceRetry
    /// Retries unpaid invoices with the current default card
    /// (account-api.md "Purchase inside the App", row "Invoice retry").
    func retryOpenInvoices() async throws -> AccountInvoiceRetry
    /// Updates the billing address (account-api.md "Purchase inside the App", row "Billing address update") and returns
    /// the address as the backend saved it.
    func updateBillingAddress(_ address: AccountSummary.BillingAddress) async throws -> AccountSummary.BillingAddress
    /// A nil `startingAfter` fetches the first page.
    func fetchInvoices(startingAfter: String?) async throws -> AccountInvoicePage
}

/// Failure categories of the account API (account-api.md "Errors and refresh"). `unavailable` means the backend is
/// temporarily unreachable (503 `ACCOUNT_UNAVAILABLE`): the UI shows "temporarily unavailable", never 0 or Free in its
/// place.
public enum AccountClientError: Error, Sendable, Equatable, LocalizedError {
    case notSignedIn
    case unavailable
    case offline
    case requestFailed(String)
    /// A response that has to present a payment form lacks the Stripe publishable key (required by
    /// account-api.md "Conventions and optional fields"): the server's payment configuration is not ready.
    case paymentFormUnavailable
    /// Server business error `{code, message}`; `code` is a stable business code (`ALREADY_SUBSCRIBED` and others).
    case server(status: Int, code: String, message: String)
    case malformedResponse(String)
    /// A charging action got no definite answer (timeout, 5xx): the money may already be taken, so the UI can say
    /// neither success nor failure.
    case resultUnknown

    public static let unavailableCode = "ACCOUNT_UNAVAILABLE"

    public var serverCode: String? {
        if case .server(_, let code, _) = self { return code }
        return nil
    }

    /// account-api.md "Errors and refresh": these errors mean the catalog or subscription the App holds is stale; after
    /// showing the error, refetch the catalog and the summary.
    public var invalidatesAccountState: Bool {
        guard let code = serverCode else { return false }
        return ["ALREADY_SUBSCRIBED", "SKU_UNAVAILABLE", "UPGRADE_PENDING", "SUBSCRIPTION_PAST_DUE",
                "UPGRADE_NOT_ALLOWED", "SKU_NOT_FOUND", "INVALID_REQUEST", "PRICE_CHANGED",
                "GIFT_RESERVATION_CONFLICT", "GIFT_SETUP_INCOMPLETE"].contains(code)
    }

    public var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Sign in to view your account."
        case .unavailable: return "Account service is temporarily unavailable."
        case .offline: return "Network appears offline; check the connection and retry."
        case .requestFailed(let detail): return "Account request failed in transit: \(detail)"
        case .paymentFormUnavailable: return "Payment form is not configured on the server (missing publishableKey)."
        case .server(let status, let code, let message): return "[\(code)] \(message) (HTTP \(status))"
        case .malformedResponse(let detail): return "Account service returned a malformed response: \(detail)"
        case .resultUnknown: return "The payment result is not known yet."
        }
    }
}
