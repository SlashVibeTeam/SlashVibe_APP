import Foundation
import Testing
@testable import SlashVibeApp

@Suite
@MainActor
struct PermissionPageTransitionTests {
    @Test func leavingHomeDoesNotCancelTheSettingsRecheckOrLoseTheRestartOffer() async throws {
        enum Failure: Error { case unavailable }
        var result: Result<Bool, Failure> = .success(true)
        let monitor = OnboardingPermissionMonitor(screenRecordingCheck: { false }) { try result.get() }
        let home = UUID(), settings = UUID()
        monitor.startPolling(owner: home)
        defer { monitor.stopPolling(owner: home) }
        try #require(await eventuallyHolds("Home sees the grant") { await monitor.screenRecording == .granted })

        result = .failure(.unavailable)
        monitor.startPolling(owner: settings)
        defer { monitor.stopPolling(owner: settings) }
        monitor.stopPolling(owner: home)
        await eventuallyHolds("Settings still offers recovery after a failed recheck") {
            await monitor.screenRecording == .unverified(previouslyGranted: true)
        }
    }
}
