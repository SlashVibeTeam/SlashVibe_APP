import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Response bodies of `/app/v1/account/*` (docs/modules/Account/account-api.md "Conventions and optional fields":
/// lowerCamelCase, Unix seconds, null for absent values).
/// summary and catalog decode straight into domain types; other responses keep only the fields the app uses.
enum AccountWire {
    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    struct ErrorBody: Decodable {
        let code: String
        let message: String
    }

    /// A response that opens a form always carries `clientSecret` and `publishableKey`
    /// (account-api.md "Conventions and optional fields").
    /// The publishable key comes from the server configuration; when it is not configured the backend returns null.
    /// That case reports ``AccountClientError/paymentFormUnavailable``, distinct from a malformed response.
    static func form(clientSecret: String?, publishableKey: String?) throws -> AccountStripeForm {
        guard let clientSecret, !clientSecret.isEmpty else {
            throw AccountClientError.malformedResponse("missing clientSecret")
        }
        guard let publishableKey, !publishableKey.isEmpty else {
            throw AccountClientError.paymentFormUnavailable
        }
        return AccountStripeForm(clientSecret: clientSecret, publishableKey: publishableKey)
    }

    struct Checkout: Decodable {
        static let elementsUIMode = "elements"

        let uiMode: String?
        let sessionId: String
        let clientSecret: String
        let publishableKey: String?
    }

    struct CheckoutStatus: Decodable {
        let status: String
    }

    struct Upgrade: Decodable {
        let status: String
        let clientSecret: String?
        let publishableKey: String?

        func domain() throws -> AccountUpgradeResult {
            switch status {
            case "upgraded":
                return .upgraded
            case "requires_action":
                return .requiresAction(try AccountWire.form(clientSecret: clientSecret, publishableKey: publishableKey))
            case "failed":
                return .failed
            default:
                throw AccountClientError.malformedResponse("unknown upgrade status \(status)")
            }
        }
    }

    struct UpgradeQuote: Encodable {
        let sku: String
        let unitAmount: Int
        let currency: String
    }

    struct GiftCancellation: Decodable {
        let cancelled: Bool
    }

    struct CardSetup: Decodable {
        let setupIntentId: String
        let clientSecret: String
        let publishableKey: String?
    }

    struct InvoiceRetry: Decodable {
        struct Retried: Decodable {
            let status: String
            let amountDue: Int
            let currency: String
            let clientSecret: String?

            /// `requires_action` without a secret cannot be verified, so its result is unknown; a status outside the
            /// set is a malformed response.
            func domain() throws -> AccountRetriedInvoice {
                let result: AccountRetriedInvoice.Status
                switch status {
                case "paid": result = .paid
                case "failed": result = .declined
                case "requires_action":
                    if let clientSecret, !clientSecret.isEmpty {
                        result = .requiresAction(clientSecret: clientSecret)
                    } else {
                        SlashVibeLog.log("account retried invoice requires_action without clientSecret",
                                         category: .auth, level: .warning)
                        result = .unknown
                    }
                case "unknown": result = .unknown
                default:
                    SlashVibeLog.log("account retried invoice status unrecognized status=\(status)",
                                     category: .auth, level: .warning)
                    throw AccountClientError.malformedResponse("unknown retried invoice status \(status)")
                }
                return AccountRetriedInvoice(status: result, amountDue: amountDue, currency: currency)
            }
        }

        /// Always present per account-api.md "Conventions and optional fields" (an empty array when no invoice was
        /// retried); a missing field is a malformed response, not "nothing owed".
        let retriedInvoices: [Retried]
        /// Required by account-api.md "Purchase inside the App", row "Invoice retry", when an invoice needs
        /// verification; absent on card-change confirmation, which uses the card form's own key.
        let publishableKey: String?

        func domain() throws -> AccountInvoiceRetry {
            AccountInvoiceRetry(invoices: try retriedInvoices.map { try $0.domain() }, publishableKey: publishableKey)
        }
    }

    struct BillingAddressEnvelope: Decodable {
        let billingAddress: AccountSummary.BillingAddress
    }

    struct InvoiceList: Decodable {
        struct Item: Decodable {
            let id: String
            let status: String
            let billingReason: String?
            let currency: String
            let amountDue: Int
            let amountPaid: Int
            let created: Date
            let invoicePdf: String?
            let planKey: String?

            var domain: AccountInvoice {
                // Stripe draft invoices have no PDF and may send an empty string; empty and invalid URLs both mean none.
                let pdf = invoicePdf.flatMap { $0.isEmpty ? nil : URL(string: $0) }
                return AccountInvoice(id: id, status: status, billingReason: billingReason,
                                      currency: currency, amountDue: amountDue, amountPaid: amountPaid,
                                      created: created, invoicePdf: pdf, planKey: planKey)
            }
        }

        let items: [Item]
        let hasMore: Bool

        var domain: AccountInvoicePage { AccountInvoicePage(items: items.map(\.domain), hasMore: hasMore) }
    }
}
