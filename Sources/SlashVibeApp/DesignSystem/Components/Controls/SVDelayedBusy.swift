import SwiftUI

/// Tells `content` to show busy only once `isBusy` has held for `delay`, and to stop as soon as it no longer does, so
/// that work which ends at once never flashes a busy mark. Until then `content` draws what it draws when idle.
/// `content` is one view: more would be stacked on top of each other.
struct SVDelayedBusy<Content: View>: View {
    let isBusy: Bool
    var delay: Duration = .milliseconds(400)
    @ViewBuilder let content: (_ showsBusy: Bool) -> Content
    @State private var lasted = false

    var body: some View {
        // The container is what `task` runs on: it does not run on content that draws nothing.
        ZStack { content(isBusy && lasted) }
            .task(id: isBusy) {
                lasted = false
                guard isBusy else { return }
                do { try await Task.sleep(for: delay) } catch { return }
                lasted = true
            }
    }
}
