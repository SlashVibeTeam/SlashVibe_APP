import Combine
import Foundation
import SlashVibeDeviceProtocols
import Testing
@testable import SlashVibeApplication
import SlashVibeDomain
import SlashVibeInfrastructure

@Suite(.serialized) @MainActor
struct VoiceUsagePersistenceSignalTests {
    @Test(arguments: [false, true])
    func successfulUsageSignalsOnlyAfterPersistenceSucceeds(writeFails: Bool) async throws {
        let store = DelayedUsageStore(writeFails: writeFails)
        let coordinator = makeCoordinator(store: store)
        var signals = 0
        let subscription = coordinator.usageDidPersistPublisher.sink { signals += 1 }
        defer { subscription.cancel() }
        try await finish(coordinator, VoiceSessionCompletion(
            kind: .delivered(result: VoiceTranscriptResult(original: "hello", polished: "hello"), outcome: .pasted),
            startedAt: Date(), sessionDuration: 3, audio: nil
        ))
        try await wait { await store.writeStarted }
        #expect(signals == 0)
        await store.releaseWrite()
        try await wait { await store.writeFinished }
        if !writeFails { try await wait { signals == 1 } }
        try await Task.sleep(for: .milliseconds(20))
        #expect(signals == (writeFails ? 0 : 1))
        #expect(await store.writeCount == 1)
    }

    @Test(arguments: [VoiceSessionCompletion.Kind.cancelled, .failed(failure: .networkUnavailable), .discardedEmpty])
    func unsuccessfulSessionsDoNotPersistSuccessfulUsageOrEmit(_ kind: VoiceSessionCompletion.Kind) async throws {
        let store = DelayedUsageStore(writeFails: false)
        let coordinator = makeCoordinator(store: store)
        var signals = 0
        let subscription = coordinator.usageDidPersistPublisher.sink { signals += 1 }
        defer { subscription.cancel() }
        try await finish(coordinator, VoiceSessionCompletion(kind: kind, startedAt: Date(), sessionDuration: 3, audio: nil))
        try await Task.sleep(for: .milliseconds(20))
        #expect(signals == 0)
        #expect(await store.writeCount == 0)
    }

    @Test
    func tutorialPreviewDoesNotPersistSuccessfulUsageOrEmit() async throws {
        let store = DelayedUsageStore(writeFails: false)
        let coordinator = makeCoordinator(store: store)
        var signals = 0
        let subscription = coordinator.usageDidPersistPublisher.sink { signals += 1 }
        defer { subscription.cancel() }
        try await finish(coordinator, VoiceSessionCompletion(
            kind: .tutorialPreview(result: VoiceTranscriptResult(original: "practice", polished: "practice")),
            startedAt: Date(), sessionDuration: 3, audio: nil
        ), delivery: .tutorialPreview)
        #expect(signals == 0)
        #expect(await store.writeCount == 0)
    }

    /// docs/modules/Account/account-api.md "Speech quota gate": a refused session makes the account reread, the
    /// device tutorial's included; any other failure does not.
    @Test("a QUOTA_EXHAUSTED session publishes a quota refusal in normal and tutorial sessions; other failures do not",
          arguments: [(SpeechFailure.server(code: "QUOTA_EXHAUSTED", message: "no credits"), VoiceCaptureDelivery.focusedInput, 1),
                      (.server(code: "QUOTA_EXHAUSTED", message: "no credits"), .tutorialPreview, 1),
                      (.server(code: "WS_ASR_UPSTREAM", message: "upstream"), .focusedInput, 0)])
    func quotaRefusalIsPublished(failure: SpeechFailure, delivery: VoiceCaptureDelivery, expected: Int) async throws {
        let coordinator = makeCoordinator(store: DelayedUsageStore(writeFails: false))
        var refusals = 0
        let subscription = coordinator.quotaRefusalPublisher.sink { refusals += 1 }
        defer { subscription.cancel() }
        try await finish(coordinator, VoiceSessionCompletion(
            kind: .failed(failure: failure), startedAt: Date(), sessionDuration: 1, audio: nil), delivery: delivery)
        #expect(refusals == expected)
    }

    private func finish(
        _ coordinator: VoiceSessionCoordinator,
        _ completion: VoiceSessionCompletion,
        delivery: VoiceCaptureDelivery = .focusedInput
    ) async throws {
        let id = try coordinator.control.reserve(source: .globalShortcut, delivery: delivery, requireEnabled: false)
        await coordinator.control.captureRunnerDidComplete(completion)
        await coordinator.control.waitForCompletion(id: id)
    }

    private func makeCoordinator(store: any UsageStatsStore) -> VoiceSessionCoordinator {
        VoiceSessionCoordinator(
            physicalControlSource: MockPhysicalControlEventSource(), audioInputSource: MockAudioInputSource(),
            speechSessionStarter: MockSpeechSessionStarter(),
            capabilitiesProvider: MockCapabilitiesProvider(capabilities: TestFixtures.speechCapabilities()),
            transcriptPublisher: MockTranscriptPublisher(),
            settingsProvider: { VoiceInputSettings(polishEnabled: true, language: nil, sampleRate: 16_000) },
            sceneClassifier: DefaultSceneClassifier(rulesProvider: FixedSceneRulesProvider()),
            usageStatsStore: store, sleepClock: ManualSleepClock()
        )
    }

    private func wait(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while await !predicate() {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

actor DelayedUsageStore: UsageStatsStore {
    private let writeFails: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var writeStarted = false
    private(set) var writeFinished = false
    private(set) var writeCount = 0

    init(writeFails: Bool) { self.writeFails = writeFails }

    func recordVoiceSession(at: Date, duration: TimeInterval, wordCount: Int) async throws {
        writeCount += 1
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            writeStarted = true
        }
        writeFinished = true
        if writeFails { throw WriteError.failed }
    }

    func releaseWrite() {
        continuation?.resume()
        continuation = nil
    }

    func addTokenUsage(provider: String, at: Date, inputTokens: Int, outputTokens: Int, totalTokens: Int, promptCount: Int) async throws {}
    func monthlyStats(at: Date) async throws -> MonthlyUsageStats { MonthlyUsageStats() }
    private enum WriteError: Error { case failed }
}
