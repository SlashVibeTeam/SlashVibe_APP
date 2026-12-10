import SlashVibeApplication
import SlashVibeDomain

/// The two entry points for changing the card and "Retry"; changing the card is a separate action, not a charge.
/// The payment-method row in Billing, the failed-payment card and the plans sheet all enter here.
@MainActor
enum AccountCardUpdate {
    /// Requests a SetupIntent from the backend, then opens the full-window card page
    /// (docs/modules/Account/account-api.md "Change card and failed renewals"). `recovering`: a card change after a
    /// failed payment; the open bill is charged right after saving. Returns nil on success, or a message for the user
    /// on failure.
    static func start(account: AccountCoordinator, router: ShellRouter, recovering: Bool) async -> String? {
        do throws(AccountClientError) {
            let setup = try await account.startCardSetup()
            router.present(.paymentPage(.cardSetup(setupIntentId: setup.setupIntentId, form: setup.form,
                                                   recovering: recovering)))
            return nil
        } catch {
            return AccountActionError.message(error)
        }
    }

    /// A one-line result for the user; `isError` picks red or regular text.
    struct Feedback: Equatable {
        let message: String
        let isError: Bool
    }

    /// "Retry" on the failed-payment card: charges the current card again
    /// (account-api.md "Purchase inside the App", row "Invoice retry").
    /// When the bank asks for verification, opens the verification sheet and returns nil; otherwise returns a message
    /// for the user.
    static func retry(account: AccountCoordinator, router: ShellRouter) async -> Feedback? {
        do throws(AccountClientError) {
            switch AccountInvoiceRetryOutcome(try await account.retryOpenInvoices(), fallbackKey: nil) {
            case .verify(let form, let othersOutstanding):
                router.present(.paymentVerification(.invoice(form: form, othersOutstanding: othersOutstanding)))
                return nil
            case .declined: return Feedback(message: AppCopy.paymentRetryStillFailed, isError: true)
            case .unknown: return Feedback(message: AppCopy.paymentResultUnknown, isError: false)
            case .verificationUnavailable: return Feedback(message: AppCopy.paymentNotConfigured, isError: true)
            case .nothingToRetry: return Feedback(message: AppCopy.paymentNothingToRetry, isError: false)
            case .paid: return Feedback(message: AppCopy.paymentSucceeded, isError: false)
            }
        } catch {
            // A result not known yet is no failure: it reads like the per-invoice unknown above.
            return Feedback(message: AccountActionError.message(error), isError: error != .resultUnknown)
        }
    }
}
