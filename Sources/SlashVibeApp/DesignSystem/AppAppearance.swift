import AppKit
import SwiftUI

/// Shared appearance for the main window and menu-bar popover.
/// The other floating `NSPanel`s (recording capsule, etc.) have only a night design and always use `lockedOverlayAppearance`.
@MainActor
enum AppAppearance {
    static let preferenceKey = AppPreferenceKeys.Appearance.selection
    static let supportsLight = true
    private static var currentSelection = Selection.dark.rawValue

    enum Selection: String, CaseIterable {
        case dark, light
    }

    static func effectiveScheme(for rawValue: String) -> ColorScheme {
        if supportsLight, Selection(rawValue: rawValue) == .light { return .light }
        return .dark
    }

    static func nativeAppearance(for selection: String? = nil) -> NSAppearance? {
        NSAppearance(named: effectiveScheme(for: selection ?? currentSelection) == .dark ? .darkAqua : .aqua)
    }

    static let lockedOverlayAppearance = NSAppearance(named: .darkAqua)

    static func apply(_ selection: String) {
        currentSelection = selection
        let appearance = nativeAppearance()
        NSApp.windows.forEach { window in
            let followsApp = (window as? AppAppearanceFollowingPanel)?.followsAppAppearance == true
            guard followsApp || !(window is NSPanel) else { return }
            window.appearance = appearance
            window.contentView?.appearance = appearance
        }
    }
}

/// Floating panels declared to follow the App's day/night (set by the `.followsApp` setting of `SwiftUIFloatingPanelHost`).
/// Other `NSPanel`s keep their own appearance, and `AppAppearance.apply` does not touch them.
@MainActor
protocol AppAppearanceFollowingPanel: NSPanel {
    var followsAppAppearance: Bool { get }
}
