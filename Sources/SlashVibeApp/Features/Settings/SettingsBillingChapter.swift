import AppKit
import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

/// Billing: current plan and renewal, payment method, invoices. Data comes from `/app/v1/account/summary`, `/catalog` and
/// `/invoices`; payments and card changes use the in-app Stripe form (docs/modules/Account/account-api.md "Endpoints").
struct SettingsBillingChapter: View {
    @EnvironmentObject private var account: AccountCoordinator
    @EnvironmentObject private var router: ShellRouter
    @State private var busy: String?
    /// The result of the last action, error or not, shown under the card whose button produced it.
    @State private var feedback: (spot: FeedbackSpot, result: AccountCardUpdate.Feedback)?

    /// Where a result is shown: right under the card that holds the button, so it stays next to that button however
    /// long the receipts list grows.
    private enum FeedbackSpot { case renewalFailure, plan, payment, receipts }

    var body: some View {
        let snapshot = account.snapshot
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            if let summary = snapshot.summary.value {
                content(summary, catalog: snapshot.catalog.value, invoices: snapshot.invoices)
            } else {
                SVSettingsGroupLabel(AppCopy.plan)
                SVSettingsCard {
                    SVSettingsRow(title: AppCopy.plan) {
                        Text(AccountDisplay(snapshot).unknownReason ?? AppCopy.accountUnavailable)
                            .foregroundStyle(Theme.Colors.textMuted)
                        if snapshot.summary.error != nil {
                            SVSmallButton(title: AppCopy.tryAgain) { Task { await reload() } }
                        }
                    }
                }
                // The cards are gone while the summary cannot be read; a result still shows, here.
                feedbackLine(nil)
            }
        }
        .task { await reload() }
    }

    private func reload() async {
        async let summary: Void = account.refreshSummary()
        async let catalog: Void = account.refreshCatalog()
        async let invoices: Void = account.refreshInvoices()
        _ = await (summary, catalog, invoices)
    }

    @ViewBuilder
    private func content(_ summary: AccountSummary, catalog: AccountCatalog?,
                         invoices: AccountCoordinator.Load<AccountInvoicePage>) -> some View {
        let subscription = summary.subscription
        if let failure = summary.renewalFailure {
            SVSettingsCard {
                SVSettingsRow(title: AppCopy.paymentFailedTitle,
                              hint: AppCopy.paymentRetryHint(AccountDisplay.renewalFailureDetail(failure)), hintBelow: true) {
                    SVIcon(asset: "V2Alert", size: nightScaled(18)).foregroundStyle(Theme.Colors.error).frame(width: nightScaled(32))
                } trailing: {
                    SVSmallButton(title: AppCopy.paymentChangeCard, disabled: busy != nil) {
                        updateCard(recovering: true, spot: .renewalFailure)
                    }
                    SVSmallButton(title: AppCopy.paymentRetry, kind: .accent, disabled: busy != nil) { retry() }
                }
            }
        }
        // Outside the notice: after a paid retry the notice is gone but its result stays in its place.
        feedbackLine(.renewalFailure)
        SVSettingsGroupLabel(AppCopy.plan)
        SVSettingsCard {
            HStack(spacing: Theme.Spacing.md) {
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    PlanBadge(badge: AccountDisplay.badge(for: summary.plan), size: 16)
                    Text(AccountDisplay.planHint(summary, catalog: catalog))
                        .font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if let purchase = summary.giftPurchase {
                    if purchase.canCancel(at: Date()) {
                        SVSmallButton(title: AppCopy.giftCancel, disabled: busy != nil) {
                            run("gift", spot: .plan) { () async throws(AccountClientError) in
                                let cancelled = try await account.cancelGiftPurchase(purchase)
                                let message = cancelled ? AppCopy.giftCancelled : AppCopy.giftConflict
                                feedback = (.plan, AccountCardUpdate.Feedback(message: message, isError: !cancelled))
                            }
                        }
                    }
                    SVSmallButton(title: AppCopy.giftRefresh, disabled: busy != nil) {
                        run("refresh", spot: .plan) { () async throws(AccountClientError) in await reload() }
                    }
                } else if let subscription {
                    if subscription.cancelAtPeriodEnd {
                        SVSmallButton(title: AppCopy.resumeRenewal, disabled: busy != nil) {
                            changeRenewal("resume", account.resumeSubscription)
                        }
                    } else {
                        Button(AppCopy.cancelRenewal) { changeRenewal("cancel", account.cancelSubscription) }
                            .disabled(busy != nil)
                            .buttonStyle(.svText).font(Typography.control())
                            .foregroundStyle(Theme.Colors.textPrimary)
                    }
                    // After a failed payment paid features stop: settle the bill first; no plan change is offered.
                    if !subscription.upgradeOptions.isEmpty, !subscription.paymentFailed {
                        SVSmallButton(title: AppCopy.changePlan) { router.present(.plans) }
                    }
                } else {
                    SVSmallButton(title: summary.plan.isFree ? AppCopy.upgrade : AppCopy.viewPlans, kind: .accent) {
                        router.present(.plans)
                    }
                }
            }
            .padding(.vertical, Theme.Spacing.md)
            .svSettingsStackRow()
        }
        feedbackLine(.plan)
        if subscription != nil || summary.plan.source == "manual" || summary.giftPurchase != nil {
            SVSettingsGroupLabel(AppCopy.payment)
            SVSettingsCard {
                if let subscription {
                    SVSettingsRow(title: AccountDisplay.cardTitle(subscription),
                                  hint: AccountDisplay.cardExpiry(subscription), hintBelow: true) {
                        rowIcon(asset: "V2Card")
                    } trailing: {
                        SVSmallButton(title: subscription.paymentMethod == .none ? AppCopy.paymentAddCard
                                                                                 : AppCopy.paymentChangeCard,
                                      disabled: busy != nil) {
                            updateCard(recovering: subscription.paymentFailed, spot: .payment)
                        }
                    }
                }
                SVSettingsRow(title: AppCopy.billingAddress, hint: addressHint(summary.billingAddress), hintBelow: true) {
                    rowIcon(asset: "V2MapPin")
                } trailing: {
                    SVSmallButton(title: summary.billingAddress == .none ? AppCopy.billingAddressAdd
                                      : AppCopy.billingAddressEdit,
                                  disabled: busy != nil) { router.present(.billingAddress) }
                }
            }
        }
        feedbackLine(.payment)
        receipts(invoices)
        feedbackLine(.receipts)
    }

    /// The last result when it belongs to `spot`; `nil` shows it wherever it belongs.
    @ViewBuilder
    private func feedbackLine(_ spot: FeedbackSpot?) -> some View {
        if let feedback, spot == nil || feedback.spot == spot {
            Text(feedback.result.message).font(Typography.caption())
                .foregroundStyle(feedback.result.isError ? Theme.Colors.error : Theme.Colors.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func rowIcon(asset: String? = nil, systemName: String? = nil) -> some View {
        Group {
            if let asset {
                SVIcon(asset: asset, size: nightScaled(16))
            } else if let systemName {
                Image(systemName: systemName).font(Typography.symbol(.caption))
            }
        }
        .foregroundStyle(Theme.Colors.inkSecondaryStrong)
        .frame(width: nightScaled(32), height: 22)
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.Colors.nightBorder, lineWidth: 1))
    }

    private func addressHint(_ state: AccountSummary.BillingAddressState) -> String {
        switch state {
        case .known(let address): AppCopy.billingAddressHint(AccountDisplay.addressLine(address))
        case .none: AppCopy.billingAddressNone
        case .unknown: AppCopy.billingAddressUnknown
        }
    }

    @ViewBuilder
    private func receipts(_ invoices: AccountCoordinator.Load<AccountInvoicePage>) -> some View {
        switch invoices {
        case .loaded(let page) where !page.items.isEmpty:
            SVSettingsGroupLabel(AppCopy.receipts)
            SVSettingsCard {
                ForEach(page.items, id: \.id) { invoice in
                    receipt(invoice, catalog: account.snapshot.catalog.value)
                }
                if page.hasMore {
                    SVSettingsRow(title: AppCopy.receiptsOlder) {
                        SVSmallButton(title: AppCopy.receiptsLoadMore, disabled: busy != nil) {
                            run("invoices", spot: .receipts, account.loadMoreInvoices)
                        }
                    }
                }
            }
        case .failed(let error):
            SVSettingsGroupLabel(AppCopy.receipts)
            SVSettingsCard {
                SVSettingsRow(title: AccountDisplay.reason(error)) {
                    SVSmallButton(title: AppCopy.tryAgain) { Task { await account.refreshInvoices() } }
                }
            }
        default:
            EmptyView()
        }
    }

    /// One receipt row: date · description · amount · download; Stripe's English status codes are never shown.
    private func receipt(_ invoice: AccountInvoice, catalog: AccountCatalog?) -> some View {
        let date = AppFormat.fullDate(invoice.created)
        let status = AccountDisplay.receiptStatus(invoice)
        return HStack(spacing: Theme.Spacing.md) {
            Text(date).font(Typography.control()).foregroundStyle(Theme.Colors.textMuted)
                .frame(width: nightScaled(124), alignment: .leading)
            VStack(alignment: .leading, spacing: nightScaled(2)) {
                Text(AccountDisplay.receiptDescription(invoice, catalog: catalog)).font(Typography.control(.medium))
                if let status {
                    Text(status).font(Typography.caption()).foregroundStyle(Theme.Colors.warning)
                }
            }
            Spacer(minLength: Theme.Spacing.md)
            Text(AppFormat.money(AccountDisplay.receiptAmount(invoice), currency: invoice.currency))
                .font(Typography.control(.medium)).monospacedDigit()
            SVIconButton(asset: "V2Download", size: 16, label: AppCopy.downloadReceipt(date)) {
                if let url = invoice.invoicePdf { NSWorkspace.shared.open(url) }
            }
            .disabled(invoice.invoicePdf == nil).opacity(invoice.invoicePdf == nil ? 0.45 : 1)
            .padding(.trailing, -6)
        }
        .padding(.vertical, Theme.Spacing.md)
        .svSettingsStackRow()
    }

    private func updateCard(recovering: Bool, spot: FeedbackSpot) {
        guard busy == nil else { return }
        busy = "card"
        feedback = nil
        Task {
            defer { busy = nil }
            if let message = await AccountCardUpdate.start(account: account, router: router, recovering: recovering) {
                feedback = (spot, AccountCardUpdate.Feedback(message: message, isError: true))
            }
        }
    }

    /// "Retry" after a failed payment: charges the current card again. The result is written under the notice,
    /// success included; a paid retry waits for the summary, so the notice is gone by then. While it waits the page
    /// says the account is being updated, as it does for cancel and resume.
    private func retry() {
        guard busy == nil else { return }
        busy = "retry"
        feedback = (.renewalFailure, AccountCardUpdate.Feedback(message: AppCopy.renewalUpdating, isError: false))
        Task {
            defer { busy = nil }
            let result = await AccountCardUpdate.retry(account: account, router: router)
            feedback = result.map { (.renewalFailure, $0) }
        }
    }

    /// Cancel or resume: the buttons stay locked until the summary shows the change; when the wait runs out the page
    /// says the change is made but not shown yet, neither success nor failure.
    private func changeRenewal(_ key: String, _ operation: @escaping () async throws(AccountClientError) -> Bool) {
        run(key, spot: .plan) { () async throws(AccountClientError) in
            feedback = (.plan, AccountCardUpdate.Feedback(message: AppCopy.renewalUpdating, isError: false))
            feedback = try await operation()
                ? nil
                : (.plan, AccountCardUpdate.Feedback(message: AppCopy.renewalChangeNotShownYet, isError: false))
        }
    }

    private func run(_ key: String, spot: FeedbackSpot,
                     _ operation: @escaping () async throws(AccountClientError) -> Void) {
        guard busy == nil else { return }
        busy = key
        feedback = nil
        Task {
            defer { busy = nil }
            do throws(AccountClientError) {
                try await operation()
            } catch {
                let message = key == "gift" && error == .resultUnknown ? AppCopy.giftCheckBilling : AccountActionError.message(error)
                feedback = (spot, AccountCardUpdate.Feedback(message: message, isError: error != .resultUnknown))
            }
        }
    }
}
