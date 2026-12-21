import SlashVibeApplication
import SlashVibeDomain
import SwiftUI

/// Change plan: the top tier (Pro) is the hero, each of its rows showing the current plan's value for comparison;
/// the other paid tiers (Lite) go in the side column; the monthly / yearly switch sits top right; no downgrade is
/// offered.
/// Plan names, highlights, prices and per-tier credits come from `/app/v1/account/catalog`
/// (docs/modules/Account/account-api.md "Catalog"); the summary decides whether a plan can be bought or upgraded to.
struct PlansDialog: View {
    @ObservedObject var account: AccountCoordinator
    let router: ShellRouter
    let onClose: () -> Void

    @State private var interval = "month"
    @State private var busySku: String?
    @State private var actionError: String?
    @State private var addressFor: Action?
    @State private var appeared = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.overlayPresentation) private var presentation

    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    private struct Action: Equatable {
        let title: String
        let plan: AccountCatalog.Plan
        let price: AccountCatalog.Price
        let purchase: AccountSummary.Purchase

        var sku: String { price.sku }
    }

    private var progress: Double { presentation ?? (appeared || reduceMotion ? 1 : 0) }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous) }

    var body: some View {
        content.task {
            async let summary: Void = account.refreshSummary()
            async let catalog: Void = account.refreshCatalog()
            _ = await (summary, catalog)
            let prices = account.snapshot.catalog.value?.plans.flatMap(\.prices) ?? []
            let preferred = account.snapshot.summary.value?.subscription?.interval ?? interval
            interval = prices.contains(where: { $0.interval == preferred }) ? preferred : prices.first?.interval ?? "month"
        }
    }

    @ViewBuilder
    private var content: some View {
        if let action = addressFor {
            BillingAddressDialog(account: account, onClose: { addressFor = nil }) { _ in
                guard addressFor == action, router.overlay == .plans else { return }
                addressFor = nil
                perform(action)
            }
        } else {
            plans
        }
    }

    private var plans: some View {
        SVWindowOverlay {
            GeometryReader { geometry in
                ZStack {
                    Theme.Colors.scrim.ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture(perform: onClose)
                        .opacity(progress)
                    card
                        .frame(width: min(n(1040), geometry.size.width - 48))
                        .foregroundStyle(Theme.Colors.textPrimary)
                        .floatingSurface(shape)
                        .scaleEffect(0.98 + 0.02 * progress)
                        .opacity(progress)
                        .accessibilityElement(children: .contain)
                        .accessibilityAddTraits(.isModal)
                        .onExitCommand(perform: onClose)
                        .background(SVModalEscapeAnchor(onEscape: onClose))
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
        .onAppear {
            guard presentation == nil else { return }
            withAnimation(reduceMotion ? nil : OverlayMotion.dialogIn) { appeared = true }
        }
    }

    @ViewBuilder
    private var card: some View {
        let snapshot = account.snapshot
        if let catalog = snapshot.catalog.value, let hero = catalog.plans.last(where: { !$0.isFree }) {
            let summary = snapshot.summary.value
            let others = catalog.plans.filter { !$0.isFree && $0.key != hero.key }.reversed()
            HStack(alignment: .top, spacing: 0) {
                heroColumn(hero, catalog: catalog, summary: summary)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                Rectangle().fill(Theme.Colors.popoverLine).frame(width: 1)
                VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
                    HStack(alignment: .top) {
                        if catalog.plans.contains(where: { $0.yearly != nil }),
                           catalog.plans.contains(where: { $0.monthly != nil }) {
                            SVSegmented(options: [("month", AppCopy.plansMonthly), ("year", AppCopy.plansYearlyToggle)],
                                        selection: $interval, fillsWidth: true,
                                        accents: AccountDisplay.yearlyMonthsSaved(catalog)
                                            .map { ["year": AppCopy.plansYearlySaves($0)] } ?? [:])
                                .frame(width: n(316))
                        }
                        Spacer(minLength: 0)
                        SVIconButton.close(label: CreatorCopy.close, action: onClose)
                            .padding(.trailing, -6).padding(.top, -6)
                    }
                    ForEach(Array(others), id: \.key) { plan in sideCard(plan, summary: summary) }
                    Spacer(minLength: 0)
                    notes(snapshot.summary)
                }
                .padding(n(36))
                .frame(width: n(420), alignment: .topLeading)
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .trailing, spacing: 0) {
                SVIconButton.close(label: CreatorCopy.close, action: onClose)
                catalogPlaceholder(snapshot.catalog)
            }
            .padding(Theme.Spacing.xxl)
        }
    }

    // MARK: - Hero

    private func heroColumn(_ plan: AccountCatalog.Plan, catalog: AccountCatalog, summary: AccountSummary?) -> some View {
        let price = plan.prices.first { $0.interval == interval }
        return VStack(alignment: .leading, spacing: n(28)) {
            HStack(spacing: Theme.Spacing.sm) {
                PlanBadge(badge: AccountDisplay.badge(name: plan.name, planKey: plan.key), size: 20)
                if isCurrent(plan, summary: summary) {
                    Text(AppCopy.plansCurrent).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                } else if let tag = plan.badge {
                    Text(tag).font(Typography.caption()).foregroundStyle(Theme.Colors.logoAccent)
                }
            }
            priceLine(price, large: true)
            if let summary {
                Text(AccountDisplay.currentBenefits(summary))
                    .font(Typography.caption(.medium)).foregroundStyle(Theme.Colors.logoAccent)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if catalog.plans.allSatisfy({ $0.includesFreeDictation || $0.credits != nil }) {
                creditsBars(catalog, hero: plan)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Theme.Spacing.xl, alignment: .topLeading),
                                     count: 3),
                      alignment: .leading, spacing: Theme.Spacing.lg) {
                ForEach(Array(plan.highlights.enumerated()), id: \.offset) { _, highlight in
                    heroHighlight(highlight, compareTo: summary)
                }
            }
            actionButton(action(for: plan, price: price, summary: summary), primary: true,
                         current: isCurrent(plan, summary: summary))
        }
        .padding(n(48))
        .background(alignment: .topTrailing) { heroSlashes }
    }

    /// Two faint slash strokes as texture in the hero column's top right corner.
    private var heroSlashes: some View {
        GeometryReader { geometry in
            Path { path in
                let width = geometry.size.width
                let height = n(217)
                let bar = n(40)
                let slant = n(85)
                for left in [width - n(118), width - n(18)] {
                    path.move(to: CGPoint(x: left, y: 0))
                    path.addLine(to: CGPoint(x: left + bar, y: 0))
                    path.addLine(to: CGPoint(x: left + bar - slant, y: height))
                    path.addLine(to: CGPoint(x: left - slant, y: height))
                    path.closeSubpath()
                }
            }
            .fill(Theme.Colors.textPrimary.opacity(0.035))
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }


    private func heroHighlight(_ highlight: AccountCatalog.Highlight, compareTo: AccountSummary?) -> some View {
        VStack(alignment: .leading, spacing: n(4)) {
            Text(highlight.key == AccountFeature.proDictationFree.rawValue ? AppCopy.entitlementDictationFree : highlight.text)
                .font(Typography.body(.semibold))
                .foregroundStyle(highlight.included ? Theme.Colors.textPrimary : Theme.Colors.textMuted)
                .strikethrough(!highlight.included)
                .fixedSize(horizontal: false, vertical: true)
            if let compareTo, let key = highlight.key {
                Text(AppCopy.plansCompareTo(compareTo.plan.name ?? AppCopy.planUnknown,
                                            AccountDisplay.currentValue(compareTo, key: key)))
                    .font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, Theme.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { Rectangle().fill(Theme.Colors.popoverLine).frame(height: 1) }
    }

    private func creditsBars(_ catalog: AccountCatalog, hero: AccountCatalog.Plan) -> some View {
        let metered = catalog.plans.filter { !$0.includesFreeDictation }
        let maximum = max(metered.compactMap(\.credits).max() ?? 1, 1)
        return VStack(alignment: .leading, spacing: n(8)) {
            Text(AppCopy.offeredCredits).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
            ForEach(catalog.plans, id: \.key) { plan in
                HStack(spacing: Theme.Spacing.md) {
                    Text(plan.name).font(Typography.caption(.medium))
                        .frame(width: n(76), alignment: .leading)
                    if plan.includesFreeDictation {
                        Spacer()
                        Text(AppCopy.entitlementDictationFree).font(Typography.caption(.medium))
                            .foregroundStyle(Theme.Colors.logoAccent)
                    } else if let credits = plan.credits {
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Theme.Colors.surfaceTint)
                                Capsule().fill(plan.key == hero.key ? Theme.Colors.logoAccent : Theme.Colors.controlTint)
                                    .frame(width: geometry.size.width * CGFloat(credits) / CGFloat(maximum))
                            }
                        }
                        .frame(height: n(5))
                        Text(credits.formatted(.number.locale(AppLocale.resolutionLocale)))
                            .font(Typography.caption(.medium)).monospacedDigit()
                            .frame(width: n(52), alignment: .trailing)
                    }
                }
            }
        }
    }

    // MARK: - Side column

    private func sideCard(_ plan: AccountCatalog.Plan, summary: AccountSummary?) -> some View {
        let price = plan.prices.first { $0.interval == interval }
        let current = isCurrent(plan, summary: summary)
        return VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack {
                PlanBadge(badge: AccountDisplay.badge(name: plan.name, planKey: plan.key), size: 15)
                Spacer(minLength: 0)
                if current {
                    Text(AppCopy.plansCurrent).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                } else if let tag = plan.badge {
                    Text(tag).font(Typography.caption()).foregroundStyle(Theme.Colors.logoAccent)
                }
            }
            priceLine(price, large: false)
            VStack(spacing: 0) {
                if !plan.includesFreeDictation, let credits = plan.credits {
                    sideRow(AppCopy.plansMonthlyCredits, credits.formatted(.number.locale(AppLocale.resolutionLocale)))
                }
                ForEach(Array(plan.highlights.enumerated()), id: \.offset) { _, highlight in
                    sideHighlight(highlight)
                }
            }
            actionButton(action(for: plan, price: price, summary: summary), primary: false, current: current)
        }
    }

    private func sideRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(Theme.Colors.textMuted)
            Spacer(minLength: Theme.Spacing.md)
            Text(value).monospacedDigit()
        }
        .font(Typography.control())
        .padding(.vertical, n(9))
        .overlay(alignment: .top) { Rectangle().fill(Theme.Colors.popoverLine).frame(height: 1) }
    }

    private func sideHighlight(_ highlight: AccountCatalog.Highlight) -> some View {
        Text(highlight.key == AccountFeature.proDictationFree.rawValue ? AppCopy.entitlementDictationFree : highlight.text)
                .font(Typography.control())
            .foregroundStyle(highlight.included ? Theme.Colors.textPrimary : Theme.Colors.textMuted)
            .strikethrough(!highlight.included)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, n(9))
            .overlay(alignment: .top) { Rectangle().fill(Theme.Colors.popoverLine).frame(height: 1) }
    }

    // MARK: - Shared

    private func priceLine(_ price: AccountCatalog.Price?, large: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: n(8)) {
            Text(price.map { AppFormat.money($0.unitAmount, currency: $0.currency) } ?? AppCopy.accountUnavailable)
                .font(large ? Typography.display(.semibold) : Typography.pageTitle(.semibold)).monospacedDigit()
            if let compare = price?.compareAtAmount, let currency = price?.currency {
                Text(AppFormat.money(compare, currency: currency)).strikethrough()
                    .font(Typography.control()).foregroundStyle(Theme.Colors.textMuted)
            }
            if let price {
                Text(suffix(price)).font(Typography.control()).foregroundStyle(Theme.Colors.textMuted)
            }
        }
    }

    /// "/ month"; a yearly price also shows the monthly equivalent (yearly price ÷ 12, rounded to the cent).
    private func suffix(_ price: AccountCatalog.Price) -> String {
        guard price.isYearly else { return AppCopy.plansPerMonth }
        let monthly = AppFormat.money(Int((Double(price.unitAmount) / 12).rounded()), currency: price.currency)
        // l10n-exempt: two localized strings joined by a middle dot
        return "\(AppCopy.plansPerYear) · \(AppCopy.plansYearEquivalent(monthly))"
    }

    @ViewBuilder
    private func actionButton(_ action: Action?, primary: Bool, current: Bool) -> some View {
        Group {
            if let action {
                SVOverlayButton(title: action.title, kind: primary ? .primary : .secondary, height: n(primary ? 48 : 40),
                         isBusy: busySku == action.sku, disabled: busySku != nil, fillsWidth: true) {
                    perform(action)
                }
            } else if current {
                Text(AppCopy.plansCurrentPlan).font(Typography.control(.medium))
                    .foregroundStyle(Theme.Colors.textMuted)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(minHeight: n(primary ? 48 : 40))
    }

    @ViewBuilder
    private func notes(_ load: AccountCoordinator.Load<AccountSummary>) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            if let note = statusNote(load) {
                Text(note).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                if load.value?.subscription?.paymentFailed == true {
                    SVSmallButton(title: AppCopy.paymentChangeCard, kind: .accent, disabled: busySku != nil) {
                        updateCard()
                    }
                }
            }
            if let actionError {
                Text(actionError).font(Typography.caption()).foregroundStyle(Theme.Colors.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(AppCopy.plansFairUseNote).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func catalogPlaceholder(_ load: AccountCoordinator.Load<AccountCatalog>) -> some View {
        HStack(spacing: Theme.Spacing.sm) {
            if case .failed(let error) = load {
                Text(AccountDisplay.reason(error)).font(Typography.body()).foregroundStyle(Theme.Colors.textMuted)
                SVSmallButton(title: AppCopy.tryAgain) { Task { await account.refreshCatalog() } }
            } else if load.value != nil {
                Text(AppCopy.accountUnavailable).font(Typography.body()).foregroundStyle(Theme.Colors.textMuted)
            } else {
                SVBusyIndicator()
                Text(AppCopy.accountLoading).font(Typography.body()).foregroundStyle(Theme.Colors.textMuted)
            }
        }
        .frame(maxWidth: .infinity, minHeight: n(240))
    }

    private func isCurrent(_ plan: AccountCatalog.Plan, summary: AccountSummary?) -> Bool {
        guard let summary, summary.plan.key == plan.key, summary.plan.source != "manual" else { return false }
        return summary.subscription.map { $0.interval == interval } ?? true
    }

    /// The note above the plans: why no purchase button is offered (the summary cannot be read, or renewal payment
    /// has failed), or how to finish an upgrade still waiting for bank verification.
    private func statusNote(_ load: AccountCoordinator.Load<AccountSummary>) -> String? {
        guard let summary = load.value else { return load.error.map(AccountDisplay.reason) ?? AppCopy.accountLoading }
        if summary.giftPurchase != nil { return AccountDisplay.planHint(summary, catalog: account.snapshot.catalog.value) }
        if let failure = summary.renewalFailure {
            return AppCopy.paymentFailedNote(AppCopy.paymentFailedTitle, AccountDisplay.renewalFailureDetail(failure))
        }
        if summary.plan.source == "manual", summary.subscription == nil {
            return summary.plan.expiresAt.map { AppCopy.giftOffer(AppFormat.shortDateTime($0)) }
                ?? AppCopy.planManualEndsUnknown
        }
        if summary.subscription?.pendingUpgrade == true { return AppCopy.plansUpgradeAwaitingVerification }
        return nil
    }

    private func action(for plan: AccountCatalog.Plan, price: AccountCatalog.Price?, summary: AccountSummary?) -> Action? {
        guard let price, let purchase = summary?.purchase(planKey: plan.key, sku: price.sku) else { return nil }
        let title = switch purchase {
        case .checkout: AppCopy.plansGet(plan.name)
        case .reserve: AppCopy.reservePlan(plan.name)
        case .upgrade: AppCopy.plansUpgradeTo(plan.name)
        }
        return Action(title: title, plan: plan, price: price, purchase: purchase)
    }

    /// "Update card" after a failed renewal: the full-window card page replaces this dialog and charges again right
    /// after saving.
    private func updateCard() {
        guard busySku == nil else { return }
        busySku = "card"
        actionError = nil
        Task {
            defer { busySku = nil }
            actionError = await AccountCardUpdate.start(account: account, router: router, recovering: true)
        }
    }

    private func perform(_ action: Action) {
        guard busySku == nil else { return }
        busySku = action.sku
        actionError = nil
        Task {
            defer { busySku = nil }
            do throws(AccountClientError) {
                let step = try await account.preparePurchase(planKey: action.plan.key, sku: action.sku,
                                                             expected: action.purchase)
                guard router.overlay == .plans else { return }
                switch step {
                case .changed: actionError = AppCopy.paymentPlanChanged
                case .billingAddress: addressFor = action
                case .upgrade: router.present(.upgradeConfirm(sku: action.sku))
                case .checkout(let session):
                    router.present(.paymentPage(.checkout(sku: action.sku, sessionId: session.sessionId, form: session.form)))
                case .reserve(let setup, let startsAt):
                    router.present(.paymentPage(.gift(name: action.plan.name, price: action.price,
                                                      startsAt: startsAt, setup: setup)))
                }
            } catch {
                if case .reserve = action.purchase, error == .unavailable,
                   account.snapshot.summary.value?.billingAddress == .unknown {
                    actionError = AppCopy.billingAddressUnknown
                } else if case .reserve = action.purchase, error == .resultUnknown {
                    actionError = AppCopy.giftCheckBilling
                } else {
                    actionError = AccountActionError.message(error)
                }
            }
        }
    }
}
