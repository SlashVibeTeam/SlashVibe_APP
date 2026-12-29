import SwiftUI

/// Body of the plugin detail, top to bottom: the device screen preview, the tab bar, and the open tab's content.
/// The preview and the tab bar stay put. The content scrolls inside itself: the caller puts the scroll area where the tab
/// needs it, so there is never one scroll view inside another.
/// The preview is shown in full at the device screen's proportions. When the height cannot fit everything, it is scaled
/// down proportionally and centered, and the content keeps at least `contentMinHeight`.
struct PluginDetailBody<Preview: View, Tabs: View, Content: View>: View {
    /// Minimum height of the open tab's content: on the Output tab, a few log lines and the "View full log" button.
    static var contentMinHeight: CGFloat { nightScaled(100) }

    @ViewBuilder let preview: Preview
    @ViewBuilder let tabs: Tabs
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            // The preview gets its height first: if it fits it fills the panel width, and only if it does not fit is it scaled down proportionally.
            preview
                .frame(maxWidth: .infinity)
                .layoutPriority(1)
            tabs
            content
                .frame(maxWidth: .infinity, minHeight: Self.contentMinHeight, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
