import SwiftUI

/// Small segmented switch (Dark / Light in the avatar menu; Monthly / Yearly in the plans dialog).
struct SVSegmented<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    /// The segments share the given width equally (Monthly / Yearly in the plans dialog); by default each hugs its text.
    var fillsWidth = false
    /// A green note after a segment title, such as "2 months free".
    var accents: [Value: String] = [:]

    var body: some View {
        HStack(spacing: nightScaled(0)) {
            ForEach(options, id: \.value) { option in
                Button { selection = option.value } label: {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text(option.title)
                            .foregroundStyle(selection == option.value ? Theme.Colors.textPrimary : Theme.Colors.textMuted)
                        if let accent = accents[option.value] {
                            Text(accent).foregroundStyle(Theme.Colors.logoAccent)
                        }
                    }
                    .font(fillsWidth ? Typography.control(.medium) : Typography.caption())
                    .fixedSize()
                    .padding(.horizontal, Theme.Spacing.sm)
                    .padding(.vertical, fillsWidth ? Theme.Spacing.sm : Theme.Spacing.xxs)
                    .frame(maxWidth: fillsWidth ? .infinity : nil)
                    .background(selection == option.value ? Theme.Colors.nightControl : .clear,
                                in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.svSurface(nightScaled(5)))
                .accessibilityAddTraits(selection == option.value ? .isSelected : [])
            }
        }
        .padding(Theme.Spacing.xxs)
        .background(Theme.Colors.mainBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
    }
}
