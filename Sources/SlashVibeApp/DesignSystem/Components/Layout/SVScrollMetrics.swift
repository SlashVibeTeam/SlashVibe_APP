import AppKit
import Combine

/// The scroll position of one `SVScrollView`, read from the `NSScrollView` behind it by `SVScrollMetricsMarker`.
/// Only the thumb and the edge fade observe it, so a scroll redraws those two and never the page body.
///
/// macOS 13 has no public SwiftUI API that sets an arbitrary scroll offset (`scrollPosition` needs macOS 14), so a
/// thumb drag scrolls the `NSScrollView` directly.
@MainActor
final class SVScrollMetrics: ObservableObject {
    struct Snapshot: Equatable {
        var contentLength: CGFloat
        var viewportLength: CGFloat
        /// Distance from the top of the content to the top of the viewport.
        var offset: CGFloat
    }

    /// Nil until the scroll view has been found and measured: unknown, never zero.
    @Published private(set) var snapshot: Snapshot?
    /// Bumped by each scroll and each pointer entry; the thumb shows for a while after each bump.
    @Published private(set) var activity = 0
    /// True until the second snapshot: the first measurement takes effect without animation.
    private(set) var isFirstMeasurement = true

    /// True while `scroll(toOffset:)` moves the clip view: the marker reads that bounds change at once.
    private(set) var isScrollingFromThumb = false

    private weak var scrollView: NSScrollView?

    func attach(to scrollView: NSScrollView?) {
        self.scrollView = scrollView
    }

    func update(_ next: Snapshot) {
        guard next != snapshot else { return }
        isFirstMeasurement = snapshot == nil
        if let previous = snapshot, abs(previous.offset - next.offset) > SVScrollThumbGeometry.tolerance {
            activity += 1
        }
        snapshot = next
    }

    func pointerEntered() {
        activity += 1
    }

    /// Scrolls the content so `offset` sits at the top of the viewport.
    func scroll(toOffset offset: CGFloat) {
        guard let scrollView, let document = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let viewport = clip.bounds.height
        let y = document.isFlipped ? offset : document.frame.height - viewport - offset
        isScrollingFromThumb = true
        defer { isScrollingFromThumb = false }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scrollView.reflectScrolledClipView(clip)
    }
}
