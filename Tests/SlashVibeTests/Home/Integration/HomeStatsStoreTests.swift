import Combine
import Foundation
import SlashVibeApplication
import SlashVibeDomain
import Testing
@testable import SlashVibeApp

@MainActor
@Suite("HomeStatsStore")
struct HomeStatsStoreTests {
    @Test(.bug(id: "home-speed-after-dictation", "The dashboard waited for an agent token write to refresh speaking speed"))
    func theDashboardReceivesVoiceUsageWithoutAnAgentWrite() async throws {
        let store = TestUsageStatsStore()
        let (tokens, writes) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingOldest(1))
        let voice = PassthroughSubject<Void, Never>()
        let home = HomeStatsStore(
            coordinator: HomeStatsCoordinator(store: store, completions: tokens),
            voiceWrites: voice.eraseToAnyPublisher()
        )
        try #require(await eventuallyHolds { await home.monthlyStats == MonthlyUsageStats() })

        try await store.recordVoiceSession(at: Date(), duration: 6, wordCount: 12)
        voice.send(())
        let spoken = MonthlyUsageStats(voiceSessionCount: 1, voiceTotalDuration: 6, voiceTotalWords: 12)
        try #require(await eventuallyHolds { await home.monthlyStats == spoken })

        try await store.addTokenUsage(provider: "test", at: Date(), inputTokens: 1, outputTokens: 2, totalTokens: 3, promptCount: 1)
        writes.yield(())
        await eventuallyHolds { await home.monthlyStats?.promptCount == 1 }
        #expect(home.monthlyStats?.voiceSessionCount == 1)
        await home.shutdown()
    }
}
