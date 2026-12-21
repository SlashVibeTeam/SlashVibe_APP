import Foundation
import Testing
import SlashVibeDomain
import SlashVibeApplication
@testable import SlashVibeApp

/// Source: docs/modules/Account/account-api.md, section "Upgrade", and rows "Invoice plan" and "Tier credits and row
/// keys" of "Purchase inside the App".
@MainActor
@Suite
struct AccountPurchaseDisplayTests {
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
        for language in ["zh-Hans", "en"] {
            UserDefaults.standard.set(language, forKey: AppLocale.preferenceKey)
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
