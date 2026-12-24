import Foundation
import Testing
import SlashVibeApplication
import SlashVibeDomain
@testable import SlashVibeApp

@MainActor
@Suite
struct AccountCheckoutCompletionTests {
    private let form = AccountStripeForm(clientSecret: "setup", publishableKey: "test")

    private func finish(_ request: AccountPaymentPageRequest, client: StubAccountClient) async
        -> (phase: AccountPaymentPhase, messages: [String], verifications: [AccountVerificationRequest]) {
        let coordinator = AccountCoordinator(client: client, activationPollTimeout: .zero)
        let store = AccountStore(coordinator: coordinator, signedIn: true)
        var messages: [String] = []
        var verifications: [AccountVerificationRequest] = []
        let page = AccountCheckoutPage(request: request, account: store, onBack: { Issue.record("Unexpected back") },
                                       onVerify: { verifications.append($0) }, onFinished: { messages.append($0) })
        let phase = await page.finish()
        return (phase, messages, verifications)
    }

    @Test
    func repeatedCompletionAndLateFormEventsCannotResubmitACardChange() async {
        let client = StubAccountClient()
        await client.setRetried(.init(invoices: [.init(status: .unknown, amountDue: 900, currency: "usd")],
                                      publishableKey: nil))
        let request = AccountPaymentPageRequest.cardSetup(setupIntentId: "card", form: form, recovering: true)
        let account = AccountStore(coordinator: AccountCoordinator(client: client), signedIn: true)
        let page = AccountCheckoutPage(request: request, account: account, onBack: { Issue.record("Unexpected back") },
                                       onVerify: { _ in Issue.record("Unexpected verification") },
                                       onFinished: { _ in Issue.record("Unexpected success") })
        var phase = AccountPaymentPhase.loading
        var submissions: [Task<AccountPaymentPhase, Never>] = []
        func send(_ event: AccountStripeFormView.Event) {
            phase.handle(event, onTotals: { _ in Issue.record("Accepted late totals") }) {
                submissions.append(Task { await page.finish() })
            }
        }

        send(.ready)
        send(.complete)
        send(.complete)
        send(.error("late"))
        send(.totals(.init(taxReady: true)))
        #expect(phase == .finishing)
        for submission in submissions { phase = await submission.value }
        send(.ready)
        send(.error("late"))
        send(.complete)
        #expect(phase == .pending(AppCopy.paymentCardUpdatedResultUnknown))
        #expect(submissions.count == 1)
        #expect(await client.cardConfirmations == ["card"])
    }

    @Test(arguments: [true, false])
    func checkoutKeepsTheFormLockedAndOnlyReportsDelayedActivationForACompletedPayment(complete: Bool) async {
        let client = StubAccountClient()
        await client.setCheckout(.success(.init(status: complete ? "complete" : "open")))
        let result = await finish(.checkout(sku: "missing", sessionId: "original", form: form), client: client)
        #expect(result.phase == .pending(complete ? AppCopy.paymentActivationDelayed : AppCopy.paymentResultUnknown))
        #expect(result.phase.locksForm)
        #expect(result.messages.isEmpty)
        #expect(result.verifications.isEmpty)
        #expect(await client.checkedSessions == ["original"])
    }

    enum GiftReply: CaseIterable { case scheduled, differentOffer, unknown, conflict }

    @Test(arguments: GiftReply.allCases)
    func aGiftConfirmationUsesTheOriginalOfferEvenWithNoCatalogAndNoCardRetry(_ reply: GiftReply) async throws {
        let price = try #require(PreviewAccountClient.catalog.price(sku: "lite_monthly")?.price)
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let client = StubAccountClient()
        let expected: AccountPaymentPhase
        switch reply {
        case .scheduled, .differentOffer:
            let sku = reply == .scheduled ? price.sku : "different"
            await client.setGiftConfirmation(.success(.init(sku: sku, startsAt: date, status: .scheduled)))
            expected = reply == .scheduled ? .finishing : .pending(AppCopy.giftCheckBilling)
        case .unknown:
            await client.setGiftConfirmation(.failure(.resultUnknown))
            expected = .pending(AppCopy.giftCheckBilling)
        case .conflict:
            await client.setGiftConfirmation(.failure(.server(status: 409, code: "GIFT_RESERVATION_CONFLICT", message: "")))
            expected = .pending(AppCopy.giftConflict)
        }
        let result = await finish(.gift(name: "Lite", price: price, startsAt: date,
                                        setup: .init(setupIntentId: "gift", form: form)), client: client)
        #expect(result.phase == expected)
        #expect(result.phase.locksForm)
        let messages = reply == .scheduled ? [AppCopy.giftScheduled(AppFormat.shortDateTime(date))] : []
        #expect(result.messages == messages)
        #expect(result.verifications.isEmpty)
        #expect(await client.giftWrites == ["gift"])
        #expect(await client.cardConfirmations.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func aCardChangeShowsBankVerificationOnlyWhenRequestedByTheInvoice(
        recovering: Bool, requiresVerification: Bool
    ) async {
        let client = StubAccountClient()
        if requiresVerification {
            let invoice = AccountRetriedInvoice(status: .requiresAction(clientSecret: "invoice"),
                                                 amountDue: 1_000, currency: "usd")
            await client.setRetried(.init(invoices: [invoice], publishableKey: nil))
        }
        let result = await finish(.cardSetup(setupIntentId: "card", form: form, recovering: recovering), client: client)
        #expect(await client.cardConfirmations == ["card"])
        #expect(result.phase == .finishing)
        let challenge = AccountStripeForm(clientSecret: "invoice", publishableKey: form.publishableKey)
        let verification = AccountVerificationRequest.invoice(form: challenge, othersOutstanding: false)
        #expect(result.verifications == (requiresVerification ? [verification] : []))
        #expect(result.messages == (requiresVerification ? [] : [AppCopy.paymentCardUpdated]))
    }
}
