import SlashVibeDomain
import Testing
@testable import SlashVibeInfrastructure

@Suite
struct SceneEnvironmentCaptureAdapterTests {
    @Test(.bug(id: "voice-source-after-ui-stall", "A delayed source lookup could label a dictation with a later app"))
    func theSourceIsTheOriginalAppEvenWhenNoWindowWasReadable() async {
        let identity = AppIdentity(bundleId: "example.Original", displayName: "Original")
        let provider = FrozenSource(target: CapturedSourceApplication(
            processIdentifier: 101, identity: identity, target: nil
        ))
        let adapter = SceneEnvironmentCaptureAdapter(
            rulesProvider: FixedSceneRulesProvider(),
            focusedElementProvider: provider
        )
        #expect(await adapter.captureAppIdentity(includeBrowserURL: true) == identity)
        #expect(await adapter.captureScreenContext() == nil)
    }

    private struct FrozenSource: CapturedFocusedElementSource {
        let target: CapturedSourceApplication
        func capturedSourceApplication() -> CapturedSourceApplication? { target }
    }
}
