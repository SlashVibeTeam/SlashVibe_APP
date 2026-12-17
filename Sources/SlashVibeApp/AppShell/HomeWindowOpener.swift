import AppKit

/// The SwiftUI Window scene owns creation. AppKit can restore the exact same
/// window without reopening its scene or disturbing a floating panel.
@MainActor
final class HomeWindowOpener {
    private weak var window: NSWindow?
    private var openScene: (() -> Void)?
    private var requestedBeforeMount = false

    func connect(openAtLaunch: Bool, openScene: @escaping () -> Void) {
        let firstMount = self.openScene == nil
        self.openScene = openScene
        guard firstMount, openAtLaunch || requestedBeforeMount else { return }
        requestOpen(systemActivates: requestedBeforeMount)
    }

    func attach(_ window: NSWindow) {
        self.window = window
        // In menu-bar mode the scene may need a key window before the shell
        // switches to the regular activation policy.
        if !window.isKeyWindow && !window.isMiniaturized {
            window.makeKeyAndOrderFront(nil)
        }
    }

    func requestOpen(systemActivates: Bool = false) {
        guard let openScene else {
            requestedBeforeMount = true
            return
        }
        if NSApp.isHidden { NSApp.unhide(nil) }
        if !systemActivates && !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        guard let window, window.isVisible || window.isMiniaturized else {
            openScene()
            return
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !window.isKeyWindow && window.attachedSheet == nil {
            window.makeKeyAndOrderFront(nil)
        }
    }
}
