import AppKit
import SwiftUI
import Testing
@testable import SlashVibeApp

/// `SVDelayedBusy` in a real window: what its content is told to show while work runs.
@Suite
@MainActor
struct SVDelayedBusyTests {
    @Test func workThatLastsShowsTheBusyMarkAndItsEndTakesItAway() async throws {
        // Draws nothing while idle, as a settings row with nothing to say does.
        let work = Work(delay: .milliseconds(400))
        let window = makeWindow(work)
        defer { window.orderOut(nil) }

        work.isBusy = true
        try #require(await eventuallyHolds("the busy mark appears for work that goes on") { @MainActor in work.showsBusy })

        work.isBusy = false
        await eventuallyHolds("the busy mark leaves when the work ends") { @MainActor in !work.showsBusy }
    }

    @Test func workThatEndsSoonerNeverShowsTheBusyMark() async throws {
        let short = Work(delay: .seconds(1))
        // Started after the short one with the same delay, so its mark shows only once the short one's time is over.
        let long = Work(delay: .seconds(1))
        let windows = [makeWindow(short), makeWindow(long)]
        defer { windows.forEach { $0.orderOut(nil) } }

        short.isBusy = true
        try #require(await eventuallyHolds("the short work starts") { @MainActor in short.sawBusy })
        long.isBusy = true
        short.isBusy = false
        try #require(await eventuallyHolds("the busy mark appears for the work that goes on") { @MainActor in long.showsBusy })

        #expect(!short.everShowedBusy)
    }

    private func makeWindow(_ work: Work) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: WorkView(work: work))
        window.orderFrontRegardless()
        return window
    }
}

@MainActor
private final class Work: ObservableObject {
    @Published var isBusy = false
    let delay: Duration
    /// The view has drawn this work as running, so its wait has begun.
    private(set) var sawBusy = false
    private(set) var showsBusy = false
    private(set) var everShowedBusy = false

    init(delay: Duration) { self.delay = delay }

    func drew(showsBusy: Bool) {
        sawBusy = sawBusy || isBusy
        self.showsBusy = showsBusy
        everShowedBusy = everShowedBusy || showsBusy
    }
}

private struct WorkView: View {
    @ObservedObject var work: Work

    var body: some View {
        // Read here so that the content is drawn again when the work starts, although it looks the same.
        let isBusy = work.isBusy
        SVDelayedBusy(isBusy: isBusy, delay: work.delay) { showsBusy in
            let _ = work.drew(showsBusy: showsBusy)
            if showsBusy { Text(verbatim: "busy") }
        }
    }
}
