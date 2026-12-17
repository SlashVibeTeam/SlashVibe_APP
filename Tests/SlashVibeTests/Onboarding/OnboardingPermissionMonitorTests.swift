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
}
