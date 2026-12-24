import Foundation
import Testing
@testable import SlashVibeInfrastructure

@Suite
@MainActor
struct PassiveKeyEventTapTests {
    @Test
    func stoppingWhileWaitingForPermissionPreventsALateInstall() throws {
        var attempts = 0
        var pending: Timer?
        let tap = PassiveKeyEventTap(install: {
            attempts += 1
            return nil
        }, schedule: { pending = $0 })

        tap.activate()
        let retry = try #require(pending)
        tap.deactivate()
        retry.fire()
        #expect(!retry.isValid)
        #expect(attempts == 1)
    }

    @Test
    func permissionRecoveryInstallsOneListenerUntilStopped() throws {
        var allowed = false
        var active = 0
        var pending: Timer?
        let tap = PassiveKeyEventTap(install: {
            guard allowed else { return nil }
            active += 1
            return { active -= 1 }
        }, schedule: { pending = $0 })

        tap.activate()
        let retry = try #require(pending)
        retry.fire()
        #expect(active == 0)
        allowed = true
        retry.fire()
        tap.activate()
        #expect(!retry.isValid)
        #expect(active == 1)
        tap.deactivate()
        tap.deactivate()
        #expect(active == 0)
    }

    @Test(arguments: [true, false])
    func teardownLeavesNeitherARetryNorAListener(allowed: Bool) {
        var pending: Timer?
        var active = false
        do {
            let tap = PassiveKeyEventTap(install: {
                guard allowed else { return nil }
                active = true
                return { active = false }
            }, schedule: { pending = $0 })
            tap.activate()
            #expect(active == allowed)
        }
        #expect(pending?.isValid != true)
        #expect(!active)
    }
}
