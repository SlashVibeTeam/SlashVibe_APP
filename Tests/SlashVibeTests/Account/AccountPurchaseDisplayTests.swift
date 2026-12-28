import Foundation
import Testing
import SlashVibeDomain
import SlashVibeApplication
@testable import SlashVibeApp

/// Source: docs/modules/Account/account-api.md, section "Upgrade", rows "Invoice plan" and "Tier credits and row
/// keys" of "Purchase inside the App", and row "checkout" of the mode table in "Stripe form".
@MainActor
@Suite
struct AccountPurchaseDisplayTests {
    private let form = AccountStripeForm(clientSecret: "test", publishableKey: "test")

    @Test
    func checkoutFollowsPriceAndTaxUpdatesWithoutInventingMissingAmounts() {
        let request = AccountPaymentPageRequest.checkout(sku: "pro_yearly", sessionId: "session", form: form)
        var snapshot = AccountCoordinator.Snapshot()
        let missing = AccountCheckoutDisplay(request, snapshot: snapshot)
        #expect(missing.bigValue == AppCopy.accountUnavailable)
        #expect(missing.bigSuffix == nil)
        #expect(missing.formCopy.footnote == AppCopy.checkoutFootnoteNoInterval)
        #expect(missing.rows.first?.title == AppCopy.checkoutPlanMissing)

        snapshot.catalog = .loaded(PreviewAccountClient.catalog)
        let offer = AccountCheckoutDisplay(request, snapshot: snapshot)
        #expect(request.stripe.mode == .checkout)
        #expect(offer.bigSuffix == AppCopy.checkoutPerYear)
        #expect(offer.formCopy.footnote == AppCopy.checkoutFootnoteYearly)
        #expect(offer.rows.last?.value == AppCopy.checkoutTaxPending)

        var totals = AccountStripeFormView.Totals(currency: "usd", subtotal: 21_000, taxReady: true)
        let incomplete = AccountCheckoutDisplay(request, snapshot: snapshot, totals: totals)
        #expect(incomplete.rows.map(\.value) == [AppFormat.money(21_000, currency: "usd"),
                                                AppCopy.accountUnavailable, AppCopy.accountUnavailable])
        totals.tax = 1_050
        totals.total = 22_050
        totals.taxName = "VAT"
        totals.taxPercentage = 5
        let priced = AccountCheckoutDisplay(request, snapshot: snapshot, totals: totals)
        #expect(priced.rows.map(\.value) == [AppFormat.money(21_000, currency: "usd"),
                                            AppFormat.money(1_050, currency: "usd"),
                                            AppFormat.money(22_050, currency: "usd")])
        #expect(priced.rows.contains { $0.title == AppCopy.checkoutTaxNamed("VAT " + AccountDisplay.percent(5)) })
    }

    @Test("Checkout with no tax to collect reads plain tax and zero, never a rate beside zero; other amounts are unchanged",
          .bug(id: "checkout-zero-tax-shows-rate", "Checkout showed a tax rate beside a tax amount of zero"),
          arguments: [("VAT", 20.0), ("Sales tax", 8.875)])
    func checkoutShowsATaxRateOnlyWhereTaxIsNotZero(name: String, percentage: Double) {
        let request = AccountPaymentPageRequest.checkout(sku: "pro_yearly", sessionId: "session", form: form)
        var snapshot = AccountCoordinator.Snapshot()
        snapshot.catalog = .loaded(PreviewAccountClient.catalog)
        var totals = AccountStripeFormView.Totals(currency: "usd", subtotal: 21_000, tax: 0, total: 21_000,
                                                  taxName: name, taxPercentage: percentage, taxReady: true)
        let untaxed = AccountCheckoutDisplay(request, snapshot: snapshot, totals: totals).rows
        #expect(untaxed.map(\.value) == [AppFormat.money(21_000, currency: "usd"),
                                         AppFormat.money(0, currency: "usd"),
                                         AppFormat.money(21_000, currency: "usd")])
        #expect(untaxed[1].title == AppCopy.checkoutTax)

        let namedTitle = AppCopy.checkoutTaxNamed("\(name) \(AccountDisplay.percent(percentage))")
        totals.tax = 1_050
        let taxed = AccountCheckoutDisplay(request, snapshot: snapshot, totals: totals).rows
        #expect(taxed[1].title == namedTitle)
        #expect(taxed[1].value == AppFormat.money(1_050, currency: "usd"))

        totals.tax = nil
        let unreadable = AccountCheckoutDisplay(request, snapshot: snapshot, totals: totals).rows
        #expect(unreadable[1].title == namedTitle)
        #expect(unreadable[1].value == AppCopy.accountUnavailable)
    }

    @Test
    func aReservationKeepsTheSelectedOfferAndPromisesNoChargeToday() throws {
        let price = try #require(PreviewAccountClient.catalog.price(sku: "lite_monthly")?.price)
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let request = AccountPaymentPageRequest.gift(name: "Lite", price: price, startsAt: date,
                                                     setup: .init(setupIntentId: "gift", form: form))
        let display = AccountCheckoutDisplay(request, snapshot: .init())
        #expect(request.stripe.mode == .setup)
        #expect(display.backTitle == AppCopy.checkoutBackToPlans)
        #expect(display.formCopy.submitLabel == AppCopy.giftAuthorize)
        #expect(display.bigValue == AccountDisplay.listPrice(price))
        #expect(display.rows.first?.value == AppFormat.shortDateTime(date))
        #expect(display.rows.last?.value == AppFormat.money(0, currency: price.currency))
    }

    @Test
    func onlyRenewalRecoveryOffersToPayOnCardSaveAndLeavesTheAmountToTheServer() async throws {
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }
        var snapshot = AccountCoordinator.Snapshot()
        snapshot.catalog = .loaded(PreviewAccountClient.catalog)
        snapshot.summary = .loaded(try await PreviewAccountClient(defaults: defaults).fetchSummary())
        let changeRequest = AccountPaymentPageRequest.cardSetup(setupIntentId: "change", form: form, recovering: false)
        let change = AccountCheckoutDisplay(changeRequest, snapshot: snapshot)
        #expect(changeRequest.stripe.mode == .setup)
        #expect(change.backTitle == AppCopy.checkoutBackToBilling)
        #expect(change.formCopy.submitLabel == AppCopy.cardSave)
        #expect(change.rows.last?.value == AppFormat.money(0, currency: "usd"))
        #expect(change.finishingMessage == AppCopy.cardSaving)

        let retryRequest = AccountPaymentPageRequest.cardSetup(setupIntentId: "retry", form: form, recovering: true)
        let recovery = AccountCheckoutDisplay(retryRequest, snapshot: snapshot)
        #expect(retryRequest.stripe.mode == .setup)
        #expect(recovery.formCopy.submitLabel == AppCopy.cardSaveAndPay)
        #expect(recovery.bigValue == "Pro")
        #expect(recovery.rows.first?.valueIsError == true)
        #expect(recovery.rows.last?.title == AppCopy.cardRecoverOnSave)
        #expect(recovery.finishingMessage == AppCopy.paymentConfirming)
    }

    private func invoice(status: String, reason: String?, planKey: String?) -> AccountInvoice {
        AccountInvoice(id: "in_1", status: status, billingReason: reason, currency: "usd",
                       amountDue: 2_613, amountPaid: status == "paid" ? 2_613 : 0,
                       created: Date(timeIntervalSince1970: 1_764_633_600), invoicePdf: nil, planKey: planKey)
    }

    @Test("Credit-free dictation stays available at zero and comparisons use the active limits",
          .bug(id: "dictation-free-empty-balance", "The sidebar warned of exhausted dictation credits"))
    func freeDictationAtZero() {
        let summary = AccountSummary(
            plan: .init(key: "lite", name: "Lite", source: "paid"),
            credits: .init(total: 75, used: 75, planRemaining: 0, extraRemaining: 0, remaining: 0,
                           exhausted: true, periodStart: .distantPast, nextResetAt: .distantFuture),
            subscription: nil,
            entitlements: .init(features: ["pro_dictation_free": true], limits: ["mac_limit": 7]))
        var snapshot = AccountCoordinator.Snapshot()
        snapshot.summary = .loaded(summary)
        let display = AccountDisplay(snapshot)
        #expect(display.creditsOut == nil)
        #expect(display.creditsLabel.contains(AppCopy.entitlementDictationFree))
        #expect(AccountDisplay.currentBenefits(summary).contains(AppCopy.currentAllowance("Lite", "75")))
        #expect(AccountDisplay.currentValue(summary, key: "mac_limit") == AppCopy.entitlementMacLimitValue(7))
        #expect(AccountDisplay.currentValue(summary, key: "cloud_sync") == AppCopy.accountUnavailable)
        #expect(PreviewAccountClient.catalog.plan(key: "pro")?.includesFreeDictation == true)
        #expect(PreviewAccountClient.catalog.plan(key: "lite")?.includesFreeDictation == false)
    }

    @Test("A receipt reads billing reason plus plan, hides Stripe's raw status, and guesses no plan without planKey")
    func receiptsHideStripeCodes() {
        let catalog = PreviewAccountClient.catalog
        let renewal = invoice(status: "paid", reason: "subscription_cycle", planKey: "pro")
        #expect(AccountDisplay.receiptDescription(renewal, catalog: catalog) == AppCopy.receiptRenewal("Pro"))
        #expect(AccountDisplay.receiptStatus(renewal) == nil)
        let unpaid = invoice(status: "open", reason: "subscription_cycle", planKey: nil)
        #expect(AccountDisplay.receiptDescription(unpaid, catalog: catalog) == AppCopy.receiptRenewalNoPlan)
        #expect(AccountDisplay.receiptStatus(unpaid) == AppCopy.receiptUnpaid)
        #expect(AccountDisplay.receiptAmount(unpaid) == 2_613, "An unpaid receipt shows the amount due, not 0")
        #expect(AccountDisplay.receiptStatus(invoice(status: "weird", reason: nil, planKey: nil))
                == AppCopy.receiptStatusUnknown)
    }

    @Test("Billing amounts and dates read right in both UI languages: US dollars as $ (not US$) without needless decimals, and a date in another year carries its year, except the credits reset",
          .bug(id: "zh-money-us-dollar-prefix", "The Chinese UI showed US$24 where the design and English UI show $24"),
          .bug(id: "yearly-renewal-date-without-year", "A yearly plan showed its renewal a year out as month and day only, reading like a date just past"))
    func billingMoneyAndDatesRead() throws {
        let saved = UserDefaults.standard.object(forKey: AppLocale.preferenceKey)
        defer { UserDefaults.standard.set(saved, forKey: AppLocale.preferenceKey) }
        // Mid-year dates, so no time zone moves either one across a year boundary.
        let now = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12)))
        let nextYear = try #require(Calendar.current.date(from: DateComponents(year: 2027, month: 6, day: 15, hour: 12)))
        let sameYear = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 7, day: 15, hour: 12)))
        // Read in December, the next credits reset falls in January of the next year and still shows no year.
        let januaryReset = try #require(Calendar.current.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 12, minute: 52)))
        let request = AccountPaymentPageRequest.checkout(sku: "pro_monthly", sessionId: "session", form: form)
        var snapshot = AccountCoordinator.Snapshot()
        snapshot.catalog = .loaded(PreviewAccountClient.catalog)
        for language in ["zh-Hans", "en"] {
            UserDefaults.standard.set(language, forKey: AppLocale.preferenceKey)
            let display = AccountCheckoutDisplay(request, snapshot: snapshot)
            #expect(display.formCopy.footnote == AppCopy.checkoutFootnoteMonthly)
            #expect(display.bigSuffix == AppCopy.checkoutPerMonth)
            #expect(AppFormat.money(2_400, currency: "usd") == "$24")
            #expect(AppFormat.money(2_613, currency: "usd") == "$26.13")
            #expect(AppFormat.shortDateTime(nextYear, now: now).contains("2027"))
            #expect(AppFormat.shortDate(nextYear, now: now).contains("2027"))
            #expect(!AppFormat.shortDateTime(sameYear, now: now).contains("2026"))
            #expect(!AppFormat.monthDayTime(januaryReset).contains("2027"))
        }
    }

    @Test("The upgrade page shows the bound card with brand, last four and expiry; an unreadable card says temporarily unavailable, shows no expiry and invents no number")
    func upgradeShowsSavedCard() {
        func subscription(_ card: AccountSummary.PaymentMethodState) -> AccountSummary.Subscription {
            AccountSummary.Subscription(status: "active", sku: "lite_monthly", interval: "month",
                                        cancelAtPeriodEnd: false, currentPeriodStart: nil, currentPeriodEnd: nil,
                                        upgradeOptions: ["lite_yearly"], pendingUpgrade: false, paymentMethod: card)
        }
        let visa = subscription(.known(.init(brand: "visa", last4: "4242", expMonth: 8, expYear: 2028)))
        #expect(AccountDisplay.cardTitle(visa) == "Visa •••• 4242")
        #expect(AccountDisplay.cardExpiry(visa) == AppCopy.expires("08/28"))

        let unknown = subscription(.unknown)
        #expect(AccountDisplay.cardTitle(unknown) == AppCopy.paymentCardUnknown)
        #expect(AccountDisplay.cardExpiry(unknown) == nil)
        #expect(AccountDisplay.cardTitle(subscription(.none)) == AppCopy.cardNoCardYet)
    }

    @Test("After a failed renewal the plan hint reads \"<paid plan> paused until charged\", not a renewal date",
          .bug(id: "billing-failed-plan-shows-renewal", "Back on Free after a failed charge, the plan card said $24/mo"))
    func failedRenewalPlanHint() {
        let now = Date(timeIntervalSince1970: 1_764_633_600)
        let subscription = AccountSummary.Subscription(
            status: "past_due", sku: "pro_monthly", interval: "month", cancelAtPeriodEnd: false,
            currentPeriodStart: now, currentPeriodEnd: now.addingTimeInterval(30 * 86_400),
            upgradeOptions: ["pro_yearly"], pendingUpgrade: false, paymentMethod: .none)
        let summary = AccountSummary(
            plan: .init(key: "free", name: "Free", source: "free"),
            credits: .init(total: 200, used: 0, planRemaining: 200, extraRemaining: 0,
                          remaining: 200, exhausted: false, periodStart: now, nextResetAt: now),
            subscription: subscription, entitlements: AccountEntitlements(features: [:], limits: [:]))
        #expect(AccountDisplay.planHint(summary, catalog: PreviewAccountClient.catalog)
                == AppCopy.planPausedUntilCharged("Pro"))
        #expect(AccountDisplay.planHint(summary, catalog: nil) == AppCopy.planPausedUntilCharged(AppCopy.planUnknown))
    }

    @Test("Plans dialog shows \"save N months\" only when every paid tier saves the same whole months yearly")
    func yearlyMonthsSaved() {
        #expect(AccountDisplay.yearlyMonthsSaved(PreviewAccountClient.catalog) == 2)
        func plan(_ key: String, monthly: Int, yearly: Int) -> AccountCatalog.Plan {
            .init(key: key, name: key, badge: nil, highlights: [], prices: [
                .init(sku: "\(key)_m", interval: "month", currency: "usd", unitAmount: monthly, compareAtAmount: nil),
                .init(sku: "\(key)_y", interval: "year", currency: "usd", unitAmount: yearly, compareAtAmount: nil),
            ])
        }
        #expect(AccountDisplay.yearlyMonthsSaved(.init(plans: [plan("a", monthly: 1_000, yearly: 10_000),
                                                              plan("b", monthly: 2_400, yearly: 21_600)])) == nil)
        #expect(AccountDisplay.yearlyMonthsSaved(.init(plans: [plan("a", monthly: 1_000, yearly: 10_500)])) == nil)
    }
}
