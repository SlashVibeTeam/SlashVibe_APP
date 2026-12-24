import Foundation
import os
import SlashVibeApplication
import SlashVibeDomain
import Testing

@Suite @MainActor
struct WindowSwitchRoutingTests {
    @Test
    func everyAcceptedTurnReachesTheSwitcherInInputOrder() async throws {
        let switcher = MockWindowSwitcher()
        let voice = makeTestVoiceCoordinator(windowSwitcher: switcher)
        voice.start()
        defer { voice.stop() }

        var expected: [WindowSwitchDirection] = []
        for i in 1...1_000 {
            let forward = i.isMultiple(of: 3) != i.isMultiple(of: 7)
            expected.append(forward ? .next : .previous)
            voice.routePhysicalControlEvent(.init(source: .screen, kind: forward ? .switchBoardNext : .switchBoardPrevious))
            if i.isMultiple(of: 25) {
                try #require(await eventuallyHolds { await switcher.snapshot().count == i })
            }
        }
        #expect(await switcher.snapshot() == expected)
    }

    @Test
    func aFullQueueReportsTheRejectedTurnAndKeepsEarlierTurns() async throws {
        let switcher = PausedWindowSwitcher()
        let warnings = OSAllocatedUnfairLock(initialState: 0)
        let voice = makeTestVoiceCoordinator(windowSwitcher: switcher, logHandler: { message, level in
            if level == .warning, message.contains("window switch rejected") { warnings.withLock { $0 += 1 } }
        })
        voice.start()
        defer { voice.stop() }
        voice.routePhysicalControlEvent(.init(source: .screen, kind: .switchBoardPrevious))
        try #require(switcher.receivedWhilePresentationWasBusy())
        for _ in 0..<32 {
            voice.routePhysicalControlEvent(.init(source: .screen, kind: .switchBoardNext))
        }
        voice.routePhysicalControlEvent(.init(source: .screen, kind: .switchBoardPrevious))
        #expect(warnings.withLock { $0 } == 1)
        await switcher.resume()
        try #require(await eventuallyHolds { await switcher.completed.count == 33 })
        let expected: [WindowSwitchDirection] = [.previous] + Array(repeating: .next, count: 32)
        #expect(await switcher.completed == expected)
    }

    @Test(.bug(id: "window-switch-restart", "The first turn after reactivation could overlap a closing preview"))
    func restartWaitsForTheActiveTurnAndDiscardsPendingTurns() async throws {
        let switcher = PausedWindowSwitcher()
        let voice = makeTestVoiceCoordinator(windowSwitcher: switcher)
        voice.start()
        defer { voice.stop() }
        voice.routePhysicalControlEvent(.init(source: .screen, kind: .switchBoardNext))
        try #require(switcher.receivedWhilePresentationWasBusy())
        voice.routePhysicalControlEvent(.init(source: .screen, kind: .switchBoardNext))
        voice.stop()
        voice.start()
        voice.routePhysicalControlEvent(.init(source: .screen, kind: .switchBoardPrevious))
        await switcher.resume()
        try #require(await eventuallyHolds { await switcher.completed.count == 2 })
        #expect(await switcher.completed == [.next, .previous])
    }
}

private actor PausedWindowSwitcher: WindowSwitchPort {
    private var gate: CheckedContinuation<Void, Never>?
    private let started = DispatchSemaphore(value: 0)
    private var busy = false

    nonisolated func receivedWhilePresentationWasBusy() -> Bool {
        started.wait(timeout: .now() + 2) == .success
    }

    private(set) var completed: [WindowSwitchDirection] = []

    func switchWindow(direction: WindowSwitchDirection) async -> WindowSwitchOutcome {
        guard !busy else { return .unavailable }
        busy = true
        defer { busy = false }
        if completed.isEmpty {
            await withCheckedContinuation { continuation in
                gate = continuation
                started.signal()
            }
        }
        completed.append(direction)
        return .switchedWindow
    }

    func resume() {
        gate?.resume()
        gate = nil
    }
}
