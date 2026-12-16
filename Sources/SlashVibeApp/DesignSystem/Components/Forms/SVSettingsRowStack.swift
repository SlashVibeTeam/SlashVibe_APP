import SwiftUI

/// A vertical stack of settings rows that owns their dividers: a hairline above every row but the topmost, so there is a
/// line between each pair of adjacent rows and none above the first or below the last, whichever rows a condition leaves
/// out. A row takes part by carrying `svSettingsStackRow()` (`SVSettingsRow` does); anything else in the stack, such as a
/// notice under the row it belongs to, sits between the lines without one of its own.
struct SVSettingsRowStack<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: nightScaled(0)) { content }
            .overlayPreferenceValue(SVSettingsStackRowBoundsKey.self) { rows in
                GeometryReader { proxy in
                    let lines = Self.lines(forRows: rows.map { proxy[$0] })
                    ForEach(lines.indices, id: \.self) { index in
                        Rectangle().fill(Theme.Colors.divider)
                            .frame(width: lines[index].width, height: lines[index].height)
                            .position(x: lines[index].midX, y: lines[index].midY)
                    }
                }
                .allowsHitTesting(false)
            }
            // A stack nested in a row of an outer stack separates its own rows; they are not rows of the outer stack.
            .transformPreference(SVSettingsStackRowBoundsKey.self) { $0 = [] }
    }

    /// One 1pt line along the top edge of every row except the topmost, as wide as that row.
    private static func lines(forRows rows: [CGRect]) -> [CGRect] {
        rows.sorted { $0.minY < $1.minY }.dropFirst().map {
            CGRect(x: $0.minX, y: $0.minY, width: $0.width, height: 1)
        }
    }
}

/// The bounds of the rows inside the nearest `SVSettingsRowStack`, in layout order.
struct SVSettingsStackRowBoundsKey: PreferenceKey {
    static let defaultValue: [Anchor<CGRect>] = []

    static func reduce(value: inout [Anchor<CGRect>], nextValue: () -> [Anchor<CGRect>]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    /// Marks this view as one row of the enclosing `SVSettingsRowStack` (an `SVSettingsCard` wraps one), which then
    /// separates it from its neighboring rows. Outside a stack it draws nothing.
    func svSettingsStackRow() -> some View {
        anchorPreference(key: SVSettingsStackRowBoundsKey.self, value: .bounds) { [$0] }
    }
}
