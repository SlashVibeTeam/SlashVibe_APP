import SwiftUI

/// One row of the amount breakdown in the left column of the full-window payment page.
struct AccountPaymentSummaryRow {
    let title: String
    var detail: String?
    var value = ""
    var valueIsError = false
    var emphasized = false
    var muted = false
}

/// Skeleton of the full-window payment page: amount breakdown on a dark left column, payment area on a white right
/// column. Shared by checkout and card change (`AccountCheckoutPage`) and by upgrade (`AccountUpgradePage`).
/// The right-column content fills the whole column and places itself by `AccountStripeFormView.Inset.paymentPage`:
/// the web form of checkout and card change must scroll from anywhere in the column.
struct AccountPaymentPageLayout<Form: View>: View {
    typealias Row = AccountPaymentSummaryRow

    let backTitle: String
    let onBack: () -> Void
    let headline: String
    let bigValue: String
    var bigSuffix: String?
    let rows: [Row]
    let phase: AccountPaymentPhase
    /// Shown while the result is being confirmed (`AccountPaymentPhase.finishing`).
    let finishingMessage: String
    /// While a payment is being settled the page cannot be left: the result is reported on this page.
    var backDisabled = false
    @ViewBuilder let form: Form

    private func n(_ value: CGFloat) -> CGFloat { Theme.Layout.night(value) }

    var body: some View {
        SVWindowOverlay {
            HStack(spacing: 0) {
                summaryColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .background(Theme.Colors.checkoutSummaryFill)
                form
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(Theme.Colors.checkoutFormFill)
            }
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .background(SVModalEscapeAnchor(onEscape: { if !backDisabled { onBack() } }))
        }
    }

    private var summaryColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onBack) {
                HStack(spacing: n(8)) {
                    Image(systemName: "chevron.left").font(Typography.symbol(.caption))
                    Text(backTitle).font(Typography.caption())
                }
                .foregroundStyle(Theme.Colors.checkoutSummaryMuted)
                .contentShape(Rectangle())
            }
            .buttonStyle(.svText)
            .disabled(backDisabled)
            HStack(spacing: n(10)) {
                LogoMark(size: n(26))
                Text(verbatim: "SlashVibe").font(Typography.sectionTitle(.semibold))
            }
            .padding(.top, n(34))
            VStack(alignment: .leading, spacing: n(4)) {
                Text(headline).font(Typography.body()).foregroundStyle(Theme.Colors.checkoutSummaryMuted)
                HStack(alignment: .firstTextBaseline, spacing: n(10)) {
                    Text(bigValue).font(Typography.pageTitle(.semibold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.6)
                    if let bigSuffix {
                        Text(bigSuffix).font(Typography.caption(.medium))
                            .foregroundStyle(Theme.Colors.checkoutSummaryMuted)
                    }
                }
            }
            .padding(.top, n(52))
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    summaryRow(row, last: index == rows.count - 1)
                }
            }
            .padding(.top, n(32))
            AccountPaymentPhaseNote(phase: phase, onDark: true, finishingMessage: finishingMessage)
                .padding(.top, Theme.Spacing.lg)
        }
        .foregroundStyle(Theme.Colors.checkoutSummaryText)
        .frame(width: n(380), alignment: .leading)
        .padding(.top, n(96))
        .padding(.trailing, n(72))
    }

    private func summaryRow(_ row: Row, last: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: n(2)) {
                Text(row.title).font(Typography.control(row.emphasized ? .semibold : .medium))
                    .foregroundStyle(row.muted ? Theme.Colors.checkoutSummaryMuted : Theme.Colors.checkoutSummaryText)
                if let detail = row.detail {
                    Text(detail).font(Typography.caption()).foregroundStyle(Theme.Colors.checkoutSummaryMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Theme.Spacing.md)
            Text(row.value).font(Typography.control(row.emphasized ? .semibold : .medium)).monospacedDigit()
                .foregroundStyle(row.valueIsError ? Theme.Colors.error : Theme.Colors.checkoutSummaryText)
        }
        .padding(.vertical, n(12))
        .overlay(alignment: .bottom) {
            if !last { Rectangle().fill(Theme.Colors.checkoutSummaryLine).frame(height: 1) }
        }
    }
}

extension AccountStripeFormView.Inset {
    /// Where the payment area sits in the right column of the full-window payment page: from the column top, from the
    /// column leading edge, and its width.
    static var paymentPage: Self {
        Self(top: Theme.Layout.night(92), leading: Theme.Layout.night(72), width: Theme.Layout.night(404))
    }
}
