import Foundation

/// The pair of values needed to present a Stripe form. `clientSecret` goes only to Stripe.js; it is never persisted
/// or logged. The publishable key comes only with a response that needs to present a form
/// (docs/modules/Account/account-api.md "Endpoints").
public struct AccountStripeForm: Sendable, Equatable {
    public let clientSecret: String
    public let publishableKey: String

    public init(clientSecret: String, publishableKey: String) {
        self.clientSecret = clientSecret
        self.publishableKey = publishableKey
    }
}

/// Embedded checkout session (`POST /app/v1/account/checkout`, account-api.md "Checkout and activation").
public struct AccountCheckoutSession: Sendable, Equatable {
    public let sessionId: String
    public let form: AccountStripeForm

    public init(sessionId: String, form: AccountStripeForm) {
        self.sessionId = sessionId
        self.form = form
    }
}

/// Checkout result (`GET /app/v1/account/checkout/{sessionId}`); Stripe's session status passes through as is.
public struct AccountCheckoutStatus: Sendable, Equatable {
    public let status: String

    public init(status: String) {
        self.status = status
    }

    public var isComplete: Bool { status == "complete" }
}

/// Upgrade result (account-api.md "Upgrade"): `requiresAction` carries a form, in which the user completes the bank's
/// verification.
public enum AccountUpgradeResult: Sendable, Equatable {
    case upgraded
    case requiresAction(AccountStripeForm)
    case failed
}

/// Card change (`POST /app/v1/account/payment-method/setup`, account-api.md
/// "Change card and failed renewals").
public struct AccountCardSetup: Sendable, Equatable {
    public let setupIntentId: String
    public let form: AccountStripeForm

    public init(setupIntentId: String, form: AccountStripeForm) {
        self.setupIntentId = setupIntentId
        self.form = form
    }
}

/// After a card change is confirmed, the backend immediately retries the invoices that failed before
/// (account-api.md "Change card and failed renewals").
public struct AccountRetriedInvoice: Sendable, Equatable {
    /// The result of one retry, the backend's whole set (account-api.md "Change card and failed renewals").
    public enum Status: Sendable, Equatable {
        case paid
        /// The card was declined.
        case declined
        /// The bank must verify the charge; `clientSecret` goes only to Stripe.js.
        case requiresAction(clientSecret: String)
        /// The backend cannot tell whether it charged (Stripe gave no card answer, or another retry holds the
        /// invoice).
        case unknown
    }

    public let status: Status
    public let amountDue: Int
    public let currency: String

    public init(status: Status, amountDue: Int, currency: String) {
        self.status = status
        self.amountDue = amountDue
        self.currency = currency
    }
}

/// The overdue invoices the backend retried after a card change was confirmed or after "Retry". Carries the
/// publishable key when an invoice needs bank verification
/// (account-api.md "Purchase inside the App", row "Invoice retry").
public struct AccountInvoiceRetry: Sendable, Equatable {
    public let invoices: [AccountRetriedInvoice]
    public let publishableKey: String?

    public init(invoices: [AccountRetriedInvoice], publishableKey: String?) {
        self.invoices = invoices
        self.publishableKey = publishableKey
    }
}

/// One invoice (`GET /app/v1/account/invoices`, account-api.md "Receipts and billing address").
public struct AccountInvoice: Sendable, Equatable, Identifiable {
    public let id: String
    public let status: String
    public let billingReason: String?
    public let currency: String
    public let amountDue: Int
    public let amountPaid: Int
    public let created: Date
    public let invoicePdf: URL?
    /// The plan this invoice charged for (account-api.md "Purchase inside the App", row "Invoice plan"); nil when the
    /// backend does not send it.
    public let planKey: String?

    /// Not paid yet: `open`, or `uncollectible` after Stripe gave up retrying.
    public var isUnpaid: Bool { status == "open" || status == "uncollectible" }

    public init(id: String, status: String, billingReason: String?, currency: String,
                amountDue: Int, amountPaid: Int, created: Date, invoicePdf: URL?, planKey: String? = nil) {
        self.planKey = planKey
        self.id = id
        self.status = status
        self.billingReason = billingReason
        self.currency = currency
        self.amountDue = amountDue
        self.amountPaid = amountPaid
        self.created = created
        self.invoicePdf = invoicePdf
    }
}

/// One page of invoices (account-api.md "Endpoints"), newest first. When `hasMore` is true, pass the id of the last
/// invoice on this page as `startingAfter` to fetch the next page.
public struct AccountInvoicePage: Sendable, Equatable {
    public let items: [AccountInvoice]
    public let hasMore: Bool

    public init(items: [AccountInvoice], hasMore: Bool) {
        self.items = items
        self.hasMore = hasMore
    }

    /// Cursor for the next page; nil when there is none.
    public var nextCursor: String? { hasMore ? items.last?.id : nil }

    public func appending(_ next: AccountInvoicePage) -> AccountInvoicePage {
        AccountInvoicePage(items: items + next.items, hasMore: next.hasMore)
    }
}
