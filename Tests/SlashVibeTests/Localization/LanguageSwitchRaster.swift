import AppKit
import Foundation
import SwiftUI
import Testing
@testable import SlashVibeApp

/// Rasters of the same view created in Chinese and created fresh in English.
struct LanguageSwitchRasters {
    let chinese: Data
    let english: Data
}

/// Onboarding and floating panels do not rebuild the view tree on a language switch; they only rewrite the locale environment through `@AppStorage`
/// (`InterfaceLocalizedContent`, and `AppAppearanceModifier` in `AppSurface.swift`).
/// The view is hosted at the same boundary here and switched from zh-Hans to en through `AppLocale.preferenceKey`;
/// the raster after the switch must match one created fresh in English, and an issue is recorded at the caller when it does not.
/// The original language preference is restored afterwards.
@MainActor
func rasterAcrossLanguageSwitch(
    size: CGSize,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ make: () -> AnyView
) async throws -> LanguageSwitchRasters {
    let saved = UserDefaults.standard.object(forKey: AppLocale.preferenceKey)
    defer { UserDefaults.standard.set(saved, forKey: AppLocale.preferenceKey) }

    UserDefaults.standard.set("zh-Hans", forKey: AppLocale.preferenceKey)
    let live = LanguageSwitchHost(size: size, content: make())
    defer { live.close() }
    try #require(await eventuallyHolds("the view created in Chinese draws its content") { await live.capturesContent() })
    let chinese = try #require(live.latest)

    UserDefaults.standard.set("en", forKey: AppLocale.preferenceKey)
    let fresh = LanguageSwitchHost(size: size, content: make())
    defer { fresh.close() }
    try #require(await eventuallyHolds("the view created in English draws its content") { await fresh.capturesContent() })
    let english = try #require(fresh.latest)

    await eventuallyHolds(
        "the view switched to English draws the same pixels as one created in English",
        sourceLocation: sourceLocation
    ) {
        await live.captures(english)
    }
    return LanguageSwitchRasters(chinese: chinese, english: english)
}

@MainActor
private final class LanguageSwitchHost {
    private let host: NSHostingView<InterfaceLocalizedContent<AnyView>>
    private let panel: NSPanel
    /// The PNG of the last capture; nil when the view could not be rastered.
    private(set) var latest: Data?
    private var latestHasContent = false

    init(size: CGSize, content: AnyView) {
        host = NSHostingView(rootView: InterfaceLocalizedContent(content: content))
        panel = NSPanel(contentRect: NSRect(origin: CGPoint(x: 80, y: 80), size: size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderFrontRegardless()
    }

    /// Whether the view, rastered now, has drawn anything over its background: a raster of one color has not.
    func capturesContent() -> Bool {
        capture()
        return latestHasContent
    }

    /// Whether the view, rastered now, matches `expected` pixel for pixel.
    func captures(_ expected: Data) -> Bool {
        capture()
        return latest == expected
    }

    func close() { panel.orderOut(nil) }

    private func capture() {
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            latest = nil
            latestHasContent = false
            return
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        latest = bitmap.representation(using: .png, properties: [:])
        latestHasContent = !Self.isOneColor(bitmap)
    }

    private static func isOneColor(_ bitmap: NSBitmapImageRep) -> Bool {
        guard !bitmap.isPlanar, let base = bitmap.bitmapData, bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0 else { return true }
        let pixelBytes = bitmap.bitsPerPixel / 8
        let first = UnsafeBufferPointer(start: base, count: pixelBytes)
        for row in 0..<bitmap.pixelsHigh {
            let rowStart = base + row * bitmap.bytesPerRow
            for column in 0..<bitmap.pixelsWide {
                let pixel = UnsafeBufferPointer(start: rowStart + column * pixelBytes, count: pixelBytes)
                if !pixel.elementsEqual(first) { return false }
            }
        }
        return true
    }
}
