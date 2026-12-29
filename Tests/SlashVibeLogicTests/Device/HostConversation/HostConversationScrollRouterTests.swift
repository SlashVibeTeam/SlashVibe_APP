import Testing
import SlashVibeDomain
import SlashVibeDeviceProtocols
@testable import SlashVibeApplication

@HostConversationActor
@Suite
struct HostConversationScrollRouterTests {
    private func directive(_ direction: USBInputReport.HostScroll) -> HostScrollDirective {
        HostScrollDirective(
            direction: direction,
            target: direction == .none ? nil : USBInputReport.Target(taskID: 10, snapshotNumber: 20))
    }

    @Test func lateCalibrationCannotRedirectANewerHandoffToThePreviousHost() async throws {
        let codex = ScrollPortDouble(), claude = ScrollPortDouble()
        let fixture = ScrollFixture(codex: codex, claude: claude)
        let first = JumpAnchor.application(.codexThread(id: "one"))
        let second = JumpAnchor.application(.claudeDesktopSession(sessionID: "two"))
        let pause = ScrollProbePause()
        // Pause the gesture's retry, so the old frame really is awaiting its own probe.
        codex.preparationFailures = [.targetUnavailable]
        try await fixture.open(first)
        try #require(await eventuallyHolds { await codex.preparations == 1 })
        codex.preparePause = pause
        fixture.session.receive(directive(.down), now: 0)
        let oldCalibration = Task { await fixture.session.tick(now: 0.1) }
        try #require(await eventuallyHolds { await pause.entered })

        try await fixture.open(second)
        fixture.session.receive(directive(.down), now: 0.2)
        pause.resume()
        await oldCalibration.value
        await fixture.session.tick(now: 0.3)
        await fixture.session.tick(now: 0.35)
        #expect(codex.pixels.isEmpty)
        #expect(claude.pixels.count == 1 && claude.pixels.first.map { $0 > 0 } == true)
    }

    @Test func aPendingFrameCannotScrollThePreviousHostAfterHandoff() async throws {
        let codex = ScrollPortDouble(), claude = ScrollPortDouble()
        let fixture = ScrollFixture(codex: codex, claude: claude)
        try await fixture.open(.application(.codexThread(id: "one")))
        fixture.session.receive(directive(.down), now: 0)
        await fixture.session.tick(now: 0.05)

        let pause = ScrollProbePause()
        codex.scrollPause = pause
        let oldFrame = Task { await fixture.session.tick(now: 0.1) }
        try #require(await eventuallyHolds { await pause.entered })

        try await fixture.open(.application(.claudeDesktopSession(sessionID: "two")))
        fixture.session.receive(directive(.down), now: 0.2)
        pause.resume()
        await oldFrame.value
        await fixture.session.tick(now: 0.3)
        await fixture.session.tick(now: 0.35)
        #expect(codex.pixels.isEmpty)
        #expect(claude.pixels.count == 1 && claude.pixels.first.map { $0 > 0 } == true)
    }

    @Test(arguments: [true, false])
    func onlyAMatchingReturnRevokesAFrameDuringFocusValidation(matches: Bool) async throws {
        let codex = ScrollPortDouble()
        let fixture = ScrollFixture(codex: codex, claude: ScrollPortDouble())
        try await fixture.open(.application(.codexThread(id: "one")))
        fixture.session.receive(directive(.down), now: 0)
        await fixture.session.tick(now: 0)

        let pause = ScrollProbePause()
        codex.scrollPause = pause
        let frame = Task { await fixture.session.tick(now: 0.05) }
        try #require(await eventuallyHolds { await pause.entered })
        let accepted = fixture.session.requestReturn(ScreenSemanticInteractionAction(
            kind: .returnHostSession, taskID: 10, snapshotSequence: 99, operationNumber: matches ? 1 : 2))
        pause.resume()
        await frame.value

        #expect(accepted == matches)
        #expect(codex.pixels.count == (matches ? 0 : 1))
    }

    @Test func failedPreparationCannotDeliverToPreviousHost() async throws {
        let codex = ScrollPortDouble(), claude = ScrollPortDouble()
        let fixture = ScrollFixture(codex: codex, claude: claude)
        try await fixture.open(.application(.codexThread(id: "one")))
        fixture.session.receive(directive(.down), now: 0)
        await fixture.session.tick(now: 0.05)
        await fixture.session.tick(now: 0.1)
        #expect(codex.pixels.contains(where: { $0 > 0 }))
        let codexPixelCount = codex.pixels.count

        claude.preparationFailures = [.targetUnavailable, .targetUnavailable]
        try await fixture.open(.application(.claudeDesktopSession(sessionID: "two")))
        fixture.session.receive(directive(.up), now: 0.2)
        await fixture.session.tick(now: 0.25)
        await fixture.session.tick(now: 0.3)
        #expect(claude.pixels.isEmpty && codex.pixels.count == codexPixelCount)
    }
}
