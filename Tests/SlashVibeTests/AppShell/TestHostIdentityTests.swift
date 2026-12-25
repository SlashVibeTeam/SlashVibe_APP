import Foundation
import SlashVibeInfrastructure
import Testing

@Suite struct TestHostIdentityTests {
    @Test(.bug(id: "docs/pitfalls/local-signing-and-permissions.md",
               "A hosted test run revoked the installed app's Accessibility grant"))
    func hostedTestRunLeavesTheInstalledAppsPermissionsAlone() {
        #expect(
            Bundle.main.bundleIdentifier != AppBundleIdentity.expectedBundleIdentifier,
            """
            The test host carries the installed app's bundle identifier, so macOS can revoke that app's permissions. \
            Run the tests through ./Scripts/testing/run_tests.sh.
            """
        )
    }
}
