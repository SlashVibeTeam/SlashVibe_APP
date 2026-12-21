import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

/// The upgrade page shares the first purchase layout. The right column
/// takes no card entry. It shows the bound card (brand, last four, expiry), and the card is charged the difference
/// only after "Confirm upgrade". Card details come from the summary's `subscription.paymentMethod`
/// (docs/modules/Account/account-api.md "Upgrade"); the app stores no card number.
/// The copy states the proration rule and shows no amount or renewal date: the backend offers no preview of the
/// prorated charge (account-api.md "Upgrade" and "Backend rules").
struct AccountUpgradePage: View {
    let sku: String
    @ObservedObject var account: AccountCoordinator
    let onBack: () -> Void
    let onVerify: (AccountVerificationRequest) -> Void
    let onFinished: (String) -> Void

    @State private var busy = false
    @State private var actionError: String?

    private typealias Row = AccountPaymentSummaryRow

    private var target: (plan: AccountCatalog.Plan, price: AccountCatalog.Price)? {
        account.snapshot.catalog.value?.price(sku: sku)
    }

    private var subscription: AccountSummary.Subscription? { account.snapshot.summary.value?.subscription }

    var body: some View {
        AccountPaymentPageLayout(backTitle: AppCopy.checkoutBackToPlans, onBack: onBack,
                                 headline: AppCopy.plansUpgradeTo(target?.plan.name ?? AppCopy.planUnknown),
                                 bigValue: target.map { AccountDisplay.listPrice($0.price) }
                                     ?? AppCopy.accountUnavailable,
                                 bigSuffix: target.map { $0.price.isYearly ? AppCopy.checkoutPerYear : AppCopy.checkoutPerMonth },
                                 rows: rows, phase: .ready, finishingMessage: AppCopy.paymentActivating,
                                 backDisabled: busy) {
            cardColumn
        }
    }

    // MARK: - Right column: the bound card

    private var cardColumn: some View {
        let inset = AccountStripeFormView.Inset.paymentPage
        let price = target?.price
        let eligible = target.flatMap { offer in
            account.snapshot.summary.value?.purchase(planKey: offer.plan.key, sku: sku)
        } == .upgrade
        return VStack(alignment: .leading, spacing: 0) {
            Text(AppCopy.upgradeFormTitle).font(Typography.sectionTitle(.semibold))
                .foregroundStyle(Theme.Colors.checkoutFormText)
            savedCard.padding(.top, Theme.Spacing.lg)
            SVButton(title: AppCopy.upgradeConfirm, variant: .primary, height: 44, fillsWidth: true, isBusy: busy,
                     disabled: price == nil || !eligible) { if let price { confirm(price) } }
                .padding(.top, Theme.Spacing.xl)
            if let actionError {
                Text(actionError).font(Typography.control()).foregroundStyle(Theme.Colors.error)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Theme.Spacing.md)
            }
            Text(AppCopy.upgradeFootnote).font(Typography.caption()).foregroundStyle(Theme.Colors.checkoutFormMuted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, Theme.Spacing.md)
        }
        .frame(width: inset.width, alignment: .leading)
        .padding(.leading, inset.leading)
        .padding(.top, inset.top)
    }

    /// Drawn like a filled-in card field: brand and last four on the left, expiry on the right. When the card cannot
    /// be read it says so ("temporarily unavailable") and invents no number.
    private var savedCard: some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: "creditcard").font(Typography.symbol(.body))
                .foregroundStyle(Theme.Colors.checkoutFormMuted)
            Text(AccountDisplay.cardTitle(subscription)).font(Typography.control(.medium)).monospacedDigit()
                .foregroundStyle(subscription?.paymentMethod.card == nil ? Theme.Colors.checkoutFormMuted
                                                                          : Theme.Colors.checkoutFormText)
            Spacer(minLength: Theme.Spacing.md)
            if let expiry = AccountDisplay.cardExpiry(subscription) {
                Text(expiry).font(Typography.caption()).monospacedDigit()
                    .foregroundStyle(Theme.Colors.checkoutFormMuted)
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .frame(height: 44)
        .overlay(RoundedRectangle(cornerRadius: nightScaled(8), style: .continuous)
            .stroke(Theme.Colors.checkoutFormLine, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    // MARK: - Left column

    private var rows: [Row] {
        guard let (plan, price) = target else {
            return [Row(title: AppCopy.checkoutPlanMissing, muted: true)]
        }
        return [
            // l10n-exempt: product name plus plan name
            Row(title: "SlashVibe \(plan.name)",
                detail: price.isYearly ? AppCopy.checkoutBilledYearly : AppCopy.checkoutBilledMonthly,
                value: AppFormat.money(price.unitAmount, currency: price.currency)),
            Row(title: AppCopy.upgradeCreditsRow, value: creditsValue(plan)),
            Row(title: AppCopy.upgradeThenRow, value: thenValue(price)),
            Row(title: AppCopy.upgradeDifference, detail: AppCopy.upgradeDifferenceValue, emphasized: true),
        ]
    }

    private func creditsValue(_ plan: AccountCatalog.Plan) -> String {
        if plan.includesFreeDictation {
            return AppCopy.entitlementDictationFree
        }
        guard let credits = plan.credits else { return AppCopy.upgradeCreditsByPlan(plan.name) }
        return AppCopy.upgradeCreditsValue(plan.name, credits.formatted(.number.locale(AppLocale.resolutionLocale)))
    }

    /// Renewal afterwards: the price excludes tax (computed from the billing address). The backend sets the renewal
    /// date when it upgrades, so none is shown.
    private func thenValue(_ price: AccountCatalog.Price) -> String {
        let amount = AppFormat.money(price.unitAmount, currency: price.currency)
        return AppCopy.pricePlusTax(price.isYearly ? AppCopy.priceYearly(amount) : AppCopy.priceMonthly(amount))
    }

    private func confirm(_ price: AccountCatalog.Price) {
        guard !busy else { return }
        busy = true
        actionError = nil
        Task {
            defer { busy = false }
            do throws(AccountClientError) {
                switch try await account.upgradeSubscription(price: price) {
                case .upgraded: onFinished(AppCopy.paymentSucceeded)
                case .requiresAction(let form): onVerify(.upgrade(sku: sku, form: form))
                case .failed: actionError = AppCopy.paymentUpgradeFailed
                }
            } catch {
                actionError = AccountActionError.message(error)
            }
        }
    }
}
