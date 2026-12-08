import Testing
@testable import SlashVibeApp

/// Source: `AppPreferenceKeys.Dashboard.dismissedPermissionBanner`.
@Suite("DashboardPermissionBanner")
struct DashboardPermissionBannerTests {
    typealias Permission = DashboardPermissionBanner.Permission

    @Test func dismissedBannerStaysHiddenAcrossRelaunch() {
        let missing: Set<Permission> = [.microphone, .screenRecording]
        let stored = DashboardPermissionBanner.encode(missing)
        #expect(DashboardPermissionBanner.isShown(missing: missing, dismissed: []))
        #expect(!DashboardPermissionBanner.isShown(missing: missing, dismissed: DashboardPermissionBanner.decode(stored)))
        #expect(!DashboardPermissionBanner.isShown(missing: [.screenRecording],
                                                   dismissed: DashboardPermissionBanner.decode(stored)))
    }

    @Test func newlyMissingPermissionShowsBannerAgain() {
        let dismissed: Set<Permission> = [.screenRecording]
        #expect(DashboardPermissionBanner.isShown(missing: [.screenRecording, .accessibility], dismissed: dismissed))
    }

    @Test func revokedAfterGrantShowsBannerAgain() {
        let dismissed: Set<Permission> = [.microphone, .accessibility]
        let afterGrant = DashboardPermissionBanner.reconciledRecord(dismissed, missing: [.accessibility])
        #expect(afterGrant == [.accessibility])
        #expect(!DashboardPermissionBanner.isShown(missing: [.accessibility], dismissed: afterGrant))
        #expect(DashboardPermissionBanner.isShown(missing: [.microphone, .accessibility], dismissed: afterGrant))
    }

    @Test func unrecognizedStoredTokensCountAsNotDismissed() {
        #expect(DashboardPermissionBanner.decode("camera,accessibility,") == [.accessibility])
        #expect(DashboardPermissionBanner.isShown(missing: [.microphone], dismissed: DashboardPermissionBanner.decode("camera")))
    }
}
