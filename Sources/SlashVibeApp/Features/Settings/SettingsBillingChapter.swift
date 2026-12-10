import AppKit
import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

/// Billing: current plan and renewal, payment method, invoices. Data comes from `/v1/account/summary`, `/catalog` and
/// `/invoices`; payments and card changes use the in-app Stripe form (docs/modules/Account/account-api.md "Endpoints").
struct SettingsBillingChapter: View {
    @EnvironmentObject private var account: AccountCoordinator
    @EnvironmentObject private var router: ShellRouter
    @State private var busy: String?
    @State private var actionError: String?
    /// A result that is not an error (a retry that charged successfully, etc.).
    @State private var actionNote: String?

    var body: some View {
        let snapshot = account.snapshot
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            if let summary = snapshot.summary.value {
                content(summary, catalog: snapshot.catalog.value, invoices: snapshot.invoices)
            } else {
                SVSettingsGroupLabel(AppCopy.plan)
                SVSettingsCard {
                    SVSettingsRow(title: AppCopy.plan, showsDivider: false) {
                        Text(AccountDisplay(snapshot).unknownReason ?? AppCopy.accountUnavailable)
                            .foregroundStyle(Theme.Colors.textMuted)
                        if snapshot.summary.error != nil {
                            SVSmallButton(title: AppCopy.tryAgain) { Task { await reload() } }
                        }
                    }
                }
            }
            if let actionError {
                Text(actionError).font(Typography.caption()).foregroundStyle(Theme.Colors.error)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let actionNote {
                Text(actionNote).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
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
                              hint: AppCopy.paymentRetryHint(AccountDisplay.renewalFailureDetail(failure)), hintBelow: true,
                              showsDivider: false) {
                    SVIcon(asset: "V2Alert", size: nightScaled(18)).foregroundStyle(Theme.Colors.error).frame(width: nightScaled(32))
                } trailing: {
                    SVSmallButton(title: AppCopy.paymentChangeCard, disabled: busy != nil) { updateCard(recovering: true) }
                    SVSmallButton(title: AppCopy.paymentRetry, kind: .accent, disabled: busy != nil) { retry() }
                }
            }
        }
        SVSettingsGroupLabel(AppCopy.plan)
        SVSettingsCard {
            HStack(spacing: Theme.Spacing.md) {
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    PlanBadge(badge: AccountDisplay.badge(for: summary.plan), size: 16)
                    Text(AccountDisplay.planHint(summary, catalog: catalog))
                        .font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                }
                Spacer()
                if let subscription {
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
        }
        if let subscription {
            SVSettingsGroupLabel(AppCopy.payment)
            SVSettingsCard {
                SVSettingsRow(title: AccountDisplay.cardTitle(subscription),
                              hint: AccountDisplay.cardExpiry(subscription), hintBelow: true) {
                    rowIcon(asset: "V2Card")
                } trailing: {
                    SVSmallButton(title: subscription.paymentMethod == .none ? AppCopy.paymentAddCard
                                                                             : AppCopy.paymentChangeCard,
                                  disabled: busy != nil) { updateCard(recovering: subscription.paymentFailed) }
                }
                SVSettingsRow(title: AppCopy.billingAddress, hint: addressHint(summary.billingAddress), hintBelow: true,
                              showsDivider: false) {
                    rowIcon(asset: "V2MapPin")
                } trailing: {
                    SVSmallButton(title: summary.billingAddress == .none ? AppCopy.billingAddressAdd
                                      : AppCopy.billingAddressEdit,
                                  disabled: busy != nil) { router.present(.billingAddress) }
                }
            }
        }
        receipts(invoices)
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
                ForEach(Array(page.items.enumerated()), id: \.element.id) { index, invoice in
                    receipt(invoice, catalog: account.snapshot.catalog.value,
                            last: index == page.items.count - 1 && !page.hasMore)
                }
                if page.hasMore {
                    SVSettingsRow(title: AppCopy.receiptsOlder, showsDivider: false) {
                        SVSmallButton(title: AppCopy.receiptsLoadMore, disabled: busy != nil) {
                            run("invoices", account.loadMoreInvoices)
                        }
                    }
                }
            }
        case .failed(let error):
            SVSettingsGroupLabel(AppCopy.receipts)
            SVSettingsCard {
                SVSettingsRow(title: AccountDisplay.reason(error), showsDivider: false) {
                    SVSmallButton(title: AppCopy.tryAgain) { Task { await account.refreshInvoices() } }
                }
            }
        default:
            EmptyView()
        }
    }

    /// One receipt row: date · description · amount · download; Stripe's English status codes are never shown.
    private func receipt(_ invoice: AccountInvoice, catalog: AccountCatalog?, last: Bool) -> some View {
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
        .overlay(alignment: .bottom) { if !last { Rectangle().fill(Theme.Colors.popoverLine).frame(height: 1) } }
    }

    private func updateCard(recovering: Bool) {
        guard busy == nil else { return }
        busy = "card"
        actionError = nil
        actionNote = nil
        Task {
            defer { busy = nil }
            actionError = await AccountCardUpdate.start(account: account, router: router, recovering: recovering)
        }
    }

    /// "Retry" after a failed payment: charges the current card again. The result is written on the page, success
    /// included (the failure card disappears when the summary refreshes).
    private func retry() {
        guard busy == nil else { return }
        busy = "retry"
        actionError = nil
        actionNote = nil
        Task {
            defer { busy = nil }
            guard let feedback = await AccountCardUpdate.retry(account: account, router: router) else { return }
            if feedback.isError { actionError = feedback.message } else { actionNote = feedback.message }
        }
    }

    /// Cancel or resume: the buttons stay locked until the summary shows the change; when the wait runs out the page
    /// says the change is made but not shown yet, neither success nor failure.
    private func changeRenewal(_ key: String, _ operation: @escaping () async throws(AccountClientError) -> Bool) {
        run(key) { () async throws(AccountClientError) in
            actionNote = AppCopy.renewalUpdating
            actionNote = try await operation() ? nil : AppCopy.renewalChangeNotShownYet
        }
    }

    private func run(_ key: String, _ operation: @escaping () async throws(AccountClientError) -> Void) {
        guard busy == nil else { return }
        busy = key
        actionError = nil
        actionNote = nil
        Task {
            defer { busy = nil }
            do throws(AccountClientError) {
                try await operation()
            } catch {
                actionNote = nil
                actionError = AccountActionError.message(error)
            }
        }
    }
}
