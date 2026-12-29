import Foundation
import SlashVibeApplication
import SlashVibeDomain
import Testing

@Suite("HomeStatsCoordinator")
struct HomeStatsCoordinatorTests {
    @Test(.bug(id: "home-stats-repeated-start", "A second start cancelled the only subscription to token writes"))
    func repeatedStartStillRefreshesOnceAfterAWrite() async throws {
        let store = ControlledUsageStore()
        let (stream, writes) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingOldest(1))
        let stats = HomeStatsCoordinator(store: store, completions: stream)

        await stats.start()
        try await store.complete(1, with: .success(MonthlyUsageStats(promptCount: 7)))
        try #require(await eventuallyHolds { await stats.monthlyStats?.promptCount == 7 })
        await stats.start()
        writes.yield(())
        try await store.complete(2, with: .success(MonthlyUsageStats(promptCount: 8)))
        try #require(await eventuallyHolds { await stats.monthlyStats?.promptCount == 8 })

        writes.yield(())
        try await store.complete(3, with: .success(MonthlyUsageStats(promptCount: 9)))
        await eventuallyHolds { await stats.monthlyStats?.promptCount == 9 }
        #expect(await store.readCount == 3)
        await stats.shutdown()
    }

    @Test
    func reopeningOnePageReplaysUsageWithoutInterruptingAnother() async throws {
        let store = ControlledUsageStore()
        let (stream, writes) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingOldest(1))
        let stats = HomeStatsCoordinator(store: store, completions: stream)
        let first = SnapshotRecorder()
        let second = SnapshotRecorder()
        let firstPage = Task { await first.consume(stats.makeSnapshotStream()) }
        let secondPage = Task { await second.consume(stats.makeSnapshotStream()) }

        await stats.start()
        try await store.complete(1, with: .success(MonthlyUsageStats(promptCount: 3)))
        try #require(await eventuallyHolds { await first.prompts == [3] })
        try #require(await eventuallyHolds { await second.prompts == [3] })
        firstPage.cancel()
        await firstPage.value
        writes.yield(())
        try await store.complete(2, with: .success(MonthlyUsageStats(promptCount: 4)))
        try #require(await eventuallyHolds { await second.prompts == [3, 4] })

        let reopened = Task { await first.consume(stats.makeSnapshotStream()) }
        await eventuallyHolds { await first.prompts == [3, 4] }
        #expect(await store.readCount == 2)
        await stats.shutdown()
        await reopened.value
        await secondPage.value
    }

    @Test
    func aSlowPageSkipsObsoleteTotalsWithoutDelayingAnotherPage() async throws {
        let store = ControlledUsageStore()
        let stats = HomeStatsCoordinator(store: store, completions: AsyncStream { $0.finish() })
        let slow = await stats.makeSnapshotStream()
        let fast = await stats.makeSnapshotStream()
        let page = SnapshotRecorder()
        let observation = Task { await page.consume(fast) }
        await stats.start()
        for count in 1...3 {
            if count > 1 { stats.voiceUsageDidPersist() }
            try await store.complete(count, with: .success(MonthlyUsageStats(promptCount: count)))
            try #require(await eventuallyHolds { await page.prompts.last == count })
        }
        await stats.shutdown()
        await observation.value
        let resumed = SnapshotRecorder()
        await resumed.consume(slow)
        #expect(await resumed.prompts == [3])
        #expect(await page.prompts == [1, 2, 3])
    }

    @Test
    func readFailureKeepsTheLastSuccessUntilTheNextWrite() async throws {
        let store = ControlledUsageStore()
        let (stream, writes) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingOldest(1))
        let stats = HomeStatsCoordinator(store: store, completions: stream)
        await stats.start()
        try await store.complete(1, with: .failure(.failed))
        writes.yield(())
        try #require(await eventuallyHolds { await store.readCount == 2 })
        #expect(await stats.monthlyStats == nil)
        try await store.complete(2, with: .success(MonthlyUsageStats()))
        try #require(await eventuallyHolds { await stats.monthlyStats == MonthlyUsageStats() })

        writes.yield(())
        let lastGood = MonthlyUsageStats(voiceSessionCount: 1, voiceTotalDuration: 6, voiceTotalWords: 12)
        try await store.complete(3, with: .success(lastGood))
        try #require(await eventuallyHolds { await stats.monthlyStats == lastGood })
        writes.yield(())
        try await store.complete(4, with: .failure(.failed))
        writes.yield(())
        try #require(await eventuallyHolds { await store.readCount == 5 })
        #expect(await stats.monthlyStats == lastGood)
        try await store.complete(5, with: .success(MonthlyUsageStats(promptCount: 8)))
        await eventuallyHolds { await stats.monthlyStats?.promptCount == 8 }
        await stats.shutdown()
    }

    @Test
    func shutdownEndsObservationEvenWhenTheOldReadOutlivesItsApplication() async throws {
        let store = ControlledUsageStore()
        let old = HomeStatsCoordinator(store: store, completions: AsyncStream { $0.finish() })
        let snapshots = await old.makeSnapshotStream()
        let page = SnapshotRecorder()
        let observation = Task { await page.consume(snapshots) }
        await old.start()
        try #require(await eventuallyHolds { await store.readCount == 1 })
        await old.shutdown()
        await observation.value

        let current = HomeStatsCoordinator(store: store, completions: AsyncStream { $0.finish() })
        await current.start()
        try await store.complete(2, with: .success(MonthlyUsageStats(promptCount: 8)))
        try #require(await eventuallyHolds { await current.monthlyStats?.promptCount == 8 })
        try await store.complete(1, with: .success(MonthlyUsageStats(promptCount: 2)))
        #expect(await page.prompts.isEmpty)
        #expect(await current.monthlyStats?.promptCount == 8)
        await current.shutdown()
    }
}

private actor SnapshotRecorder {
    private(set) var prompts: [Int] = []

    func consume(_ snapshots: AsyncStream<MonthlyUsageStats>) async {
        for await snapshot in snapshots { prompts.append(snapshot.promptCount) }
    }
}

/// A suspended SQLite query may return after cancellation.
private actor ControlledUsageStore: UsageStatsStore {
    private(set) var readCount = 0
    private var pending: [Int: CheckedContinuation<MonthlyUsageStats, any Error>] = [:]

    func monthlyStats(at: Date) async throws -> MonthlyUsageStats {
        readCount += 1
        return try await withCheckedThrowingContinuation { pending[readCount] = $0 }
    }

    func complete(_ read: Int, with result: Result<MonthlyUsageStats, TestUsageStatsStoreError>) async throws {
        try #require(await eventuallyHolds { await self.readCount >= read })
        let entry = pending.removeValue(forKey: read)
        let continuation = try #require(entry)
        continuation.resume(with: result)
    }

    func recordVoiceSession(at: Date, duration: TimeInterval, wordCount: Int) {
        Issue.record("Observing usage must never book a voice session")
    }

    func addTokenUsage(provider: String, at: Date, inputTokens: Int, outputTokens: Int, totalTokens: Int, promptCount: Int) {
        Issue.record("Observing usage must never book tokens")
    }
}
