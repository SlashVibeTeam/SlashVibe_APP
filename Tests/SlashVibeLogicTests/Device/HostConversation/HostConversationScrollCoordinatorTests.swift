import Foundation
import Testing
import SlashVibeDomain
import SlashVibeDeviceProtocols
@testable import SlashVibeApplication

@HostConversationActor
@Suite
struct HostConversationScrollCoordinatorTests {
    private let anchor = JumpAnchor.application(.codexThread(id: "target"))
    private func directive(
        _ direction: USBInputReport.HostScroll, task: UInt64 = 10, snapshot: UInt64 = 20
    ) -> HostScrollDirective {
        HostScrollDirective(
            direction: direction,
            target: direction == .none ? nil : USBInputReport.Target(taskID: task, snapshotNumber: snapshot))
    }

    @Test
    nonisolated func releasingBeforeTakeoverCannotStartScrollingAfterALateGrant() {
        var scroll = HostConversationScrollCoordinator()
        let target = USBInputReport.Target(taskID: 10, snapshotNumber: 20)
        let down = HostScrollDirective(direction: .down, target: target)
        let release = HostScrollDirective(direction: .none, target: nil)
        let anchor = JumpAnchor.application(.codexThread(id: "target"))
        _ = scroll.receive(down, anchor: anchor, allowed: false, now: 0)
        let waiting = scroll.nextFrame(allowed: false, now: 0.1)
        #expect(waiting == .wait)
        _ = scroll.receive(release, anchor: nil, allowed: false, now: 0.11)
        let late = scroll.nextFrame(allowed: true, now: 0.15)
        #expect(late == .wait)

        _ = scroll.receive(down, anchor: anchor, allowed: true, now: 0.2)
        let next = scroll.nextFrame(allowed: true, now: 0.3)
        #expect(next == .prepare)
        scroll.prepared(now: 0.3)
        let frame = scroll.nextFrame(allowed: true, now: 0.35)
        guard case .send(let pixels) = frame else { Issue.record("Expected a scroll frame"); return }
        #expect(pixels > 0)
    }

    @Test(.bug(id: "expired-host-scroll-tap"))
    func aTapCannotStartAfterItsEntireMotionWindowElapsedDuringCalibration() {
        var scroll = HostConversationScrollCoordinator()
        _ = scroll.receive(directive(.down), anchor: anchor, allowed: true, now: 0)
        let frame = scroll.nextFrame(allowed: true, now: 0)
        #expect(frame == .prepare)
        _ = scroll.receive(directive(.none), anchor: nil, allowed: true, now: 0.01)
        scroll.prepared(now: 1)
        let late = scroll.nextFrame(allowed: true, now: 1.05)
        #expect(late == .stop)
    }

    @Test
    func aTapAfterHandoffScrollsEvenWhenBothEdgesPrecedeTheFirstFrame() async throws {
        let port = ScrollPortDouble()
        let fixture = ScrollFixture(codex: port, claude: port)
        let coordinator = fixture.session
        try await fixture.open(anchor)
        coordinator.receive(directive(.down), now: 0)
        coordinator.receive(directive(.none), now: 0.01)
        await coordinator.tick(now: 0.02)
        await coordinator.tick(now: 0.07)
        #expect(port.pixels.first.map { $0 > 0 } == true)
        await coordinator.tick(now: 1)
        #expect(port.pixels.count == 1)
    }

    @Test(arguments: [HostConversationScrollError.targetChanged, .targetUnavailable])
    func aHeldGestureCanRetryUnavailableCalibrationButCannotFollowAnotherWindow(
        failure: HostConversationScrollError
    ) async throws {
        let port = ScrollPortDouble()
        let fixture = ScrollFixture(codex: port, claude: port)
        let coordinator = fixture.session
        try await fixture.begin(anchor)
        coordinator.receive(directive(.down), now: 0)
        await coordinator.tick(now: 0)

        let pause = ScrollProbePause()
        port.preparePause = pause
        port.preparationFailures = [failure]
        try await fixture.finish(anchor)
        try #require(await eventuallyHolds { await pause.entered })
        // A subsequent lookup can succeed even though the foreground window now belongs to another session.
        pause.resume()
        await coordinator.tick(now: 0.1)
        await coordinator.tick(now: 0.15)
        if failure == .targetUnavailable {
            #expect(port.pixels.first.map { $0 > 0 } == true)
            return
        }
        coordinator.receive(directive(.up), now: 0.2)
        await coordinator.tick(now: 0.2)
        await coordinator.tick(now: 0.25)
        #expect(port.pixels.isEmpty)

        try await fixture.open(anchor)
        coordinator.receive(directive(.up), now: 0.3)
        await coordinator.tick(now: 0.3)
        await coordinator.tick(now: 0.35)
        #expect(port.pixels.first.map { $0 < 0 } == true)
    }

    @Test
    func aHoldScrollsWithoutFurtherReportsAndReversalDropsTheOldDirection() async throws {
        let port = ScrollPortDouble()
        let fixture = ScrollFixture(codex: port, claude: port)
        let coordinator = fixture.session
        try await fixture.open(anchor)
        coordinator.receive(directive(.down), now: 0)
        await coordinator.tick(now: 0)
        await coordinator.tick(now: 0.5)
        let afterHalfSecond = port.pixels.count
        // The device no longer reports while held: no renewal, and scrolling does not stop.
        await coordinator.tick(now: 2)
        #expect(port.pixels.count > afterHalfSecond && port.pixels.allSatisfy { $0 > 0 })

        coordinator.receive(directive(.up), now: 2.1)
        await coordinator.tick(now: 2.1)
        await coordinator.tick(now: 2.2)
        #expect(port.pixels.last! < 0)

        // After returning to center it decelerates to a stop, and then there is no more displacement.
        coordinator.receive(directive(.none), now: 2.3)
        for frame in 0..<60 { await coordinator.tick(now: 2.3 + Double(frame) * 0.02) }
        let settled = port.pixels.count
        for frame in 0..<20 { await coordinator.tick(now: 4 + Double(frame) * 0.02) }
        #expect(port.pixels.count == settled)
    }

    @Test
    func anotherTasksScrollReplacesTheCurrentOneAndNeedsItsOwnHandoff() async throws {
        let port = ScrollPortDouble()
        let fixture = ScrollFixture(codex: port, claude: port)
        let coordinator = fixture.session
        try await fixture.open(anchor)
        coordinator.receive(directive(.down), now: 0)
        await coordinator.tick(now: 0)
        let preparations = port.preparations

        // The scroll of a new task has no takeover position: the current one stops, and the new one does not start.
        coordinator.receive(directive(.down, task: 11), now: 0.1)
        await coordinator.tick(now: 0.2)
        await coordinator.tick(now: 0.3)
        #expect(port.preparations == preparations)
        let stopped = port.pixels.count
        await coordinator.tick(now: 0.5)
        #expect(port.pixels.count == stopped)

        let otherAnchor = JumpAnchor.application(.codexThread(id: "other"))
        try await fixture.open(otherAnchor, task: 11)
        coordinator.receive(directive(.down, task: 11), now: 0.6)
        await coordinator.tick(now: 0.6)
        await coordinator.tick(now: 0.7)
        #expect(port.preparations == preparations + 1 && port.pixels.count > stopped)
        // Adopting a newer snapshot for the same task does not count as a new scroll.
        coordinator.receive(directive(.down, task: 11, snapshot: 99), now: 0.8)
        await coordinator.tick(now: 0.8)
        #expect(port.preparations == preparations + 1)
    }

    @Test(arguments: [true, false])
    func aTapReleasedDuringCalibrationScrollsOnlyForTheSameHandoff(disconnect: Bool) async throws {
        let port = ScrollPortDouble()
        let fixture = ScrollFixture(codex: port, claude: port)
        let coordinator = fixture.session
        let pause = ScrollProbePause()
        port.preparationFailures = [.targetUnavailable]
        try await fixture.open(anchor)
        try #require(await eventuallyHolds { await port.preparations == 1 })
        port.preparePause = pause
        coordinator.receive(directive(.down), now: 0)
        let calibration = Task { await coordinator.tick(now: 0) }
        try #require(await eventuallyHolds { await pause.entered })
        coordinator.receive(directive(.none), now: 0.015)
        if disconnect { coordinator.reset() }
        pause.resume()
        await calibration.value
        await coordinator.tick(now: 0.05)
        if disconnect {
            #expect(port.pixels.isEmpty)
            return
        }
        #expect(port.pixels.first.map { $0 > 0 } == true)
        await coordinator.tick(now: 1)
        #expect(port.pixels.count == 1)
    }

    @Test
    func reversingDuringFocusValidationDropsTheOldFrameAndKeepsTheNewDirection() async throws {
        let port = ScrollPortDouble()
        let fixture = ScrollFixture(codex: port, claude: port)
        let coordinator = fixture.session
        try await fixture.open(anchor)
        coordinator.receive(directive(.down), now: 0)
        await coordinator.tick(now: 0)
        let pause = ScrollProbePause()
        port.scrollPause = pause
        let old = Task { await coordinator.tick(now: 0.05) }
        try #require(await eventuallyHolds { await pause.entered })
        coordinator.receive(directive(.up), now: 0.06)
        pause.resume()
        await old.value
        await coordinator.tick(now: 0.12)
        #expect(port.pixels.count == 1 && port.pixels.first.map { $0 < 0 } == true)
    }

    @Test
    func cancelAndScrollFailureStopUntilTheNextRequest() async throws {
        let port = ScrollPortDouble()
        let fixture = ScrollFixture(codex: port, claude: port)
        let coordinator = fixture.session
        try await fixture.open(anchor)
        coordinator.receive(directive(.down), now: 0)
        await coordinator.tick(now: 0)
        coordinator.cancelScroll()
        let cancelled = port.pixels.count
        await coordinator.tick(now: 0.2)
        #expect(port.pixels.count == cancelled)

        coordinator.receive(directive(.down), now: 0.3)
        await coordinator.tick(now: 0.3)
        port.fail = true
        await coordinator.tick(now: 0.35)
        port.fail = false
        let failed = port.pixels.count
        await coordinator.tick(now: 0.5)
        #expect(port.pixels.count == failed)

        coordinator.receive(directive(.down), now: 0.6)
        await coordinator.tick(now: 0.6)
        await coordinator.tick(now: 0.65)
        #expect(port.pixels.count > failed)

        // No scroll direction, or the scroll has no task target: no preparation, no displacement.
        let idlePort = ScrollPortDouble()
        let idle = ScrollFixture(codex: idlePort, claude: idlePort).session
        idle.receive(directive(.none), now: 0)
        idle.receive(HostScrollDirective(direction: .up, target: nil), now: 0.1)
        await idle.tick(now: 0.2)
        #expect(idlePort.preparations == 0 && idlePort.pixels.isEmpty)
    }
}

@HostConversationActor
struct ScrollFixture {
    let session: ScreenHostSession
    private let jump = HandoffJumpDouble()

    init(codex: any HostConversationScrollPort, claude: any HostConversationScrollPort) {
        session = ScreenHostSession(
            externalAppFocus: nil, jumpPort: jump,
            scrollRouter: HostConversationScrollRouter(codex: codex, claude: claude),
            automaticFrames: false, log: { _, _ in })
    }

    func begin(_ anchor: JumpAnchor, task: UInt64 = 10) async throws {
        let count = jump.opened.count
        let action = ScreenSemanticInteractionAction(
            kind: .openHostSession, taskID: task, snapshotSequence: 20, operationNumber: UInt32(count + 1))
        session.open(action: action, anchor: anchor, bindingGeneration: nil)
        try #require(await eventuallyHolds { await jump.opened.count == count + 1 })
    }

    func finish(_ anchor: JumpAnchor, task: UInt64 = 10) async throws {
        jump.finish()
        try #require(await eventuallyHolds {
            await session.handoff.scrollAnchor(taskID: task, requireCompleted: true) == anchor
        })
    }

    func open(_ anchor: JumpAnchor, task: UInt64 = 10) async throws {
        try await begin(anchor, task: task)
        try await finish(anchor, task: task)
    }
}

@HostConversationActor
final class ScrollPortDouble: HostConversationScrollPort {
    var prepared: [JumpAnchor] = []
    var preparations: Int { prepared.count }
    var pixels: [Int] = []
    var fail = false
    var preparationFailures: [HostConversationScrollError] = []
    var preparePause: ScrollProbePause?
    var scrollPause: ScrollProbePause?
    func prepare(for anchor: JumpAnchor) async throws(HostConversationScrollError) {
        prepared.append(anchor)
        let failure = preparationFailures.isEmpty ? nil : preparationFailures.removeFirst()
        await preparePause?.wait()
        if let failure { throw failure }
    }
    func scroll(pixels: Int, stillCurrent: () -> Bool) async throws(HostConversationScrollError) {
        await scrollPause?.wait()
        if !stillCurrent() { throw .targetChanged }
        if fail { throw .targetChanged }
        self.pixels.append(pixels)
    }
    func clearTarget() {}
}

/// The next probe can stay in flight while the Screen or the foreground window changes.
@HostConversationActor
final class ScrollProbePause {
    private var pending: CheckedContinuation<Void, Never>?
    private(set) var entered = false

    func wait() async {
        guard !entered else { return }
        await withCheckedContinuation {
            pending = $0
            entered = true
        }
    }

    func resume() {
        pending?.resume()
        pending = nil
    }
}
