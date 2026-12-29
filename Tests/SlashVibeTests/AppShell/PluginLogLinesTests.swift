import AppKit
import SlashVibeDomain
import SwiftUI
import Testing
@testable import SlashVibeApp

@MainActor
@Suite("PluginLogLines")
struct PluginLogLinesTests {
    @Test("A log line wider than the box wraps onto as many rows as it needs instead of being cut",
          .bug(id: "plugin-output-long-line-cut", "The Output tab cut each line after two rows, hiding the end of long paths and errors"))
    func longLineWrapsInFull() throws {
        let path = "/Users/user/.slashvibe/plugin-data/a.tool/some folder/with a long name/file.bin"
        let long = "[error] cannot read \(path) (ENOENT: no such file or directory)"
        let short = try logHeight(of: "[error] cannot read")
        let once = try logHeight(of: long)
        let twice = try logHeight(of: long + " " + long)

        // Wrapped in full, twice the text takes about twice the rows; a row cap would hold both at the same height.
        #expect(once > short)
        #expect(twice - short > 1.6 * (once - short))
    }

    /// Height of the log's content with `text` as its only line, in a box too narrow for it.
    private func logHeight(of text: String) throws -> CGFloat {
        let size = CGSize(width: 240, height: 120)
        let host = NSHostingView(rootView: PluginLogLines(lines: [DevicePluginLogLine(text: text, isError: true)])
            .frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let scroll = try #require(Self.scrollView(in: host))
        return try #require(scroll.documentView).frame.height
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
    }
}
