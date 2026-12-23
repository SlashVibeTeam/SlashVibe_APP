import Testing
@testable import SlashVibeApp

/// Only the installed copy of the app uses the installed credentials.
@Suite
struct CredentialStoreScopeTests {
    struct Launch: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let isDebugBuild: Bool
        var hasOwnPreferences = false
        let bundlePath: String
        let expected: CredentialStoreScope
    }

    static let launches = [
        Launch(testDescription: "Release build in /Applications", isDebugBuild: false,
               bundlePath: "/Applications/SlashVibe.app", expected: .installed),
        Launch(testDescription: "Release build opened from Downloads", isDebugBuild: false,
               bundlePath: "/Users/example/Downloads/SlashVibe.app", expected: .installed),
        Launch(testDescription: "Debug build in /Applications", isDebugBuild: true,
               bundlePath: "/Applications/SlashVibe.app", expected: .development),
        Launch(testDescription: "Release build run from Xcode's build products", isDebugBuild: false,
               bundlePath: "/Users/example/Library/Developer/Xcode/DerivedData/SlashVibe-abc/Build/Products/Release/SlashVibe.app",
               expected: .development),
        Launch(testDescription: "End-to-end run with a preferences domain of its own", isDebugBuild: true, hasOwnPreferences: true,
               bundlePath: "/Users/example/repo/dist/SlashVibe.app", expected: .endToEnd),
    ]

    @Test(arguments: launches)
    func onlyTheInstalledCopyUsesTheInstalledCredentials(_ launch: Launch) {
        #expect(CredentialStoreScope.resolve(
            isDebugBuild: launch.isDebugBuild, hasOwnPreferences: launch.hasOwnPreferences,
            bundlePath: launch.bundlePath) == launch.expected)
    }

    /// The installed service name is the one released builds already use: another name would sign every user out on update.
    @Test
    func anUpdatedInstallStaysSignedInAndADevelopmentCopyKeepsItsOwnPair() {
        #expect(CredentialStoreScope.installed.keychainService == "ai.slashvibe.desktop.session")
        #expect(CredentialStoreScope.development.keychainService == "ai.slashvibe.desktop.session.development")
        #expect(CredentialStoreScope.endToEnd.keychainService == nil)
    }
}
