import AppKit
import SlashVibeDeviceProtocols
import SwiftUI

/// Opens the home Window Scene from AppDelegate or other non-View contexts.
enum HomeWindowOpener {
    @MainActor
    static func requestOpen() {
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.post(name: .openSlashVibeHomeWindow, object: nil)
    }
}
