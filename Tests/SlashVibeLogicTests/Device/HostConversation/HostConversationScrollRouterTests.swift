import Testing
import SlashVibeDomain
import SlashVibeDeviceProtocols
@testable import SlashVibeInfrastructure

@MainActor
@Suite
struct HostConversationScrollRouterTests {
    private final class Port: HostConversationScrollPort {
        var pixels: [Int] = []
        var fails = false
        var preparePause: ScrollProbePause?
        func prepare(for anchor: JumpAnchor) async throws(HostConversationScrollError) {
            let shouldFail = fails
            await preparePause?.wait()
            if shouldFail { throw .targetUnavailable }
        }
        func scroll(pixels: Int, stillCurrent: @MainActor () -> Bool) throws(HostConversationScrollError) {
            if stillCurrent() { self.pixels.append(pixels) }
        }
        func clearTarget() {}
        func resetTarget() {}
    }

    @Test func lateCalibrationCannotRedirectANewerHandoffToThePreviousHost() async throws {
        let codex = Port(), claude = Port()
        let router = HostConversationScrollRouter(codex: codex, claude: claude)
        let pause = ScrollProbePause()
        codex.preparePause = pause
        let old = Task { try await router.prepare(for: .application(.codexThread(id: "one"))) }
        try #require(await eventuallyHolds { await pause.entered })
        router.resetTarget()
        try await router.prepare(for: .application(.claudeDesktopSession(sessionID: "two")))
        pause.resume()
        await #expect(throws: HostConversationScrollError.targetChanged) { try await old.value }
        try await router.scroll(pixels: 5)
        #expect(codex.pixels.isEmpty && claude.pixels == [5])
    }

    @Test func failedPreparationCannotDeliverToPreviousHost() async throws {
        // The two kinds of anchor each go through their own port.
        let codex = Port(), claude = Port()
        let router = HostConversationScrollRouter(codex: codex, claude: claude)
        try await router.prepare(for: .application(.codexThread(id: "one")))
        try await router.scroll(pixels: -12)
        try await router.prepare(for: .application(.claudeDesktopSession(sessionID: "two")))
        try await router.scroll(pixels: 20)
        #expect(codex.pixels == [-12] && claude.pixels == [20])

        // After clearing or resetting, no scrolling to any host.
        router.clearTarget()
        router.resetTarget()
        await #expect(throws: HostConversationScrollError.targetChanged) { try await router.scroll(pixels: 1) }

        // Preparing the second host fails: nothing is delivered to any host, and the scroll does not land on the previous host either.
        let failingCodex = Port(), failingClaude = Port()
        let failing = HostConversationScrollRouter(codex: failingCodex, claude: failingClaude)
        try await failing.prepare(for: .application(.codexThread(id: "one")))
        failingClaude.fails = true
        await #expect(throws: HostConversationScrollError.targetUnavailable) {
            try await failing.prepare(for: .application(.claudeDesktopSession(sessionID: "two")))
        }
        await #expect(throws: HostConversationScrollError.targetChanged) { try await failing.scroll(pixels: 1) }
        #expect(failingCodex.pixels.isEmpty && failingClaude.pixels.isEmpty)
    }
}
