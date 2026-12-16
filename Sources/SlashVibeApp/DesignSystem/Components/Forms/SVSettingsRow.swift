import SwiftUI

/// Settings row (`.st-row`): the title is followed by small gray description text (same line or next line), with the value and buttons on the right.
/// It draws no divider of its own: the enclosing `SVSettingsRowStack` (an `SVSettingsCard` wraps one) separates it from its neighbors.
struct SVSettingsRow<Leading: View, Trailing: View>: View {
    let title: String
    var hint: String? = nil
    var hintBelow = false
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            leading
            Group {
                if hintBelow {
                    VStack(alignment: .leading, spacing: nightScaled(0)) {
                        Text(title)
                        if let hint { hintText(hint) }
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.sm) {
                        Text(title)
                        if let hint { hintText(hint) }
                    }
                }
            }
            .lineLimit(hintBelow ? nil : 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .font(Typography.body())
        .foregroundStyle(Theme.Colors.textPrimary)
        .padding(.vertical, Theme.Spacing.md)
        .frame(minHeight: nightScaled(50))
        .svSettingsStackRow()
    }

    private func hintText(_ text: String) -> some View {
        Text(text).font(Typography.caption()).foregroundStyle(Theme.Colors.textMuted)
    }
}


extension SVSettingsRow where Leading == EmptyView {
    init(title: String, hint: String? = nil, hintBelow: Bool = false, @ViewBuilder trailing: () -> Trailing) {
        self.init(title: title, hint: hint, hintBelow: hintBelow, leading: { EmptyView() }, trailing: trailing)
    }
}
