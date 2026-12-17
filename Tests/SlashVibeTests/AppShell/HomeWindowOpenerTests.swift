import AppKit
import Testing
@testable import SlashVibeApp

@Suite("HomeWindowOpener")
@MainActor
struct HomeWindowOpenerTests {
    @Test(.bug(id: "dock-reopen-without-home", "Closing the main window removed its own reopen listener"))
    func dockCanReopenAfterClosingHomeAndRebuildingTheMenuBar() {
        let opener = HomeWindowOpener()
        var opens = 0
        opener.connect(openAtLaunch: true) { opens += 1 }
        let home = HomeWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        opener.attach(home)
        home.mockVisible = false
        opener.connect(openAtLaunch: true) { opens += 1 }
        #expect(opens == 1)
        opener.requestOpen(systemActivates: true)
        #expect(opens == 2)
    }

    @Test(.bug(id: "browser-return-flashes", "An already focused window was opened again after the system activated it"))
    func returningFromBrowserLeavesTheKeyWindowAlone() {
        let opener = HomeWindowOpener()
        opener.connect(openAtLaunch: false) { Issue.record("Reopened the visible scene") }
        let home = HomeWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        opener.attach(home)
        opener.requestOpen(systemActivates: true)
        #expect(home.raises == 0)
    }

    @Test func dockRestoresTheMinimizedWindowWithoutCreatingAnotherScene() {
        let opener = HomeWindowOpener()
        opener.connect(openAtLaunch: false) { Issue.record("Opened another scene") }
        let home = HomeWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        opener.attach(home)
        home.mockVisible = false
        home.mockMinimized = true
        home.mockKey = false
        opener.requestOpen(systemActivates: true)
        #expect(!home.mockMinimized)
        #expect(home.mockKey)
    }

    @Test func dockRaisesAnUnfocusedHomeWindowOnce() {
        let opener = HomeWindowOpener()
        opener.connect(openAtLaunch: false) { Issue.record("Reopened the visible scene") }
        let home = HomeWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        opener.attach(home)
        home.mockKey = false
        opener.requestOpen(systemActivates: true)
        opener.requestOpen(systemActivates: true)
        #expect(home.raises == 1)
    }

    @Test func linkDuringColdStartAndMenuMountOpenOneScene() {
        let opener = HomeWindowOpener()
        var opens = 0
        opener.requestOpen(systemActivates: true)
        opener.connect(openAtLaunch: true) { opens += 1 }
        opener.connect(openAtLaunch: true) { opens += 1 }
        #expect(opens == 1)
    }

    private final class HomeWindow: NSWindow {
        var mockVisible = true
        var mockMinimized = false
        var mockKey = true
        var raises = 0
        override var isVisible: Bool { mockVisible }
        override var isMiniaturized: Bool { mockMinimized }
        override var isKeyWindow: Bool { mockKey }

        override func deminiaturize(_ sender: Any?) {
            mockMinimized = false
            mockVisible = true
        }

        override func makeKeyAndOrderFront(_ sender: Any?) {
            mockKey = true
            raises += 1
        }
    }
}
