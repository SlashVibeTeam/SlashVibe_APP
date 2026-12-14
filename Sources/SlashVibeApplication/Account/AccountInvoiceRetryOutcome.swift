import SlashVibeDomain

/// What comes next after the backend re-charges past-due invoices, shared by card change confirmation and "Retry"
/// (docs/modules/Account/account-api.md "Change card and failed renewals").
public enum AccountInvoiceRetryOutcome: Sendable, Equatable {
    /// Every retried invoice is paid. As ``AccountCoordinator`` returns it, the summary also shows the bill settled.
    case paid
    /// The backend found no past-due invoice to retry.
    case nothingToRetry
    /// An invoice was declined; none awaits verification and every other result is known.
    case declined
    /// The backend cannot tell whether an invoice was charged, or (as ``AccountCoordinator`` returns it) every invoice
    /// was paid but the summary still showed the failed renewal when the wait ran out; none awaits verification. The
    /// user checks Billing.
    case unknown
    /// The bank must verify the first invoice that asks for it. `othersOutstanding`: another invoice is known to be
    /// unpaid (declined, or also awaiting verification), so this verification alone cannot settle the bill; an
    /// invoice with an unknown result is left to the summary to settle.
    case verify(AccountStripeForm, othersOutstanding: Bool)
    /// The bank requires verification but there is no publishable key, so the verification form cannot be presented.
    case verificationUnavailable

    /// `fallbackKey`: card setup confirmation carries no publishable key, so the card form's own key is used.
    public init(_ retry: AccountInvoiceRetry, fallbackKey: String?) {
        var secrets: [String] = []
        var declined = false
        var unknown = false
        for invoice in retry.invoices {
            switch invoice.status {
            case .paid: break
            case .declined: declined = true
            case .unknown: unknown = true
            case .requiresAction(let clientSecret): secrets.append(clientSecret)
            }
        }
        if let secret = secrets.first {
            guard let key = retry.publishableKey ?? fallbackKey, !key.isEmpty else {
                self = .verificationUnavailable
                return
            }
            self = .verify(AccountStripeForm(clientSecret: secret, publishableKey: key),
                           othersOutstanding: secrets.count > 1 || declined)
        } else if unknown {
            self = .unknown
        } else if declined {
            self = .declined
        } else {
            self = retry.invoices.isEmpty ? .nothingToRetry : .paid
        }
    }
}

/// Where the bill stands after a re-charge was paid, directly or once the bank verified it.
public enum AccountInvoiceSettlement: Sendable, Equatable {
    /// The subscription is no longer past due.
    case paid
    /// Another retried invoice was declined or awaits its own verification.
    case stillUnpaid
    /// The summary did not show the bill settled before the wait ran out, or could not be read.
    case unknown
}
