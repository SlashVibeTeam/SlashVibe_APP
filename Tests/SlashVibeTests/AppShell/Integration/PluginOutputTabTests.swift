import AppKit
import SlashVibeApplication
import SlashVibeDomain
import SwiftUI
import Testing
@testable import SlashVibeApp

/// The plugin detail's Output tab in a real window, from the output a plugin's process writes to the log box that shows it.
@Suite
@MainActor
struct PluginOutputTabTests {
    @Test("The Output tab opens on the newest line with the whole View full log button below the log box",
          .bug(id: "plugin-output-full-log-button-scrolled-away", "The tab bar, log and button scrolled together in a short band, so the button sat below the visible part"))
    func opensOnTheNewestLineAboveTheWholeButton() async throws {
        let pluginID = "a.tool"
        let processHost = StubProcessHost()
        let coordinator = DevicePluginCoordinator(
            manifestSource: StubDevicePluginManifestSource(), processHost: processHost, linkServer: StubLinkServer(),
            configStore: StubDevicePluginConfigStore(), enablementStore: StubDevicePluginEnablementStore(),
            installer: StubDevicePluginInstaller(), engineResolver: StubEngineResolver(),
            nap: { _ in })
        await coordinator.start()
        let lines = (1...60).map { "line \($0): a plugin wrote something worth reading" }
        await processHost.simulateOutput(DevicePluginOutputEvent(pluginID: pluginID, stream: .standardOutput, lines: lines))
        try #require(await eventuallyHolds("the output reaches the buffer") {
            await coordinator.pluginLogLines(for: pluginID).count == lines.count
        })
        let model = PluginLogModel(coordinator: coordinator, pluginID: pluginID, title: "Tool")
        await model.load()

        let canvas = CGSize(width: 360, height: 420)
        let host = NSHostingView(rootView: PluginDetailBody {
            DeviceScreenFrame { Color.black }
        } tabs: {
            Color.black.frame(height: 30)
        } content: {
            PluginOutputTail(model: model, onOpenFull: {})
        }
        .frame(width: canvas.width, height: canvas.height, alignment: .top))
        host.frame = NSRect(origin: .zero, size: canvas)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        let scrollViews = Self.scrollViews(in: host)
        #expect(scrollViews.count == 1)
        let log = try #require(scrollViews.first)
        try #require(await eventuallyHolds("the log opens showing its last line") { @MainActor in
            guard let document = log.documentView, document.frame.height > log.contentView.bounds.height else { return false }
            return abs(log.documentVisibleRect.maxY - document.frame.height) < 1
        })
        // The button is the last thing in the tab: it is whole when the log box leaves its height at the bottom.
        let buttonHeight = NSHostingView(rootView: SVSmallButton(title: AppCopy.pluginsViewFullLog, action: {})).fittingSize.height
        #expect(host.bounds.maxY - host.convert(log.bounds, from: log).maxY >= buttonHeight)
        await coordinator.stop()
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }
}
