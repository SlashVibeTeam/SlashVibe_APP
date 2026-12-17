import AppKit
import SwiftUI
import Testing
@testable import SlashVibeApp

/// A settings card separates the rows that are on screen: one hairline between each pair of adjacent rows, none above
/// the first or below the last, whichever rows a condition leaves out, and none for content that is not a row.
@MainActor
@Suite("SVSettingsCardDivider")
struct SVSettingsCardDividerTests {
    private static let canvas = CGSize(width: 400, height: 600)
    private static let inset: CGFloat = 20

    @Test(.bug(id: "settings-card-divider-follows-hand-computed-last-row",
               "A settings card showed a stray line under its last row once a row was hidden"))
    func cardDrawsOneLineBetweenEachPairOfVisibleRowsAndNoneBelowTheLast() throws {
        let image = try render(card(showsSecondRow: false))
        let scale = CGFloat(image.pixelsWide) / Self.canvas.width
        // Right of every title and caption, inside the row width (the card's horizontal padding is xxl).
        let x = Int((Self.canvas.width - Self.inset - Theme.Spacing.xxl - 8) * scale)

        let extent = try #require(cardExtent(in: image, x: x))
        // The card outline crosses the column at both ends; only the interior is scanned.
        let margin = Int((2 * scale).rounded(.up))
        let runs = inkRuns(in: image, x: x, from: extent.lowerBound + margin, to: extent.upperBound - margin)
        let divider = try resolvedLightDivider()

        // Rows A, C and D are on screen: two lines.
        #expect(runs.count == 2)
        for run in runs {
            let darkest = try #require(run.map { brightness(image, x: x, y: $0) }.min())
            #expect(abs(darkest - divider) < 0.03)
        }
        // A whole row sits above the first line and below the last: the caption under row D carries no line.
        let rowHeight = Int(nightScaled(50) * scale)
        let first = try #require(runs.first)
        let last = try #require(runs.last)
        #expect(first.lowerBound - extent.lowerBound >= rowHeight)
        #expect(extent.upperBound - last.upperBound >= rowHeight)
    }

    private func card(showsSecondRow: Bool) -> some View {
        SVSettingsCard {
            SVSettingsRow(title: "A") { EmptyView() }
            if showsSecondRow {
                SVSettingsRow(title: "B") { EmptyView() }
            }
            SVSettingsRow(title: "C") { EmptyView() }
            SVSettingsRow(title: "D", hint: "Hint", hintBelow: true) { EmptyView() }
            Text("Caption")
                .font(Typography.caption())
                .foregroundStyle(Theme.Colors.textMuted)
        }
    }

    private func render(_ view: some View) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view
            .padding(Self.inset)
            .frame(width: Self.canvas.width, height: Self.canvas.height, alignment: .top)
            .background(Color.black)
            .environment(\.colorScheme, .light))
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(origin: .zero, size: Self.canvas)
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

    /// The pixel rows the card covers in column `x`, top to bottom: everything brighter than the black canvas.
    private func cardExtent(in image: NSBitmapImageRep, x: Int) -> ClosedRange<Int>? {
        let covered = (0..<image.pixelsHigh).filter { brightness(image, x: x, y: $0) > 0.3 }
        guard let top = covered.first, let bottom = covered.last else { return nil }
        return top...bottom
    }

    /// Maximal runs of pixels in column `x` visibly darker than the white card fill.
    private func inkRuns(in image: NSBitmapImageRep, x: Int, from top: Int, to bottom: Int) -> [ClosedRange<Int>] {
        guard top <= bottom else { return [] }
        var runs: [ClosedRange<Int>] = []
        var start: Int?
        for y in top...bottom {
            let isInk = brightness(image, x: x, y: y) < 0.98
            if isInk, start == nil { start = y }
            if !isInk, let begin = start {
                runs.append(begin...(y - 1))
                start = nil
            }
        }
        if let begin = start { runs.append(begin...bottom) }
        return runs
    }

    private func brightness(_ image: NSBitmapImageRep, x: Int, y: Int) -> CGFloat {
        guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return 0 }
        return (color.redComponent + color.greenComponent + color.blueComponent) / 3
    }

    private func resolvedLightDivider() throws -> CGFloat {
        let appearance = try #require(NSAppearance(named: .aqua))
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = NSColor(Theme.Colors.divider).usingColorSpace(.sRGB)
        }
        let color = try #require(resolved)
        return (color.redComponent + color.greenComponent + color.blueComponent) / 3
    }
}
