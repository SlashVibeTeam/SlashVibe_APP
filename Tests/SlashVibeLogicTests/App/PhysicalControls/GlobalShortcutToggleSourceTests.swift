import Dispatch
import Testing
@testable import SlashVibeInfrastructure

@Suite
@MainActor
struct GlobalShortcutToggleSourceTests {
    @Test(.bug(id: "global-shortcut-toggle-activation-race", "Ending voice practice immediately left the global shortcut registered"))
    func endingPreviewInTheSameTurnReleasesTheShortcutAndAllowsAnotherPreview() async {
        var changes: [String] = []
        let source = GlobalShortcutToggleSource { _ in
            changes.append("register")
            return { changes.append("release") }
        }

        source.activate()
        source.deactivate()
        await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } }
        #expect(changes == ["register", "release"])

        source.activate()
        source.activate()
        source.deactivate()
        source.deactivate()
        #expect(changes == ["register", "release", "register", "release"])
    }

    @Test
    func aFailedRegistrationCanBeRetriedAndTheShortcutIsReleasedOnTeardown() {
        var attempts = 0
        var registered = false
        do {
            let source = GlobalShortcutToggleSource { _ in
                attempts += 1
                guard attempts > 1 else { return nil }
                registered = true
                return { registered = false }
            }
            source.activate()
            #expect(!registered)
            source.activate()
            #expect(registered)
        }
        #expect(!registered)
    }
}
