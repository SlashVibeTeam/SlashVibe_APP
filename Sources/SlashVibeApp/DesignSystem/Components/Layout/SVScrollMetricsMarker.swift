import AppKit
import SlashVibeInfrastructure
import SwiftUI

/// A zero-size view placed in the background of an `SVScrollView`'s content. Once it is in a window it finds the
/// `NSScrollView` that hosts the content (`enclosingScrollView`) and keeps `metrics` in step with it.
///
/// When no scroll view encloses it after it has joined a window, it logs an error and calls `onMissingScrollView`,
/// and the `SVScrollView` falls back to the system scrollers for that surface.
struct SVScrollMetricsMarker: NSViewRepresentable {
    let metrics: SVScrollMetrics
    let onMissingScrollView: () -> Void

    func makeNSView(context: Context) -> SVScrollMetricsMarkerView {
        let view = SVScrollMetricsMarkerView()
        view.metrics = metrics
        view.onMissingScrollView = onMissingScrollView
        return view
    }

    func updateNSView(_ view: SVScrollMetricsMarkerView, context: Context) {
        view.metrics = metrics
        view.onMissingScrollView = onMissingScrollView
    }
}

final class SVScrollMetricsMarkerView: NSView {
    weak var metrics: SVScrollMetrics?
    var onMissingScrollView: (() -> Void)?
    private weak var observed: NSScrollView?
    private var reportedMissing = false
    private var pendingRead = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        guard window != nil else { return }
        if attach() { return }
        // SwiftUI may add the marker to the window before it parents it under the scroll view's document view;
        // the scroll view is looked for once more on the next pass of the run loop before it counts as missing.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil, self.observed == nil, !self.attach() else { return }
            self.reportMissingScrollView()
        }
    }

    private func attach() -> Bool {
        guard let scrollView = enclosingScrollView else { return false }
        observed = scrollView
        metrics?.attach(to: scrollView)
        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        // Selector-based observers are removed by the notification center when this view is deallocated.
        center.addObserver(self, selector: #selector(clipBoundsChanged), name: NSView.boundsDidChangeNotification, object: clip)
        center.addObserver(self, selector: #selector(sizeChanged), name: NSView.frameDidChangeNotification, object: clip)
        if let document = scrollView.documentView {
            document.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(sizeChanged), name: NSView.frameDidChangeNotification, object: document)
        }
        scheduleRead()
        return true
    }

    private func detach() {
        NotificationCenter.default.removeObserver(self)
        observed = nil
        metrics?.attach(to: nil)
    }

    /// A scroll the user drives (wheel, trackpad, or a thumb drag) is read at once, so the thumb moves in the same frame
    /// as the content. Any other bounds change (AppKit clamping the offset after the content shrinks, a window resize,
    /// `ScrollViewReader.scrollTo`) can arrive during SwiftUI's layout pass and is read like a size change.
    @objc private func clipBoundsChanged() {
        if NSApp.currentEvent?.type == .scrollWheel || metrics?.isScrollingFromThumb == true {
            read()
        } else {
            scheduleRead()
        }
    }

    /// Size changes arrive during SwiftUI's layout pass; they are read on the next pass of the run loop so the
    /// published change does not land inside a view update.
    @objc private func sizeChanged() {
        scheduleRead()
    }

    private func scheduleRead() {
        guard !pendingRead else { return }
        pendingRead = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingRead = false
            self.read()
        }
    }

    private func read() {
        guard let scrollView = observed, let document = scrollView.documentView else { return }
        let visible = scrollView.documentVisibleRect
        let contentLength = document.frame.height
        let offset = document.isFlipped ? visible.minY : contentLength - visible.maxY
        metrics?.update(.init(contentLength: contentLength, viewportLength: visible.height, offset: offset))
    }

    private func reportMissingScrollView() {
        guard !reportedMissing else { return }
        reportedMissing = true
        SlashVibeLog.log("SVScrollView found no NSScrollView around its content; this surface shows the system scrollers instead of the design-system thumb and edge fade",
                         category: .ui, level: .error)
        onMissingScrollView?()
    }
}
