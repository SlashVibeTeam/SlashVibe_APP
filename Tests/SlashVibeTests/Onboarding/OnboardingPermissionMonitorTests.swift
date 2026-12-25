import SlashVibeDeviceProtocols
import AppKit
import Combine
import Testing
@testable import SlashVibeApp

@Suite("OnboardingPermissionMonitor")
@MainActor
struct OnboardingPermissionMonitorTests {
    @Test func existingGrantDoesNotNotifyAtStartup() {
        let monitor = OnboardingPermissionMonitor(accessibilityCheck: { true })
        var count = 0
        let observation = monitor.observeAccessibilityGrant { count += 1 }
        defer { observation.cancel() }
        monitor.poll()
        monitor.poll()
        #expect(count == 0)
    }

    @Test func newAccessibilityGrantNotifiesExactlyOnce() {
        var granted = false
        let monitor = OnboardingPermissionMonitor(accessibilityCheck: { granted })
        var count = 0
        let observation = monitor.observeAccessibilityGrant { count += 1 }
        defer { observation.cancel() }
        monitor.poll()
        #expect(count == 0)
        granted = true
        monitor.poll()
        monitor.poll()
        #expect(count == 1)
        granted = false
        monitor.poll()
        granted = true
        monitor.poll()
        #expect(count == 1)
    }

    private enum ProbeFailure: Error { case unavailable }

    @Test func transientFailureRecoversOnTheSecondCheck() async {
        var attempts = 0
        let monitor = OnboardingPermissionMonitor(screenRecordingCheck: { false }) {
            attempts += 1
            if attempts == 1 { throw ProbeFailure.unavailable }
            return true
        }
        await monitor.refreshScreenRecordingGrant()
        #expect(monitor.screenRecording == .granted)
    }

    @Test func twoFailuresWithoutPriorGrantGuideTheUserToSettings() async {
        var attempts = 0
        let monitor = OnboardingPermissionMonitor(screenRecordingCheck: { false }) {
            attempts += 1
            throw ProbeFailure.unavailable
        }
        await monitor.refreshScreenRecordingGrant()
        monitor.poll()
        #expect(attempts == 2)
        #expect(monitor.screenRecording == .unverified(previouslyGranted: false))
        #expect(monitor.screenRecording.recoveryHint == CreatorCopy.checkScreenSettings)
    }

    @Test(.bug(id: "screen-grant-probe-failure", "A failed permission check looked like revocation"))
    func repeatedProbeFailuresKeepTheRestartHintUntilConfirmedRevocation() async {
        var result: Result<Bool, ProbeFailure> = .success(true)
        let monitor = OnboardingPermissionMonitor(screenRecordingCheck: { false }) { try result.get() }
        await monitor.refreshScreenRecordingGrant()
        result = .failure(.unavailable)
        for _ in 0..<2 {
            await monitor.refreshScreenRecordingGrant()
            monitor.poll()
            #expect(monitor.screenRecording == .unverified(previouslyGranted: true))
            #expect(monitor.screenRecording.recoveryHint == CreatorCopy.restartToCheckScreen)
        }
        result = .success(false)
        await monitor.refreshScreenRecordingGrant()
        #expect(monitor.screenRecording == .denied)
        result = .failure(.unavailable)
        await monitor.refreshScreenRecordingGrant()
        #expect(monitor.screenRecording == .unverified(previouslyGranted: false))
    }

    @Test func denialDoesNotRetry() async {
        var attempts = 0
        let monitor = OnboardingPermissionMonitor(screenRecordingCheck: { false }) {
            attempts += 1
            return false
        }
        await monitor.refreshScreenRecordingGrant()
        #expect(attempts == 1)
        #expect(monitor.screenRecording == .denied)
    }

    @Test func cancelledCheckCannotPublishOrRetry() async {
        var attempts = 0
        let monitor = OnboardingPermissionMonitor(screenRecordingCheck: { false }) {
            attempts += 1
            withUnsafeCurrentTask { $0?.cancel() }
            throw ProbeFailure.unavailable
        }
        let task = Task { await monitor.refreshScreenRecordingGrant() }
        await task.value
        #expect(attempts == 1)
        #expect(monitor.screenRecording == .denied)
    }

    @Test(arguments: [
        (OnboardingSettingsGuide.Permission.accessibility,
         "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"),
        (.screen, "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
    ])
    func openingSettingsForAMissingPermissionShowsItsGuide(
        permission: OnboardingSettingsGuide.Permission, pane: String
    ) {
        var opened: [URL] = []
        let monitor = OnboardingPermissionMonitor(
            openSettingsPane: { opened.append($0) }, accessibilityCheck: { false },
            screenRecordingCheck: { false }, freshScreenRecordingCheck: { false })
        let page = UUID()
        monitor.startPolling(owner: page)
        defer { monitor.stopPolling(owner: page) }

        monitor.openSystemSettings(for: permission)

        #expect(opened.map(\.absoluteString) == [pane])
        #expect(monitor.guidedPermission == permission)
    }

    @Test(arguments: [OnboardingSettingsGuide.Permission.accessibility, .screen])
    func openingSettingsForAGrantedPermissionShowsNoGuide(permission: OnboardingSettingsGuide.Permission) {
        var opened: [URL] = []
        let monitor = OnboardingPermissionMonitor(
            openSettingsPane: { opened.append($0) }, accessibilityCheck: { true },
            screenRecordingCheck: { true }, freshScreenRecordingCheck: { true })
        let page = UUID()
        monitor.startPolling(owner: page)
        defer { monitor.stopPolling(owner: page) }

        monitor.openSystemSettings(for: permission)

        #expect(opened.count == 1)
        #expect(monitor.guidedPermission == nil)
    }

    @Test(arguments: [OnboardingSettingsGuide.Permission.accessibility, .screen])
    func theGuideLeavesOnceTheGrantArrives(permission: OnboardingSettingsGuide.Permission) {
        var granted = false
        let monitor = OnboardingPermissionMonitor(
            openSettingsPane: { _ in }, accessibilityCheck: { granted },
            screenRecordingCheck: { granted }, freshScreenRecordingCheck: { false })
        let page = UUID()
        monitor.startPolling(owner: page)
        defer { monitor.stopPolling(owner: page) }
        monitor.openSystemSettings(for: permission)
        #expect(monitor.guidedPermission == permission)

        granted = true
        monitor.poll()

        #expect(monitor.guidedPermission == nil)
    }

    @Test func theScreenGuideLeavesForAGrantOnlyTheFreshCheckCanSee() async {
        var granted = false
        let monitor = OnboardingPermissionMonitor(
            openSettingsPane: { _ in }, accessibilityCheck: { false },
            screenRecordingCheck: { false }, freshScreenRecordingCheck: { granted })
        let page = UUID()
        monitor.startPolling(owner: page)
        defer { monitor.stopPolling(owner: page) }
        monitor.openSystemSettings(for: .screen)
        #expect(monitor.guidedPermission == .screen)

        granted = true
        await monitor.refreshScreenRecordingGrant()

        #expect(monitor.guidedPermission == nil)
    }

    @Test(arguments: [OnboardingSettingsGuide.Permission.accessibility, .screen])
    func aGrantTheLastPollMissedShowsNoGuide(permission: OnboardingSettingsGuide.Permission) {
        var granted = false
        let monitor = OnboardingPermissionMonitor(
            openSettingsPane: { _ in }, accessibilityCheck: { granted },
            screenRecordingCheck: { granted }, freshScreenRecordingCheck: { false })
        let page = UUID()
        monitor.startPolling(owner: page)
        defer { monitor.stopPolling(owner: page) }

        granted = true
        monitor.openSystemSettings(for: permission)

        #expect(monitor.guidedPermission == nil)
    }

    @Test func theGuideLeavesWithThePage() {
        let monitor = OnboardingPermissionMonitor(
            openSettingsPane: { _ in }, accessibilityCheck: { false },
            screenRecordingCheck: { false }, freshScreenRecordingCheck: { false })
        let page = UUID()
        monitor.startPolling(owner: page)
        monitor.openSystemSettings(for: .accessibility)
        #expect(monitor.guidedPermission == .accessibility)

        monitor.stopPolling(owner: page)

        #expect(monitor.guidedPermission == nil)
    }

    @Test func theGuideLeavesWhenTheWindowCloses() {
        let monitor = OnboardingPermissionMonitor(
            openSettingsPane: { _ in }, accessibilityCheck: { false },
            screenRecordingCheck: { false }, freshScreenRecordingCheck: { false })
        let page = UUID()
        monitor.startPolling(owner: page)
        defer { monitor.stopPolling(owner: page) }
        monitor.openSystemSettings(for: .accessibility)
        #expect(monitor.guidedPermission == .accessibility)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)

        #expect(monitor.guidedPermission == nil)
    }

    @Test func aPageThatStaysOpenCanCloseTheGuide() {
        let monitor = OnboardingPermissionMonitor(
            openSettingsPane: { _ in }, accessibilityCheck: { false },
            screenRecordingCheck: { false }, freshScreenRecordingCheck: { false })
        let page = UUID()
        monitor.startPolling(owner: page)
        defer { monitor.stopPolling(owner: page) }
        monitor.openSystemSettings(for: .accessibility)
        #expect(monitor.guidedPermission == .accessibility)

        monitor.dismissSettingsGuide()

        #expect(monitor.guidedPermission == nil)
    }
}
