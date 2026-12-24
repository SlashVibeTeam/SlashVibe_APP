import Testing
import SlashVibeDomain
import SlashVibeDeviceProtocols
@testable import SlashVibeApplication

@MainActor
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
    private func make(_ port: ScrollPortDouble, _ gate: ScrollGateDouble) -> HostConversationScrollCoordinator {
        HostConversationScrollCoordinator(port: port, canScroll: { _ in gate.ready }, log: { _, _ in }, automaticFrames: false)
    }

    @Test
    func scrollingWaitsForTheHandoffAndARequestThatEndedBeforeItIsDropped() async {
        let port = ScrollPortDouble(), gate = ScrollGateDouble()
        let coordinator = make(port, gate)
        coordinator.receive(directive(.down), anchor: anchor, now: 0)
        await coordinator.tick(now: 0.1)
        #expect(port.preparations == 0)
        coordinator.receive(directive(.none), anchor: nil, now: 0.11)
        gate.ready = true
        await coordinator.tick(now: 0.15)
        #expect(port.preparations == 0 && port.pixels.isEmpty)

        // A new scroll after the takeover completes starts as usual.
        coordinator.receive(directive(.down), anchor: anchor, now: 0.2)
        await coordinator.tick(now: 0.3)
        await coordinator.tick(now: 0.35)
        #expect(port.preparations == 1 && port.pixels.last! > 0)
    }

    @Test
    func aTapAfterHandoffScrollsEvenWhenBothEdgesPrecedeTheFirstFrame() async {
        let port = ScrollPortDouble(), gate = ScrollGateDouble()
        gate.ready = true
        let coordinator = make(port, gate)
        coordinator.calibrateAfterHandoff(for: anchor)
        coordinator.receive(directive(.down), anchor: anchor, now: 0)
        coordinator.receive(directive(.none), anchor: nil, now: 0.01)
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
        let port = ScrollPortDouble(), gate = ScrollGateDouble()
        let coordinator = make(port, gate)
        coordinator.receive(directive(.down), anchor: anchor, now: 0)
        await coordinator.tick(now: 0)

        let pause = ScrollProbePause()
        port.preparePause = pause
        port.nextPreparationFailure = failure
        gate.ready = true
        coordinator.calibrateAfterHandoff(for: anchor)
        try #require(await eventuallyHolds { await pause.entered })
        // A subsequent lookup can succeed even though the foreground window now belongs to another session.
        pause.resume()
        await coordinator.tick(now: 0.1)
        await coordinator.tick(now: 0.15)
        if failure == .targetUnavailable {
            #expect(port.pixels.first.map { $0 > 0 } == true)
            return
        }
        coordinator.receive(directive(.up), anchor: anchor, now: 0.2)
        await coordinator.tick(now: 0.2)
        await coordinator.tick(now: 0.25)
        #expect(port.pixels.isEmpty)

        coordinator.cancel()
        coordinator.calibrateAfterHandoff(for: anchor)
        coordinator.receive(directive(.up), anchor: anchor, now: 0.3)
        await coordinator.tick(now: 0.3)
        await coordinator.tick(now: 0.35)
        #expect(port.pixels.first.map { $0 < 0 } == true)
    }

    @Test
    func aHoldScrollsWithoutFurtherReportsAndReversalDropsTheOldDirection() async {
        let port = ScrollPortDouble(), gate = ScrollGateDouble()
        gate.ready = true
        let coordinator = make(port, gate)
        coordinator.receive(directive(.down), anchor: anchor, now: 0)
        await coordinator.tick(now: 0)
        await coordinator.tick(now: 0.5)
        let afterHalfSecond = port.pixels.count
        // The device no longer reports while held: no renewal, and scrolling does not stop.
        await coordinator.tick(now: 2)
        #expect(port.pixels.count > afterHalfSecond && port.pixels.allSatisfy { $0 > 0 })

        coordinator.receive(directive(.up), anchor: anchor, now: 2.1)
        await coordinator.tick(now: 2.1)
        await coordinator.tick(now: 2.2)
        #expect(port.pixels.last! < 0)

        // After returning to center it decelerates to a stop, and then there is no more displacement.
        coordinator.receive(directive(.none), anchor: nil, now: 2.3)
        for frame in 0..<60 { await coordinator.tick(now: 2.3 + Double(frame) * 0.02) }
        let settled = port.pixels.count
        for frame in 0..<20 { await coordinator.tick(now: 4 + Double(frame) * 0.02) }
        #expect(port.pixels.count == settled)
    }

    @Test
    func anotherTasksScrollReplacesTheCurrentOneAndNeedsItsOwnHandoff() async {
        let port = ScrollPortDouble(), gate = ScrollGateDouble()
        gate.ready = true
        let coordinator = make(port, gate)
        coordinator.receive(directive(.down), anchor: anchor, now: 0)
        await coordinator.tick(now: 0)
        let preparations = port.preparations

        // The scroll of a new task has no takeover position: the current one stops, and the new one does not start.
        coordinator.receive(directive(.down, task: 11), anchor: nil, now: 0.1)
        await coordinator.tick(now: 0.2)
        await coordinator.tick(now: 0.3)
        #expect(port.preparations == preparations)
        let stopped = port.pixels.count
        await coordinator.tick(now: 0.5)
        #expect(port.pixels.count == stopped)

        let otherAnchor = JumpAnchor.application(.codexThread(id: "other"))
        coordinator.receive(directive(.down, task: 11), anchor: otherAnchor, now: 0.6)
        await coordinator.tick(now: 0.6)
        await coordinator.tick(now: 0.7)
        #expect(port.preparations == preparations + 1 && port.pixels.count > stopped)
        // Adopting a newer snapshot for the same task does not count as a new scroll.
        coordinator.receive(directive(.down, task: 11, snapshot: 99), anchor: nil, now: 0.8)
        await coordinator.tick(now: 0.8)
        #expect(port.preparations == preparations + 1)
    }

    @Test(arguments: [true, false])
    func aTapReleasedDuringCalibrationScrollsOnlyForTheSameHandoff(disconnect: Bool) async throws {
        let port = ScrollPortDouble(), gate = ScrollGateDouble()
        gate.ready = true
        let coordinator = make(port, gate)
        let pause = ScrollProbePause()
        port.preparePause = pause
        coordinator.receive(directive(.down), anchor: anchor, now: 0)
        let calibration = Task { await coordinator.tick(now: 0) }
        try #require(await eventuallyHolds { await pause.entered })
        coordinator.receive(directive(.none), anchor: nil, now: 0.015)
        if disconnect { coordinator.resetSession() }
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
        let port = ScrollPortDouble(), gate = ScrollGateDouble()
        gate.ready = true
        let coordinator = make(port, gate)
        coordinator.receive(directive(.down), anchor: anchor, now: 0)
        await coordinator.tick(now: 0)
        let pause = ScrollProbePause()
        port.scrollPause = pause
        let old = Task { await coordinator.tick(now: 0.05) }
        try #require(await eventuallyHolds { await pause.entered })
        coordinator.receive(directive(.up), anchor: anchor, now: 0.06)
        pause.resume()
        await old.value
        await coordinator.tick(now: 0.12)
        #expect(port.pixels.count == 1 && port.pixels.first.map { $0 < 0 } == true)
    }

    @Test
    func cancelAndScrollFailureStopUntilTheNextRequest() async {
        let port = ScrollPortDouble(), gate = ScrollGateDouble()
        gate.ready = true
        let coordinator = make(port, gate)
        coordinator.receive(directive(.down), anchor: anchor, now: 0)
        await coordinator.tick(now: 0)
        coordinator.cancel()
        let cancelled = port.pixels.count
        await coordinator.tick(now: 0.2)
        #expect(port.pixels.count == cancelled)

        coordinator.receive(directive(.down), anchor: anchor, now: 0.3)
        await coordinator.tick(now: 0.3)
        port.fail = true
        await coordinator.tick(now: 0.35)
        port.fail = false
        let failed = port.pixels.count
        await coordinator.tick(now: 0.5)
        #expect(port.pixels.count == failed)

        coordinator.receive(directive(.down), anchor: anchor, now: 0.6)
        await coordinator.tick(now: 0.6)
        await coordinator.tick(now: 0.65)
        #expect(port.pixels.count > failed)

        // No scroll direction, or the scroll has no task target: no preparation, no displacement.
        let idlePort = ScrollPortDouble(), idleGate = ScrollGateDouble()
        idleGate.ready = true
        let idle = make(idlePort, idleGate)
        idle.receive(directive(.none), anchor: anchor, now: 0)
        idle.receive(HostScrollDirective(direction: .up, target: nil), anchor: anchor, now: 0.1)
        await idle.tick(now: 0.2)
        #expect(idlePort.preparations == 0 && idlePort.pixels.isEmpty)
    }
}

@MainActor
private final class ScrollGateDouble { var ready = false }
@MainActor
private final class ScrollPortDouble: HostConversationScrollPort {
    var preparations = 0
    var pixels: [Int] = []
    var fail = false
    var nextPreparationFailure: HostConversationScrollError?
    var preparePause: ScrollProbePause?
    var scrollPause: ScrollProbePause?
    func prepare(for anchor: JumpAnchor) async throws(HostConversationScrollError) {
        preparations += 1
        let failure = nextPreparationFailure
        nextPreparationFailure = nil
        await preparePause?.wait()
        if let failure { throw failure }
    }
    func scroll(pixels: Int, stillCurrent: @MainActor () -> Bool) async throws(HostConversationScrollError) {
        await scrollPause?.wait()
        if !stillCurrent() { throw .targetChanged }
        if fail { throw .targetChanged }
        self.pixels.append(pixels)
    }
    func clearTarget() {}
}

/// The next probe can stay in flight while the Screen or the foreground window changes.
@MainActor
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
