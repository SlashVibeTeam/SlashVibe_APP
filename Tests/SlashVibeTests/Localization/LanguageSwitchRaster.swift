import AppKit
import Foundation
import SwiftUI
import Testing
@testable import SlashVibeApp

/// Rasters of the same view at three moments: created in Chinese, the same live view after switching to English, and created fresh in English.
struct LanguageSwitchRasters {
    let chinese: Data
    let switched: Data
    let english: Data
}

/// Onboarding and floating panels do not rebuild the view tree on a language switch; they only rewrite the locale environment through `@AppStorage`
/// (`InterfaceLocalizedContent`, and `AppAppearanceModifier` in `AppSurface.swift`).
/// The view is hosted at the same boundary here and switched from zh-Hans to en through `AppLocale.preferenceKey`;
/// the raster after the switch must match one created fresh in English. The original language preference is restored afterwards.
@MainActor
func rasterAcrossLanguageSwitch(size: CGSize, _ make: () -> AnyView) async throws -> LanguageSwitchRasters {
    let saved = UserDefaults.standard.object(forKey: AppLocale.preferenceKey)
    defer { UserDefaults.standard.set(saved, forKey: AppLocale.preferenceKey) }

    UserDefaults.standard.set("zh-Hans", forKey: AppLocale.preferenceKey)
    let live = LanguageSwitchHost(size: size, content: make())
    defer { live.close() }
    let chinese = try await live.raster()

    UserDefaults.standard.set("en", forKey: AppLocale.preferenceKey)
    let switched = try await live.raster()

    let fresh = LanguageSwitchHost(size: size, content: make())
    defer { fresh.close() }
    let english = try await fresh.raster()
    return LanguageSwitchRasters(chinese: chinese, switched: switched, english: english)
}

@MainActor
private final class LanguageSwitchHost {
    private let host: NSHostingView<InterfaceLocalizedContent<AnyView>>
    private let panel: NSPanel

    init(size: CGSize, content: AnyView) {
        host = NSHostingView(rootView: InterfaceLocalizedContent(content: content))
        panel = NSPanel(contentRect: NSRect(origin: CGPoint(x: 80, y: 80), size: size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderFrontRegardless()
    }

    func raster() async throws -> Data {
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    func close() { panel.orderOut(nil) }
}
