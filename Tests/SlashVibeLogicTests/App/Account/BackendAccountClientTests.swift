import Foundation
import Testing
@testable import SlashVibeInfrastructure
import SlashVibeDomain

private let upgradePrice = AccountCatalog.Price(sku: "pro_monthly", interval: "month", currency: "usd",
                                                unitAmount: 2_400, compareAtAmount: nil)

private final class AccountMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, String))?
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        var captured = request
        if captured.httpBody == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            stream.close()
            captured.httpBody = data
        }
        Self.requests.append(captured)
        do {
            let (status, body) = try handler(captured)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Fields follow docs/modules/Account/account-api.md, sections "Endpoints", "Conventions and optional fields",
/// "Entitlements", "Catalog", "Checkout and activation", "Upgrade", "Change card and failed renewals", "Receipts and
/// billing address", "Errors and refresh" and "Purchase inside the App".
@Suite("BackendAccountClient", .serialized)
struct BackendAccountClientTests {
    /// A summary response (account-api.md "Conventions and optional fields").
    static let summaryBody = """
        {"plan":{"key":"lite","name":"Lite","source":"paid"},
         "credits":{"total":2000,"used":340,"planRemaining":1660,"extraRemaining":0,"remaining":1660,"exhausted":false,"periodStart":1764633600,"nextResetAt":1767312000},
         "features":{"cloud_sync":true,"work_brief":true,"pro_dictation_free":false,"oauth_usable":true},
         "limits":{"mac_limit":3},
         "subscription":{"status":"active","sku":"lite_monthly","interval":"month","cancelAtPeriodEnd":false,
           "currentPeriodStart":1764633600,"currentPeriodEnd":1767312000,"upgradeOptions":["pro_monthly"],
           "pendingUpgrade":false,"paymentMethod":{"brand":"visa","last4":"4242","expMonth":12,"expYear":2028}}}
        """

    /// A catalog response (account-api.md "Catalog").
    static let catalogBody = """
        {"plans":[
          {"key":"free","name":"Free","tagline":"Try it out","badge":null,"cta":"Current plan",
           "highlights":[{"text":"200 credits every month","included":true}],"prices":[]},
          {"key":"lite","name":"Lite","tagline":"For a few paragraphs a day","badge":null,"cta":"Choose Lite",
           "highlights":[{"text":"2,000 credits every month","included":true},
                         {"text":"Voice dictation does not use credits","included":false}],
           "prices":[{"sku":"lite_monthly","interval":"month","currency":"usd","unitAmount":1000,"label":null,"compareAtAmount":null},
                     {"sku":"lite_yearly","interval":"year","currency":"usd","unitAmount":10000,"label":"Save 2 months","compareAtAmount":12000}]}
        ],"updatedAt":1764633600}
        """

    private func makeClient() -> BackendAccountClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AccountMockURLProtocol.self]
        return BackendAccountClient(
            origin: "http://127.0.0.1:8888",
            authenticatedSession: AuthenticatedURLSession(
                accessTokenProvider: MockAuthTokenSource(token: "account-test"),
                session: URLSession(configuration: configuration)))
    }

    private func respond(_ status: Int, _ body: String) {
        AccountMockURLProtocol.requests = []
        AccountMockURLProtocol.handler = { _ in (status, body) }
    }

    @Test("Summary preserves the plan, subscription and Unix dates, and extra credits never fill monthly progress",
          .bug(id: "account-extra-balance-progress", "Combined balance was divided by the monthly allocation"))
    func decodesSummary() async throws {
        respond(200, Self.summaryBody.replacingOccurrences(of: #""extraRemaining":0,"remaining":1660"#,
                                                           with: #""extraRemaining":3000,"remaining":4660"#))
        defer { AccountMockURLProtocol.handler = nil }
        let summary = try await makeClient().fetchSummary()
        #expect(summary.plan == AccountSummary.Plan(key: "lite", name: "Lite", source: "paid"))
        #expect(summary.credits.used == 340)
        #expect(summary.credits.total == 2000)
        let credits = summary.credits
        #expect(credits.extraRemaining == 3_000)
        #expect(credits.planRemaining == 1_660)
        #expect(credits.planFraction == 0.83)
        let zero = AccountSummary.Credits(total: 0, used: 0, planRemaining: 0, extraRemaining: 500,
                                          remaining: 500, exhausted: false, periodStart: credits.periodStart,
                                          nextResetAt: credits.nextResetAt)
        #expect(zero.planFraction == nil)
        #expect(summary.credits.nextResetAt == Date(timeIntervalSince1970: 1_767_312_000))
        #expect(summary.subscription?.upgradeOptions == ["pro_monthly"])
        #expect(summary.subscription?.paymentMethod.card?.last4 == "4242")
        #expect(summary.entitlements.feature(.cloudSync) == .known(true))
        #expect(summary.entitlements.feature(.proDictationFree) == .known(false), "false is not enabled, not unknown")
        #expect(summary.entitlements.limit(.macLimit) == .known(3))
        let request = try #require(AccountMockURLProtocol.requests.first)
        #expect(request.url?.path == "/app/v1/account/summary")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer account-test")
    }

    @Test("subscription is null with no subscription; the card is known, none or unknown, never a guessed none")
    func decodesNullSubscriptionAndCardStates() async throws {
        let noSubscription = """
            {"plan":{"key":"free","name":"Free","source":"free"},
             "credits":{"total":200,"used":0,"planRemaining":200,"extraRemaining":0,"remaining":200,"exhausted":false,"periodStart":1764633600,"nextResetAt":1767312000},
             "features":{"cloud_sync":false},"limits":{"mac_limit":1},"subscription":null}
            """
        respond(200, noSubscription)
        defer { AccountMockURLProtocol.handler = nil }
        #expect(try await makeClient().fetchSummary().subscription == nil)

        let cases: [(card: String, expected: AccountSummary.PaymentMethodState)] = [
            (#""paymentMethod":null"#, .none),
            (#""paymentMethod":null,"paymentMethodStatus":"none""#, .none),
            (#""paymentMethod":null,"paymentMethodStatus":"unknown""#, .unknown),
            (#""paymentMethod":null,"paymentMethodStatus":"ok""#, .unknown),
            (#""paymentMethod":{"brand":"visa"}"#, .unknown),
        ]
        for (card, expected) in cases {
            respond(200, Self.summaryBody.replacingOccurrences(
                of: #""paymentMethod":\{[^}]*\}"#, with: card, options: .regularExpression))
            let summary = try await makeClient().fetchSummary()
            #expect(summary.subscription?.paymentMethod == expected, "\(card)")
        }
    }

    @Test("catalog keeps the tier order, with strike-through prices")
    func decodesCatalog() async throws {
        respond(200, Self.catalogBody)
        defer { AccountMockURLProtocol.handler = nil }
        let catalog = try await makeClient().fetchCatalog()
        #expect(catalog.plans.map(\.key) == ["free", "lite"])
        #expect(catalog.plans[0].prices.isEmpty)
        #expect(catalog.plans[1].yearly?.compareAtAmount == 12_000)
        #expect(catalog.plans[1].highlights[1].included == false)
        #expect(catalog.price(sku: "lite_monthly")?.price.unitAmount == 1_000)

        respond(200, #"{"plans":[{"key":"pro","name":"Pro","tagline":null,"badge":null,"cta":null,"credits":5000,"highlights":[{"text":"Cloud sync","included":true,"key":"cloud_sync"},{"text":"Work Brief","included":true}],"prices":[]}]}"#)
        let plan = try #require(try await makeClient().fetchCatalog().plans.first)
        #expect(plan.credits == 5_000)
        #expect(plan.highlight(key: "cloud_sync")?.text == "Cloud sync")
        #expect(plan.highlights[1].key == nil)
    }

    @Test("503 ACCOUNT_UNAVAILABLE maps to unavailable on reads and on checkout, with no default values")
    func unavailableIsDistinctError() async throws {
        respond(503, #"{"code":"ACCOUNT_UNAVAILABLE","message":"admin unreachable"}"#)
        defer { AccountMockURLProtocol.handler = nil }
        await #expect(throws: AccountClientError.unavailable) { try await makeClient().fetchSummary() }
        await #expect(throws: AccountClientError.unavailable) { try await makeClient().startCheckout(sku: "lite_monthly") }
    }

    @Test("business error codes come back as is, so the UI can word them by meaning")
    func businessErrorKeepsCode() async throws {
        respond(409, #"{"code":"ALREADY_SUBSCRIBED","message":"already subscribed"}"#)
        defer { AccountMockURLProtocol.handler = nil }
        await #expect(throws: AccountClientError.server(status: 409, code: "ALREADY_SUBSCRIBED",
                                                        message: "already subscribed")) {
            try await makeClient().startCheckout(sku: "lite_monthly")
        }
        respond(400, #"{"code":"INVALID_REQUEST","message":"invalid request"}"#)
        do {
            _ = try await makeClient().startCheckout(sku: "lite_monthly")
            Issue.record("expected server error")
        } catch let error as AccountClientError {
            #expect(error == .server(status: 400, code: "INVALID_REQUEST", message: "invalid request"))
            #expect(error.invalidatesAccountState)
        }
    }

    @Test("checkout sends only the sku and returns the session, clientSecret and publishable key")
    func checkoutSendsSkuAndReturnsForm() async throws {
        respond(200, #"{"uiMode":"elements","sessionId":"cs_test_1","clientSecret":"cs_test_1_secret","publishableKey":"pk_test_1","expiresAt":1767312000}"#)
        defer { AccountMockURLProtocol.handler = nil }
        let session = try await makeClient().startCheckout(sku: "lite_monthly")
        #expect(session.sessionId == "cs_test_1")
        #expect(session.form == AccountStripeForm(clientSecret: "cs_test_1_secret", publishableKey: "pk_test_1"))
        let request = try #require(AccountMockURLProtocol.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/app/v1/account/checkout")
        let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: String]
        #expect(body == ["sku": "lite_monthly"])
    }

    @Test("Upgrade sends the displayed price and distinguishes verification, success, decline and invalid status")
    func upgradeOutcomes() async throws {
        respond(200, #"{"status":"requires_action","clientSecret":"pi_secret","publishableKey":"pk_test_1"}"#)
        defer { AccountMockURLProtocol.handler = nil }
        let action = try await makeClient().upgradeSubscription(price: upgradePrice)
        let request = try #require(AccountMockURLProtocol.requests.first)
        #expect(request.url?.path == "/app/v1/account/subscription/upgrade")
        let quote = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: Any]
        #expect(quote?.count == 3)
        #expect(quote?["sku"] as? String == "pro_monthly")
        #expect(quote?["unitAmount"] as? Int == 2_400)
        #expect(quote?["currency"] as? String == "usd")
        #expect(action == .requiresAction(AccountStripeForm(clientSecret: "pi_secret", publishableKey: "pk_test_1")))

        respond(200, #"{"status":"upgraded","clientSecret":null,"publishableKey":null}"#)
        #expect(try await makeClient().upgradeSubscription(price: upgradePrice) == .upgraded)
        respond(200, #"{"status":"failed","clientSecret":null,"publishableKey":null}"#)
        #expect(try await makeClient().upgradeSubscription(price: upgradePrice) == .failed)
        respond(200, #"{"status":"processing","clientSecret":null,"publishableKey":null}"#)
        do {
            _ = try await makeClient().upgradeSubscription(price: upgradePrice)
            Issue.record("expected malformedResponse")
        } catch let error as AccountClientError {
            guard case .malformedResponse = error else { Issue.record("got \(error)"); return }
        }
    }

    @Test("Gift authorization and cancellation use only reservation endpoints and preserve the first charge date")
    func giftRequests() async throws {
        defer { AccountMockURLProtocol.handler = nil }
        let client = makeClient()
        func check(_ operation: String, _ fields: [String: String]) throws {
            let request = try #require(AccountMockURLProtocol.requests.first)
            #expect(request.httpMethod == "POST")
            #expect(request.url?.path == "/app/v1/account/gift-purchase/\(operation)")
            let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: String]
            #expect(body == fields)
        }
        respond(200, #"{"setupIntentId":"seti_g","clientSecret":"test_secret","publishableKey":"pk_test"}"#)
        let setup = try await client.startGiftPurchase(sku: "lite_yearly")
        try check("setup", ["sku": "lite_yearly"])
        respond(200, #"{"sku":"lite_yearly","status":"scheduled","startsAt":1900000000}"#)
        let purchase = try await client.confirmGiftPurchase(setupIntentId: setup.setupIntentId)
        try check("confirm", ["setupIntentId": "seti_g"])
        #expect(purchase == .init(sku: "lite_yearly", startsAt: Date(timeIntervalSince1970: 1_900_000_000),
                                  status: .scheduled))
        respond(200, #"{"cancelled":true}"#)
        try await client.cancelGiftPurchase()
        try check("cancel", [:])
    }

    @Test("An unverified reservation and a pending first payment block another purchase")
    func unresolvedGift() async throws {
        defer { AccountMockURLProtocol.handler = nil }
        for status in [AccountSummary.GiftPurchase.Status.unknown, .paymentPending] {
            let gift = #""giftPurchase":{"sku":"pro_monthly","status":"\#(status.rawValue)","startsAt":1900000000},"plan":"#
            respond(200, Self.summaryBody.replacingOccurrences(of: #""plan":"#, with: gift))
            let summary = try await makeClient().fetchSummary()
            let purchase = try #require(summary.giftPurchase)
            #expect(purchase.status == status)
            #expect(purchase.canCancel(at: .distantPast) == (status == .unknown))
            #expect(!purchase.canCancel(at: purchase.startsAt))
            #expect(summary.purchase(planKey: "pro", sku: "pro_monthly") == nil)
        }
    }

    @Test("card confirmation returns retried invoices; an empty invoice PDF counts as none")
    func cardConfirmAndInvoices() async throws {
        respond(200, #"{"paymentMethod":{"brand":"visa","last4":"1111","expMonth":1,"expYear":2030},"retriedInvoices":[{"invoiceId":"in_1","status":"requires_action","amountDue":1000,"currency":"usd","failureCode":null,"clientSecret":"pi_retry_secret"}]}"#)
        defer { AccountMockURLProtocol.handler = nil }
        let retried = try await makeClient().confirmCardSetup(setupIntentId: "seti_1")
        #expect(retried.invoices.first?.status == .requiresAction(clientSecret: "pi_retry_secret"))
        #expect(retried.publishableKey == nil, "card confirmation carries no key; the card form's own key is used")

        respond(200, #"{"items":[{"id":"in_1","number":"SV-0001","status":"paid","billingReason":"subscription_create","currency":"usd","amountDue":1000,"amountPaid":1000,"created":1764633600,"periodStart":1764633600,"periodEnd":1767312000,"invoicePdf":""}],"hasMore":false}"#)
        let invoices = try await makeClient().fetchInvoices(startingAfter: nil)
        #expect(invoices.items.map(\.id) == ["in_1"])
        #expect(invoices.items.first?.invoicePdf == nil)
    }

    @Test("a response missing a field is reported as a contract violation, not silently filled with defaults")
    func malformedSummaryIsReported() async throws {
        respond(200, #"{"plan":{"key":"lite","name":"Lite","source":"paid"}}"#)
        defer { AccountMockURLProtocol.handler = nil }
        do {
            _ = try await makeClient().fetchSummary()
            Issue.record("expected malformedResponse")
        } catch let error as AccountClientError {
            guard case .malformedResponse = error else { Issue.record("got \(error)"); return }
        }
    }

    @Test("a null plan name, source, SKU or interval still decodes, shown as unknown")
    func decodesNullDisplayFields() async throws {
        let body = """
            {"plan":{"key":"lite","name":null,"source":null},
             "credits":{"total":2000,"used":340,"planRemaining":1660,"extraRemaining":0,"remaining":1660,"exhausted":false,"periodStart":1764633600,"nextResetAt":1767312000},
             "features":null,"limits":{"mac_limit":"3"},
             "subscription":{"status":"active","sku":null,"interval":null,"cancelAtPeriodEnd":false,
               "currentPeriodStart":null,"currentPeriodEnd":null,"upgradeOptions":[],"pendingUpgrade":false,
               "paymentMethod":null,"paymentMethodStatus":"unknown"}}
            """
        respond(200, body)
        defer { AccountMockURLProtocol.handler = nil }
        let summary = try await makeClient().fetchSummary()
        #expect(summary.plan == AccountSummary.Plan(key: "lite", name: nil, source: nil))
        #expect(summary.credits.remaining == 1660)
        let subscription = try #require(summary.subscription)
        #expect(subscription.sku == nil)
        #expect(subscription.currentPeriodEnd == nil)
        #expect(subscription.paymentMethod == .unknown, "an unreadable card shows as unknown, never as no card")
        #expect(summary.entitlements.feature(.cloudSync) == .unknown, "null features make every feature unknown")
        #expect(summary.entitlements.limit(.macLimit) == .unknown, "a limit of the wrong type is unknown, not 0")
    }

    @Test("unknown keys are kept for Settings to list by raw name; a mistyped value drops only that entry")
    func entitlementsToleratePerKeyMismatch() async throws {
        let body = Self.summaryBody.replacingOccurrences(
            of: #""features":{"cloud_sync":true,"work_brief":true,"pro_dictation_free":false,"oauth_usable":true}"#,
            with: #""features":{"cloud_sync":true,"work_brief":"yes","future_flag":true,"oauth_usable":1}"#)
        respond(200, body)
        defer { AccountMockURLProtocol.handler = nil }
        let entitlements = try await makeClient().fetchSummary().entitlements
        #expect(entitlements.feature(.cloudSync) == .known(true))
        #expect(entitlements.feature(.workBrief) == .unknown)
        #expect(entitlements.feature(.oauthUsable) == .unknown, "1 is not a boolean")
        #expect(entitlements.features["future_flag"] == true, "unknown backend keys are kept")
        #expect(entitlements.unrecognizedFeatureKeys == ["future_flag"], "settings lists backend features by raw key")
    }

    @Test("plan.source takes paid / gift / manual / free and comes back as is")
    func decodesPlanSources() async throws {
        defer { AccountMockURLProtocol.handler = nil }
        for source in ["paid", "gift", "manual", "free"] {
            respond(200, Self.summaryBody.replacingOccurrences(of: #""source":"paid""#, with: #""source":"\#(source)""#))
            #expect(try await makeClient().fetchSummary().plan.source == source)
        }
    }

    @Test("Checkout, setup and verification forms without a publishable key are unavailable")
    func missingPublishableKeyIsPaymentFormUnavailable() async throws {
        defer { AccountMockURLProtocol.handler = nil }
        respond(200, #"{"uiMode":"elements","sessionId":"cs_test_1","clientSecret":"cs_test_1_secret","publishableKey":null,"expiresAt":1767312000}"#)
        await #expect(throws: AccountClientError.paymentFormUnavailable) {
            try await makeClient().startCheckout(sku: "lite_monthly")
        }
        respond(200, #"{"setupIntentId":"seti_1","clientSecret":"seti_1_secret","publishableKey":null}"#)
        await #expect(throws: AccountClientError.paymentFormUnavailable) { try await makeClient().startCardSetup() }
        await #expect(throws: AccountClientError.paymentFormUnavailable) {
            try await makeClient().startGiftPurchase(sku: "lite_monthly")
        }
        respond(200, #"{"status":"requires_action","clientSecret":"pi_secret","publishableKey":null}"#)
        await #expect(throws: AccountClientError.paymentFormUnavailable) {
            try await makeClient().upgradeSubscription(price: upgradePrice)
        }
    }

    @Test("the checkout result is read from checkout/{sessionId}")
    func checkoutStatusPath() async throws {
        respond(200, #"{"status":"complete"}"#)
        defer { AccountMockURLProtocol.handler = nil }
        let status = try await makeClient().checkoutStatus(sessionId: "cs_test_1")
        #expect(status.isComplete)
        #expect(AccountMockURLProtocol.requests.first?.url?.path == "/app/v1/account/checkout/cs_test_1")
    }

    @Test("cancel and resume send an empty object and read only the status, not the response body")
    func cancelAndResumeSendEmptyBody() async throws {
        let subscription = #"{"subscription":{"status":"active"}}"#
        defer { AccountMockURLProtocol.handler = nil }
        respond(200, subscription)
        try await makeClient().cancelSubscription()
        var request = try #require(AccountMockURLProtocol.requests.first)
        #expect(request.url?.path == "/app/v1/account/subscription/cancel")
        #expect(try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: String] == [:])
        respond(200, subscription)
        try await makeClient().resumeSubscription()
        request = try #require(AccountMockURLProtocol.requests.first)
        #expect(request.url?.path == "/app/v1/account/subscription/resume")
    }

    @Test("confirm without retriedInvoices is a corrupt response, not no unpaid invoices")
    func cardConfirmRequiresRetriedInvoices() async throws {
        respond(200, #"{"paymentMethod":{"brand":"visa","last4":"1111","expMonth":1,"expYear":2030}}"#)
        defer { AccountMockURLProtocol.handler = nil }
        do {
            _ = try await makeClient().confirmCardSetup(setupIntentId: "seti_1")
            Issue.record("expected malformedResponse")
        } catch let error as AccountClientError {
            guard case .malformedResponse = error else { Issue.record("got \(error)"); return }
        }
        let body = try JSONSerialization.jsonObject(
            with: try #require(AccountMockURLProtocol.requests.first?.httpBody)) as? [String: String]
        #expect(body == ["setupIntentId": "seti_1"])
    }

    @Test("invoice paging sends limit and startingAfter; hasMore decides the next-page cursor")
    func invoicesPagination() async throws {
        respond(200, #"{"items":[{"id":"in_21","number":null,"status":"paid","billingReason":null,"currency":"usd","amountDue":1000,"amountPaid":1000,"created":1764633600,"periodStart":1764633600,"periodEnd":1767312000,"invoicePdf":null}],"hasMore":true}"#)
        defer { AccountMockURLProtocol.handler = nil }
        let page = try await makeClient().fetchInvoices(startingAfter: "in_20")
        #expect(page.hasMore)
        #expect(page.nextCursor == "in_21")
        let url = try #require(AccountMockURLProtocol.requests.first?.url)
        #expect(url.path == "/app/v1/account/invoices")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.contains(URLQueryItem(name: "limit", value: "20")))
        #expect(query.contains(URLQueryItem(name: "startingAfter", value: "in_20")))

        respond(200, #"{"items":[{"id":"in_1","number":null,"status":"paid","billingReason":"subscription_cycle","currency":"usd","amountDue":2613,"amountPaid":2613,"created":1764633600,"invoicePdf":null,"planKey":"pro"}],"hasMore":false}"#)
        #expect(try await makeClient().fetchInvoices(startingAfter: nil).items.first?.planKey == "pro")
    }

    @Test("a 401 after the token refresh and retry maps to not signed in")
    func unauthorizedAfterRetryIsNotSignedIn() async throws {
        respond(401, #"{"code":"AUTH_TOKEN_EXPIRED","message":"access token expired"}"#)
        defer { AccountMockURLProtocol.handler = nil }
        await #expect(throws: AccountClientError.notSignedIn) { try await makeClient().fetchSummary() }
        #expect(AccountMockURLProtocol.requests.count == 2, "refresh and retry only once")
    }

    @Test("a failed renewal follows subscription status; back to Free only on the free tier, gift or support keeps it")
    func renewalFailureDependsOnCurrentPlan() async throws {
        defer { AccountMockURLProtocol.handler = nil }
        respond(200, Self.summaryBody)
        #expect(try await makeClient().fetchSummary().renewalFailure == nil, "an active subscription is not a failure")

        let pastDue = Self.summaryBody.replacingOccurrences(of: #""status":"active""#, with: #""status":"past_due""#)
        respond(200, pastDue.replacingOccurrences(of: #""plan":{"key":"lite","name":"Lite","source":"paid"}"#,
                                                 with: #""plan":{"key":"free","name":"Free","source":"free"}"#))
        #expect(try await makeClient().fetchSummary().renewalFailure == .backToFree)

        respond(200, pastDue.replacingOccurrences(of: #""plan":{"key":"lite","name":"Lite","source":"paid"}"#,
                                                 with: #""plan":{"key":"pro","name":"Pro","source":"gift"}"#))
        #expect(try await makeClient().fetchSummary().renewalFailure == .coveredByPlan(name: "Pro", source: "gift"))

        let unpaid = Self.summaryBody.replacingOccurrences(of: #""status":"active""#, with: #""status":"unpaid""#)
        respond(200, unpaid.replacingOccurrences(of: #""plan":{"key":"lite","name":"Lite","source":"paid"}"#,
                                                with: #""plan":{"key":"pro","name":"Pro","source":"manual"}"#))
        #expect(try await makeClient().fetchSummary().renewalFailure == .coveredByPlan(name: "Pro", source: "manual"))
    }

    @Test("a non-Elements checkout session is payment unavailable; embedded checkout never loads")
    func checkoutRequiresElementsSession() async throws {
        defer { AccountMockURLProtocol.handler = nil }
        respond(200, #"{"sessionId":"cs_test_1","clientSecret":"cs_test_1_secret","publishableKey":"pk_test_1","expiresAt":1767312000}"#)
        await #expect(throws: AccountClientError.paymentFormUnavailable) {
            try await makeClient().startCheckout(sku: "lite_monthly")
        }
        respond(200, #"{"uiMode":"embedded","sessionId":"cs_test_1","clientSecret":"cs_test_1_secret","publishableKey":"pk_test_1","expiresAt":1767312000}"#)
        await #expect(throws: AccountClientError.paymentFormUnavailable) {
            try await makeClient().startCheckout(sku: "lite_monthly")
        }
    }

    @Test("retry posts {} to invoices/retry; each invoice's status is one of paid, declined, verify or unknown, and a status outside the set is malformed")
    func retryOpenInvoices() async throws {
        respond(200, #"{"retriedInvoices":[{"invoiceId":"in_1","status":"requires_action","amountDue":2613,"currency":"usd","failureCode":null,"clientSecret":"pi_secret"},{"invoiceId":"in_2","status":"failed","amountDue":1000,"currency":"usd","failureCode":"card_declined","clientSecret":null},{"invoiceId":"in_3","status":"unknown","amountDue":1000,"currency":"usd","failureCode":"retry_in_progress","clientSecret":null},{"invoiceId":"in_4","status":"requires_action","amountDue":1000,"currency":"usd","failureCode":null,"clientSecret":null},{"invoiceId":"in_5","status":"paid","amountDue":1000,"currency":"usd","failureCode":null,"clientSecret":null}],"publishableKey":"pk_test_1"}"#)
        defer { AccountMockURLProtocol.handler = nil }
        let retry = try await makeClient().retryOpenInvoices()
        #expect(retry.invoices.map(\.status) == [.requiresAction(clientSecret: "pi_secret"), .declined, .unknown,
                                                   .unknown, .paid],
                "verification without a secret cannot be done, so its result is unknown")
        #expect(retry.publishableKey == "pk_test_1")
        let request = try #require(AccountMockURLProtocol.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/app/v1/account/invoices/retry")
        respond(200, #"{"retriedInvoices":[{"invoiceId":"in_1","status":"processing","amountDue":1000,"currency":"usd"}],"publishableKey":null}"#)
        do {
            _ = try await makeClient().retryOpenInvoices()
            Issue.record("expected malformedResponse")
        } catch let error as AccountClientError {
            guard case .malformedResponse = error else { Issue.record("got \(error)"); return }
        }
    }

    @Test("saving the billing address posts a camelCase object and returns the saved address")
    func updateBillingAddress() async throws {
        respond(200, #"{"billingAddress":{"line1":"350 5th Ave","line2":null,"city":"New York","state":"NY","postalCode":"10118","country":"US"}}"#)
        defer { AccountMockURLProtocol.handler = nil }
        let address = AccountSummary.BillingAddress(line1: "350 5th Ave", line2: nil, city: "New York", state: "NY",
                                                    postalCode: "10118", country: "US")
        #expect(try await makeClient().updateBillingAddress(address) == address)
        let request = try #require(AccountMockURLProtocol.requests.first)
        #expect(request.url?.path == "/app/v1/account/billing-address")
        let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: String]
        #expect(body == ["line1": "350 5th Ave", "city": "New York", "state": "NY", "postalCode": "10118",
                         "country": "US"])
    }

    @Test("no address status means unknown, not no address; the gift end time is Unix seconds")
    func billingAddressAndGrantEnd() async throws {
        defer { AccountMockURLProtocol.handler = nil }
        respond(200, Self.summaryBody)
        #expect(try await makeClient().fetchSummary().billingAddress == .unknown, "the backend has not sent the field")

        let withAddress = Self.summaryBody.replacingOccurrences(
            of: #""features":"#,
            with: #""billingAddress":{"line1":"350 5th Ave","line2":null,"city":"New York","state":"NY","postalCode":"10118","country":"US"},"billingAddressStatus":"ok","features":"#)
        respond(200, withAddress)
        guard case .known(let address) = try await makeClient().fetchSummary().billingAddress else {
            Issue.record("expected known address")
            return
        }
        #expect(address.postalCode == "10118")

        respond(200, Self.summaryBody.replacingOccurrences(
            of: #""features":"#, with: #""billingAddress":null,"billingAddressStatus":"none","features":"#))
        #expect(try await makeClient().fetchSummary().billingAddress == .none)

        respond(200, Self.summaryBody.replacingOccurrences(
            of: #""plan":{"key":"lite","name":"Lite","source":"paid"}"#,
            with: #""plan":{"key":"pro","name":"Pro","source":"gift","expiresAt":1767312000}"#))
        #expect(try await makeClient().fetchSummary().plan.expiresAt == Date(timeIntervalSince1970: 1_767_312_000))
    }
}
