import Testing
@testable import SlashVibeApplication
import SlashVibeDomain

/// Source: docs/modules/Account/account-api.md, section "Change card and failed renewals", and row "Invoice retry" of
/// "Purchase inside the App".
@Suite
struct AccountInvoiceRetryOutcomeTests {
    @Test("Retry result: verify with a key and say whether a known-unpaid invoice remains, verification unavailable without a key, unknown before declined, declined is not success")
    func invoiceRetryOutcome() {
        let needsAction = AccountRetriedInvoice(status: .requiresAction(clientSecret: "pi_secret"), amountDue: 2_613,
                                                currency: "usd")
        let declined = AccountRetriedInvoice(status: .declined, amountDue: 2_613, currency: "usd")
        let unknown = AccountRetriedInvoice(status: .unknown, amountDue: 2_613, currency: "usd")
        let paid = AccountRetriedInvoice(status: .paid, amountDue: 2_613, currency: "usd")
        func outcome(_ invoices: [AccountRetriedInvoice], key: String?, fallback: String?) -> AccountInvoiceRetryOutcome {
            AccountInvoiceRetryOutcome(AccountInvoiceRetry(invoices: invoices, publishableKey: key), fallbackKey: fallback)
        }
        let form = AccountStripeForm(clientSecret: "pi_secret", publishableKey: "pk_retry")
        #expect(outcome([needsAction], key: "pk_retry", fallback: "pk_setup") == .verify(form, othersOutstanding: false))
        #expect(outcome([needsAction], key: nil, fallback: "pk_setup")
                == .verify(AccountStripeForm(clientSecret: "pi_secret", publishableKey: "pk_setup"), othersOutstanding: false))
        #expect(outcome([needsAction, declined], key: "pk_retry", fallback: nil) == .verify(form, othersOutstanding: true))
        #expect(outcome([needsAction, needsAction], key: "pk_retry", fallback: nil) == .verify(form, othersOutstanding: true))
        #expect(outcome([needsAction, unknown], key: "pk_retry", fallback: nil) == .verify(form, othersOutstanding: false),
                "an unknown result is settled by the summary, not called unpaid")
        #expect(outcome([needsAction], key: nil, fallback: nil) == .verificationUnavailable)
        #expect(outcome([paid, declined], key: nil, fallback: nil) == .declined)
        #expect(outcome([declined, unknown], key: nil, fallback: nil) == .unknown, "an unknown result is never a decline")
        #expect(outcome([paid], key: nil, fallback: nil) == .paid)
        #expect(outcome([], key: nil, fallback: nil) == .nothingToRetry)
    }
}
