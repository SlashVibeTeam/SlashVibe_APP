import Foundation
import os
import SlashVibeDeviceProtocols
@testable import SlashVibeApplication
import SlashVibeDomain
import Testing

@Suite
struct DisplaySnapshotSchedulerTests {
    @Test
    func updateArrivingDuringSendIsDeliveredAsLatestFollowUp() async throws {
        let clock = SnapshotSchedulerImmediateClock()
        let gate = SnapshotSchedulerGate()
        let scheduler = ScreenDisplay(
            sleepClock: clock,
            rebuildDebounceDuration: .zero,
            rebuildMinimumInterval: 0
        )
        let reasons = OSAllocatedUnfairLock(initialState: [String]())

        await scheduler.scheduleSend(force: false, reason: "first") { _, reason in
            let count = reasons.withLock { values in
                values.append(reason)
                return values.count
            }
            if count == 1 {
                await gate.wait()
            }
            return false
        }
        try #require(await eventuallyHolds { reasons.withLock { $0.count == 1 } })
        await scheduler.scheduleSend(force: false, reason: "second") { _, reason in
            reasons.withLock { $0.append(reason) }
            return false
        }
        await gate.release()
        try #require(await eventuallyHolds { reasons.withLock { $0.count == 2 } })

        #expect(reasons.withLock { $0 } == ["first", "second"])
    }

    @Test
    func pendingRequestsUseLatestReasonAndPreserveForce() async throws {
        let clock = SnapshotSchedulerManualClock()
        let scheduler = ScreenDisplay(
            sleepClock: clock,
            rebuildDebounceDuration: .zero,
            rebuildMinimumInterval: 0
        )
        let sends = OSAllocatedUnfairLock(initialState: [(Bool, String)]())

        await scheduler.scheduleSend(force: false, reason: "first") { force, reason in
            sends.withLock { $0.append((force, reason)) }
            return false
        }
        await scheduler.scheduleSend(force: true, reason: "latest") { force, reason in
            sends.withLock { $0.append((force, reason)) }
            return false
        }
        try #require(await eventuallyHolds { await clock.sleepingCount > 0 })
        await clock.advance()
        try #require(await eventuallyHolds { sends.withLock { $0.count == 1 } })

        #expect(sends.withLock { $0.first?.0 } == true)
        #expect(sends.withLock { $0.first?.1 } == "latest")
    }

    @Test
    func changedContentRetainsFollowUpWithoutExplicitRequest() async throws {
        let scheduler = ScreenDisplay(
            sleepClock: SnapshotSchedulerImmediateClock(),
            rebuildDebounceDuration: .zero,
            rebuildMinimumInterval: 0
        )
        let sendCount = OSAllocatedUnfairLock(initialState: 0)
        await scheduler.scheduleSend(force: false, reason: "changed") { _, _ in
            sendCount.withLock { $0 += 1; return $0 == 1 }
        }
        try #require(await eventuallyHolds { sendCount.withLock { $0 == 2 } })
        #expect(sendCount.withLock { $0 } == 2)
        await scheduler.cancel()
    }

    @Test
    func cancelledDelayedSendCannotWriteAndLaterRequestStillSends() async throws {
        let clock = SnapshotSchedulerManualClock()
        let scheduler = ScreenDisplay(
            sleepClock: clock,
            rebuildDebounceDuration: .seconds(1),
            rebuildMinimumInterval: 0
        )
        let sends = OSAllocatedUnfairLock(initialState: [String]())

        await scheduler.scheduleSend(force: true, reason: "cancelled") { _, reason in
            sends.withLock { $0.append(reason) }
            return false
        }
        try #require(await eventuallyHolds { await clock.sleepingCount == 1 })
        let cancelled = await scheduler.cancel()
        await clock.advance()
        for task in cancelled { await task.value }

        await scheduler.scheduleSend(force: true, reason: "again") { _, reason in
            sends.withLock { $0.append(reason) }
            return false
        }
        try #require(await eventuallyHolds { await clock.sleepingCount == 1 })
        await clock.advance()
        try #require(await eventuallyHolds { sends.withLock { $0.count == 1 } })
        #expect(sends.withLock { $0 } == ["again"])
    }
}

struct SnapshotSchedulerImmediateClock: SleepClock {
    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
    }
}

actor SnapshotSchedulerManualClock: SleepClock {
    private var continuations: [CheckedContinuation<Void, Error>] = []

    var sleepingCount: Int { continuations.count }

    func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
            self.continuations.append(continuation)
        }
    }


    func advance() {
        guard !continuations.isEmpty else { return }
        continuations.removeFirst().resume()
    }
}

actor SnapshotSchedulerGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
