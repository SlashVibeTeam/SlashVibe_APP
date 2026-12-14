#if DEBUG
import SwiftUI

/// The "coming soon" note on a section that shows sample data instead of the backend's, so the sample is never taken
/// for real data. Such previews exist in Debug builds only, and so does this note.
struct SVMockNotice: View {
    let text: String

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Circle().fill(Theme.Colors.warning).frame(width: nightScaled(6), height: 6)
            Text(text)
        }
        .font(Typography.caption())
        .foregroundStyle(Theme.Colors.textMuted)
        .padding(.horizontal, Theme.Spacing.xxl)
    }
}
#endif
