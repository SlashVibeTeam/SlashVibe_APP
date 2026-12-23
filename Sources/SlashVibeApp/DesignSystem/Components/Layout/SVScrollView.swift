import SwiftUI

/// The app's one scroll container. Vertical only: content that does not fit sideways wraps instead.
///
/// - The system scrollers are never drawn, whatever the system "Show scroll bars" setting and macOS version, and
///   take no width.
/// - Each edge that still hides content fades (`SVScrollEdgeFade`).
/// - One thin design-system thumb (`SVScrollThumb`) shows while the content scrolls or the pointer enters, then fades
///   out; its caps are concentric with the corner of the container named by `corner`.
/// - Content that fits neither fades, draws a thumb, nor bounces (the bounce rule needs macOS 13.3).
/// - With scrolling disabled (`.scrollDisabled(true)` above it) there is no thumb and no fade.
/// - With `pinsToEnd` it opens at the end of the content and, while the end is in view, stays there as the content or
///   the viewport changes length; once the user scrolls away from the end it stays put until they scroll back.
/// - If the `NSScrollView` behind it cannot be found, the error is logged and this surface shows the system scrollers.
///
/// The content gets an extra background (the metrics marker): a preference key read from inside the content must
/// reduce with `nextValue() ?? value` or a merge, so the marker's default does not overwrite the content's value.
struct SVScrollView<Content: View>: View {
    private let corner: SVScrollCorner
    private let pinsToEnd: Bool
    private let content: Content
    /// Held by reference without observing it, so a scroll redraws only the thumb and the fade, never this body.
    @State private var metrics = SVScrollMetrics()
    @State private var lostScrollView = false
    @Environment(\.isScrollEnabled) private var isScrollEnabled

    init(corner: SVScrollCorner = .window, pinsToEnd: Bool = false, @ViewBuilder content: () -> Content) {
        self.corner = corner
        self.pinsToEnd = pinsToEnd
        self.content = content()
    }

    var body: some View {
        let drawsChrome = isScrollEnabled && !lostScrollView
        ScrollView(.vertical) {
            content.background(alignment: .topLeading) {
                SVScrollMetricsMarker(metrics: metrics, pinsToEnd: pinsToEnd, onMissingScrollView: { lostScrollView = true })
                    .frame(width: 0, height: 0)
            }
        }
        .scrollIndicators(lostScrollView ? .automatic : .never)
        .scrollsOnlyWhenOverflowing()
        .mask { SVScrollEdgeFade(metrics: metrics, corner: corner, isActive: drawsChrome) }
        .overlay(alignment: .topTrailing) {
            if drawsChrome {
                SVScrollThumb(metrics: metrics, corner: corner)
            }
        }
        .onHover { inside in
            if inside { metrics.pointerEntered() }
        }
    }
}

extension View {
    /// Content that fits does not respond to scrolling and does not bounce; macOS 13.0–13.2 keep the default bounce.
    /// `SVScrollView` applies it itself; a scroll container outside the design system (`KeymapMenuPanel`) applies it
    /// directly.
    @ViewBuilder func scrollsOnlyWhenOverflowing() -> some View {
        if #available(macOS 13.3, *) {
            scrollBounceBehavior(.basedOnSize)
        } else {
            self
        }
    }
}
