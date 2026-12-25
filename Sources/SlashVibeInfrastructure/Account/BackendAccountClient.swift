import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// The real client for `/app/v1/account/*` on the backend. Bearer auth and the 401 refresh-and-retry are handled by
/// `AuthenticatedURLSession`; this type only sends requests, decodes them and maps failures to ``AccountClientError``.
/// Field conventions: docs/modules/Account/account-api.md "Conventions and optional fields". `clientSecret` is handed
/// to the checkout page in memory only and never logged.
public struct BackendAccountClient: AccountClient, Sendable {
    private let origin: String
    private let authenticatedSession: AuthenticatedURLSession

    public init(origin: String, authenticatedSession: AuthenticatedURLSession) {
        self.origin = origin
        self.authenticatedSession = authenticatedSession
    }

    public func fetchSummary() async throws -> AccountSummary {
        try await send(get: BackendEndpointConfiguration.Account.summaryPath, as: AccountSummary.self)
    }

    public func fetchCatalog() async throws -> AccountCatalog {
        try await send(get: BackendEndpointConfiguration.Account.catalogPath, as: AccountCatalog.self)
    }

    public func startCheckout(sku: String) async throws -> AccountCheckoutSession {
        let body = try await send(post: BackendEndpointConfiguration.Account.checkoutPath, body: ["sku": sku],
                                  as: AccountWire.Checkout.self)
        // The app renders only Checkout Elements (account-api.md "Purchase inside the App", row "Checkout Elements"); a
        // legacy embedded session from the backend cannot open the form.
        guard body.uiMode == AccountWire.Checkout.elementsUIMode else {
            SlashVibeLog.log("account checkout session ui mode unsupported uiMode=\(body.uiMode ?? "nil")",
                             category: .auth, level: .error)
            throw AccountClientError.paymentFormUnavailable
        }
        return AccountCheckoutSession(
            sessionId: body.sessionId,
            form: try AccountWire.form(clientSecret: body.clientSecret, publishableKey: body.publishableKey))
    }

    public func checkoutStatus(sessionId: String) async throws -> AccountCheckoutStatus {
        guard let escaped = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              !escaped.isEmpty, !escaped.contains("/") else {
            SlashVibeLog.log("account checkout session id rejected session=\(sessionId.prefix(12))",
                             category: .auth, level: .warning)
            throw AccountClientError.requestFailed("invalid checkout session id")
        }
        let body = try await send(get: "\(BackendEndpointConfiguration.Account.checkoutPath)/\(escaped)",
                                  as: AccountWire.CheckoutStatus.self)
        let result = AccountCheckoutStatus(status: body.status)
        // The form has already reported completion, so any other status turns into "result unknown" upstream and
        // this line is the only record of why.
        if !result.isComplete {
            SlashVibeLog.log("account checkout not complete after form completion session=\(sessionId.prefix(12)) "
                             + "status=\(result.status)", category: .auth, level: .warning)
        }
        return result
    }

    /// Only the status counts: the coordinator rereads the summary afterwards, so the response body is not read.
    public func cancelSubscription() async throws {
        _ = try await perform(postRequest(BackendEndpointConfiguration.Account.cancelPath, body: [String: String]()))
    }

    public func resumeSubscription() async throws {
        _ = try await perform(postRequest(BackendEndpointConfiguration.Account.resumePath, body: [String: String]()))
    }

    public func upgradeSubscription(price: AccountCatalog.Price) async throws -> AccountUpgradeResult {
        let quote = AccountWire.UpgradeQuote(sku: price.sku, unitAmount: price.unitAmount,
                                             currency: price.currency.lowercased())
        let request = try postRequest(BackendEndpointConfiguration.Account.upgradePath, body: quote)
        return try await perform(request, as: AccountWire.Upgrade.self).domain()
    }

    public func startGiftPurchase(sku: String) async throws -> AccountCardSetup {
        try await setup(path: BackendEndpointConfiguration.Account.giftSetupPath, body: ["sku": sku])
    }

    public func confirmGiftPurchase(setupIntentId: String) async throws -> AccountSummary.GiftPurchase {
        try await send(post: BackendEndpointConfiguration.Account.giftConfirmPath,
                       body: ["setupIntentId": setupIntentId], as: AccountSummary.GiftPurchase.self)
    }

    public func cancelGiftPurchase() async throws {
        let result = try await send(post: BackendEndpointConfiguration.Account.giftCancelPath, body: [:],
                                    as: AccountWire.GiftCancellation.self)
        guard result.cancelled else {
            SlashVibeLog.log("gift cancellation not confirmed", category: .auth, level: .warning)
            throw AccountClientError.malformedResponse("cancelled")
        }
    }

    public func startCardSetup() async throws -> AccountCardSetup {
        try await setup(path: BackendEndpointConfiguration.Account.cardSetupPath, body: [:])
    }

    private func setup(path: String, body fields: [String: String]) async throws -> AccountCardSetup {
        let body = try await send(post: path, body: fields, as: AccountWire.CardSetup.self)
        return AccountCardSetup(
            setupIntentId: body.setupIntentId,
            form: try AccountWire.form(clientSecret: body.clientSecret, publishableKey: body.publishableKey))
    }

    public func confirmCardSetup(setupIntentId: String) async throws -> AccountInvoiceRetry {
        try await send(post: BackendEndpointConfiguration.Account.cardConfirmPath,
                       body: ["setupIntentId": setupIntentId], as: AccountWire.InvoiceRetry.self).domain()
    }

    public func retryOpenInvoices() async throws -> AccountInvoiceRetry {
        try await send(post: BackendEndpointConfiguration.Account.invoiceRetryPath, body: [:],
                       as: AccountWire.InvoiceRetry.self).domain()
    }

    public func updateBillingAddress(_ address: AccountSummary.BillingAddress) async throws
        -> AccountSummary.BillingAddress {
        let request = try postRequest(BackendEndpointConfiguration.Account.billingAddressPath, body: address)
        return try await perform(request, as: AccountWire.BillingAddressEnvelope.self).billingAddress
    }

    public func fetchInvoices(startingAfter: String?) async throws -> AccountInvoicePage {
        let base = BackendEndpointConfiguration.Account.url(from: origin,
                                                            path: BackendEndpointConfiguration.Account.invoicesPath)
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            preconditionFailure("Invalid invoices URL: \(base)")
        }
        components.queryItems = [URLQueryItem(name: "limit", value: String(Self.invoicePageSize))]
            + (startingAfter.map { [URLQueryItem(name: "startingAfter", value: $0)] } ?? [])
        guard let url = components.url else { preconditionFailure("Invalid invoices URL: \(components)") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        return try await perform(request, as: AccountWire.InvoiceList.self).domain
    }

    /// Invoices per page, as in the invoices request of account-api.md "Endpoints".
    static let invoicePageSize = 20

    // MARK: - Transport

    private func send<T: Decodable>(get path: String, as type: T.Type) async throws -> T {
        var request = URLRequest(url: BackendEndpointConfiguration.Account.url(from: origin, path: path))
        request.httpMethod = "GET"
        return try await perform(request, as: type)
    }

    private func send<T: Decodable>(post path: String, body: [String: String], as type: T.Type) async throws -> T {
        try await perform(postRequest(path, body: body), as: type)
    }

    private func postRequest(_ path: String, body: some Encodable) throws -> URLRequest {
        var request = URLRequest(url: BackendEndpointConfiguration.Account.url(from: origin, path: path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    private func perform<T: Decodable>(_ request: URLRequest, as type: T.Type) async throws -> T {
        let data = try await perform(request)
        return try Self.decode(type, from: data, path: request.url?.path ?? "?")
    }

    /// Sends the request and returns the body of a 2xx response; anything else throws ``AccountClientError``.
    private func perform(_ request: URLRequest) async throws -> Data {
        var request = request
        request.timeoutInterval = request.httpMethod == "POST" ? 30 : 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let path = BackendEndpointConfiguration.Account.logPath(request.url?.path ?? "?")
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await authenticatedSession.data(for: request)
        } catch {
            let translated = Self.translateTransport(error)
            let cause = error is AuthTokenError ? "\(error)" : LogErrorLabel.describe(error)
            SlashVibeLog.log("account request failed path=\(path) cause=\(cause)", category: .auth, level: .warning)
            throw translated
        }
        guard (200..<300).contains(response.statusCode) else {
            let error = Self.translateStatus(response.statusCode, data: data)
            // The server's `message` stays out of the log.
            SlashVibeLog.log("account request rejected path=\(path) status=\(response.statusCode) "
                             + "code=\(error.serverCode ?? "\(error)")",
                             category: .auth, level: .warning)
            throw error
        }
        return data
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data, path: String) throws -> T {
        do {
            return try AccountWire.decoder.decode(type, from: data)
        } catch {
            // The response body may carry a clientSecret, and a decoding error's description can quote it: log only
            // the kind of failure and the field.
            let logged = BackendEndpointConfiguration.Account.logPath(path)
            SlashVibeLog.log("account response decode failed path=\(logged) error=\(LogErrorLabel.describe(error))",
                             category: .auth, level: .error)
            throw AccountClientError.malformedResponse("\(path): \(error.localizedDescription)")
        }
    }

    static func translateStatus(_ status: Int, data: Data) -> AccountClientError {
        let payload = try? JSONDecoder().decode(AccountWire.ErrorBody.self, from: data)
        if status == 503, payload?.code == AccountClientError.unavailableCode { return .unavailable }
        if status == 401 { return .notSignedIn }
        guard let payload else {
            return .server(status: status, code: "HTTP_\(status)", message: "HTTP \(status)")
        }
        return .server(status: status, code: payload.code, message: payload.message)
    }

    static func translateTransport(_ error: Error) -> AccountClientError {
        if let error = error as? AccountClientError { return error }
        if let error = error as? AuthTokenError {
            switch error {
            case .notAuthenticated, .sessionInvalidated: return .notSignedIn
            case .refreshFailed: return .requestFailed(error.localizedDescription)
            }
        }
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return .offline
            default: return .requestFailed(error.localizedDescription)
            }
        }
        return .requestFailed(error.localizedDescription)
    }
}
