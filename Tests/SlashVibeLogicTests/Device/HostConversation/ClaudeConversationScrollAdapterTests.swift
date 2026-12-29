import AppKit
import os
import Testing
import SlashVibeDomain
import SlashVibeDeviceProtocols
@testable import SlashVibeInfrastructure
@testable import SlashVibeApplication

@HostConversationActor
@Suite
struct ClaudeConversationScrollAdapterTests {
    final class Observation: ConversationScrollWindowSubscription {
        var cancelled = false
        func cancel() { cancelled = true }
    }
    @HostConversationActor
    private final class Fixture {
        let trusted = OSAllocatedUnfairLock(initialState: true)
        var current = true
        var validationPause: ScrollProbePause?
        var resolutions = 0
        var pixels: [Int] = []
        var changed: (@HostConversationActor () -> Void)?
        var observations: [Observation] = []
        var pid: pid_t = 99999
        private func resolve(pid: pid_t, gui: String) -> ConversationScrollTarget {
            resolutions += 1
            #expect(pid == self.pid)
            #expect(gui == "gui")
            return ConversationScrollTarget(pid: 99999, window: AXUIElementCreateApplication(99999),
                windowFrame: CGRect(x: 0, y: 0, width: 1000, height: 800), relativePoint: CGPoint(x: 600, y: 300))
        }

        lazy var adapter = ClaudeConversationScrollAdapter(
            window: ConversationScrollWindow(
                foregroundPID: { [unowned self] in pid },
                isForeground: { [unowned self] in pid == $0 },
                send: { [unowned self] value, _ in pixels.append(value) },
                observe: { [unowned self] _, callback in
                    changed = { callback(.focusChanged) }
                    let observation = Observation()
                    observations.append(observation)
                    return observation
                }
            ),
            resolve: { [unowned self] pid, gui in await self.resolve(pid: pid, gui: gui) },
            current: { [unowned self] _, _ in
                let sampled = await self.current
                await self.validationPause?.wait()
                return sampled
            },
            trusted: { [trusted] in trusted.withLock { $0 } }
        )
    }
    private let anchor = JumpAnchor.application(.claudeDesktopSession(sessionID: "cli"))

    @Test func aWindowFromAnotherProcessCannotBeArmedForScrolling() async throws {
        let f = Fixture()
        f.pid = 99998
        f.adapter.bind(cliSessionID: "cli", guiSessionID: "gui")
        await #expect(throws: HostConversationScrollError.targetUnavailable) { try await f.adapter.prepare(for: anchor) }
        #expect(f.observations.isEmpty && f.pixels.isEmpty)
    }

    @Test func requiresExactBoundSessionAndPermission() async throws {
        let f = Fixture()
        await #expect(throws: HostConversationScrollError.targetUnavailable) { try await f.adapter.prepare(for: anchor) }
        f.adapter.bind(cliSessionID: "other", guiSessionID: "gui")
        await #expect(throws: HostConversationScrollError.targetUnavailable) { try await f.adapter.prepare(for: anchor) }
        f.adapter.bind(cliSessionID: "cli", guiSessionID: "gui")
        f.trusted.withLock { $0 = false }
        await #expect(throws: HostConversationScrollError.permissionMissing) { try await f.adapter.prepare(for: anchor) }
        #expect(f.resolutions == 0 && f.pixels.isEmpty)
    }

    @Test func reentryResolvesAgainAndLostSessionCannotSend() async throws {
        let f = Fixture()
        f.adapter.bind(cliSessionID: "cli", guiSessionID: "gui")
        try await f.adapter.prepare(for: anchor)
        try await f.adapter.scroll(pixels: -10)
        f.adapter.clearTarget()
        await #expect(throws: HostConversationScrollError.targetChanged) { try await f.adapter.scroll(pixels: 10) }
        try await f.adapter.prepare(for: anchor)
        #expect(f.resolutions == 2 && f.observations[0].cancelled)
        f.current = false
        await #expect(throws: HostConversationScrollError.targetChanged) { try await f.adapter.scroll(pixels: 10) }
        f.current = true
        await #expect(throws: HostConversationScrollError.targetChanged) { try await f.adapter.scroll(pixels: 10) }
        #expect(f.pixels == [-10])
    }

    @Test func windowChangeAndPermissionRevocationInvalidateTarget() async throws {
        let f = Fixture()
        f.adapter.bind(cliSessionID: "cli", guiSessionID: "gui")
        try await f.adapter.prepare(for: anchor)
        f.changed?()
        await #expect(throws: HostConversationScrollError.targetChanged) { try await f.adapter.scroll(pixels: 10) }
        try await f.adapter.prepare(for: anchor)
        f.trusted.withLock { $0 = false }
        await #expect(throws: HostConversationScrollError.targetChanged) { try await f.adapter.scroll(pixels: 10) }
        #expect(f.pixels.isEmpty)
    }

    @Test(.bug(id: "scroll-focus-during-validation", "An old frame can reach the new foreground application before its notification"))
    func losingForegroundDuringValidationDropsTheFrameWithoutANotification() async throws {
        let f = Fixture()
        f.adapter.bind(cliSessionID: "cli", guiSessionID: "gui")
        try await f.adapter.prepare(for: anchor)
        let pause = ScrollProbePause()
        f.validationPause = pause
        let frame = Task { try await f.adapter.scroll(pixels: 8) }
        try #require(await eventuallyHolds { await pause.entered })
        f.pid = 99998
        pause.resume()
        await #expect(throws: HostConversationScrollError.targetChanged) { try await frame.value }
        #expect(f.pixels.isEmpty)
    }

    @Test func reenteringTheSameSessionDropsThePendingFrameAndKeepsTheNewGesture() async throws {
        let f = Fixture()
        f.adapter.bind(cliSessionID: "cli", guiSessionID: "gui")
        try await f.adapter.prepare(for: anchor)
        let pause = ScrollProbePause()
        f.validationPause = pause
        let frame = Task { try await f.adapter.scroll(pixels: 8) }
        try #require(await eventuallyHolds { await pause.entered })
        f.adapter.bind(cliSessionID: "cli", guiSessionID: "gui")
        try await f.adapter.prepare(for: anchor)
        pause.resume()
        await #expect(throws: HostConversationScrollError.targetChanged) { try await frame.value }
        try await f.adapter.scroll(pixels: -9)
        #expect(f.pixels == [-9])
    }

    @Test func calibrationRejectsSidebarComposerOverlapAndAmbiguity() {
        let window = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let composer = CGRect(x: 320, y: 650, width: 600, height: 100)
        let body = CGRect(x: 300, y: 100, width: 650, height: 500)
        let sidebar = CGRect(x: 0, y: 100, width: 250, height: 650)
        #expect(ClaudeConversationScrollCalibration.point(window: window, composers: [composer], areas: [body, sidebar]) == CGPoint(x: 620, y: 350))
        #expect(ClaudeConversationScrollCalibration.point(window: window, composers: [composer], areas: [window]) == nil)
        #expect(ClaudeConversationScrollCalibration.point(window: window, composers: [composer], areas: [body, body]) == nil)
        #expect(ClaudeConversationScrollCalibration.point(window: window, composers: [], areas: [body]) == nil)
    }

    @Test func sessionURLsMustMatchExactLocalSession() throws {
        #expect(ClaudeConversationScrollTargetResolver.matches(try #require(URL(string: "https://claude.ai/epitaxy/local_gui")), guiSessionID: "gui"))
        #expect(!ClaudeConversationScrollTargetResolver.matches(try #require(URL(string: "https://claude.ai/epitaxy/local_other")), guiSessionID: "gui"))
        #expect(!ClaudeConversationScrollTargetResolver.matches(try #require(URL(string: "https://example.com/epitaxy/local_gui")), guiSessionID: "gui"))
    }
    @Test func simulatedClaudeGestureTraversesCoordinatorRouterAndAdapter() async throws {
        let f = Fixture()
        f.adapter.bind(cliSessionID: "cli", guiSessionID: "gui")
        let fixture = ScrollFixture(codex: f.adapter, claude: f.adapter)
        try await fixture.open(anchor)
        let coordinator = fixture.session
        func directive(_ direction: USBInputReport.HostScroll) -> HostScrollDirective {
            HostScrollDirective(direction: direction,
                target: direction == .none ? nil : USBInputReport.Target(taskID: 10, snapshotNumber: 20))
        }
        coordinator.receive(directive(.down), now: 0)
        await coordinator.tick(now: 0)
        await coordinator.tick(now: 0.05)
        #expect(!f.pixels.isEmpty && f.pixels.allSatisfy { $0 > 0 })
        coordinator.receive(directive(.none), now: 0.06)
        await coordinator.tick(now: 0.5)
        let stoppedCount = f.pixels.count
        await coordinator.tick(now: 1)
        #expect(f.pixels.count == stoppedCount)
        coordinator.receive(directive(.up), now: 1.1)
        await coordinator.tick(now: 1.1)
        await coordinator.tick(now: 1.4)
        #expect(f.pixels.last.map { $0 < 0 } == true)
        f.current = false
        await coordinator.tick(now: 1.45)
        let lostCount = f.pixels.count
        f.current = true
        await coordinator.tick(now: 1.5)
        #expect(f.pixels.count == lostCount)
        coordinator.cancelScroll()
        await coordinator.tick(now: 1.6)
        #expect(f.pixels.count == lostCount)
    }

}
