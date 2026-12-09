import Combine
import Foundation
import Testing
import SlashVibeApplication
import SlashVibeDomain

/// Adding rules: `docs/modules/VoiceInput/dictionary-auto-learn.md`, the adding step of "Flow", and "Hot-word order".
@Suite
@MainActor
struct UserDictionaryAutoLearnTests {
    private let language = DictationCorrectionLearnerTests.language
    private let sinead = DictationCorrection(original: "ask Shunade about it", corrected: "ask Sinead about it")

    @Test func learnedWordsGoToTheTopMarkedLearnedAndPublishOnce() async throws {
        let store = LearningStore()
        let coordinator = UserDictionaryCoordinator(store: store)
        try await coordinator.addWord("manual")
        var publishes = 0
        let cancellable = coordinator.$snapshot.dropFirst().sink { _ in publishes += 1 }
        let learned = try await coordinator.learn(from: sinead, language: language)
        cancellable.cancel()
        #expect(learned.map(\.word) == ["Sinead"])
        #expect(coordinator.snapshot.entries.map(\.word) == ["Sinead", "manual"])
        #expect(coordinator.snapshot.entries.first?.source == .learned)
        #expect(publishes == 1)
    }

    @Test func deletingALearnedWordStopsItComingBack() async throws {
        let store = LearningStore()
        let coordinator = UserDictionaryCoordinator(store: store)
        let id = try #require(try await coordinator.learn(from: sinead, language: language).first?.id)
        try await coordinator.deleteWord(id: id)
        #expect(try await coordinator.learn(from: sinead, language: language).isEmpty)
        // Manual add is unaffected.
        try await coordinator.addWord("Sinead")
        #expect(coordinator.snapshot.entries.map(\.word) == ["Sinead"])
    }

    @Test func correctingAWordAlreadyInTheDictionaryCountsAsAUse() async throws {
        let store = LearningStore()
        let coordinator = UserDictionaryCoordinator(store: store)
        let entry = try await store.addWord("Sinead")
        #expect(try await coordinator.learn(from: sinead, language: language).isEmpty)
        #expect(try await store.fetchUsage().byEntryID[entry.id]?.weight == 1)
    }

    @Test func aFullDictionaryMakesRoomByDroppingTheStalestLearnedWord() async throws {
        let store = LearningStore()
        let stale = try await store.addLearnedWord("Grafanna")
        for index in 1..<UserDictionaryLimit.maxWords { _ = try await store.addWord("word\(index)") }
        await store.setTick(UserDictionaryHotWords.evictionIdleTicks)
        let coordinator = UserDictionaryCoordinator(store: store)
        let learned = try await coordinator.learn(from: sinead, language: language)
        #expect(learned.map(\.word) == ["Sinead"])
        let words = try await store.fetchEntries().map(\.word)
        #expect(words.count == UserDictionaryLimit.maxWords)
        #expect(!words.contains(stale.word))
        // Making room is not a user deletion: the word can be learned again later.
        #expect(try await store.rejectedLearnedKeys().isEmpty)
    }

    @Test func aFullDictionaryOfManualWordsLearnsNothing() async throws {
        let store = LearningStore()
        for index in 0..<UserDictionaryLimit.maxWords { _ = try await store.addWord("word\(index)") }
        await store.setTick(UserDictionaryHotWords.evictionIdleTicks * 10)
        let coordinator = UserDictionaryCoordinator(store: store)
        #expect(try await coordinator.learn(from: sinead, language: language).isEmpty)
    }

    @Test(.bug(id: "auto-learn-hotword-echo", "On silence the model echoed the hot-word list; when the user deleted it, the echo must not be learned as a correction"))
    func aTranscriptThatEchoesTheHotWordListIsNotLearnedFrom() async throws {
        let store = LearningStore()
        for word in ["Kubernetes", "Grafana", "Terraform"] { _ = try await store.addWord(word) }
        let coordinator = UserDictionaryCoordinator(store: store)
        let echo = DictationCorrection(original: "Kubernetes Grafana Terraform Shunade", corrected: "Kubernetes Grafana Terraform Sinead")
        #expect(try await coordinator.learn(from: echo, language: language).isEmpty)
    }

    @Test func recordingADictationAdvancesTheClockAndCountsTheWordsInIt() async throws {
        let store = LearningStore()
        let coordinator = UserDictionaryCoordinator(store: store)
        let used = try await store.addWord("\u{8C46}\u{5305}")
        let unused = try await store.addWord("Grafana")
        try await coordinator.recordUse(in: "\u{6211}\u{4EEC}\u{7528}\u{8C46}\u{5305}\u{6765}\u{505A}\u{8BC6}\u{522B}")
        let usage = try await store.fetchUsage()
        #expect(usage.tick == 1)
        #expect(usage.byEntryID[used.id] == UserDictionaryUsage(weight: 1, lastUsedTick: 1))
        #expect(usage.byEntryID[unused.id] == nil)
    }
}

actor LearningStore: UserDictionaryStore {
    private var entries: [UserDictionaryEntry] = []
    private var rejected: Set<String> = []
    private var usage: [Int64: UserDictionaryUsage] = [:]
    private var tick: Int64 = 0
    private var nextID: Int64 = 1

    func setTick(_ value: Int64) { tick = value }

    func fetchEntries() async throws -> [UserDictionaryEntry] { entries }
    func addWord(_ word: String) async throws -> UserDictionaryEntry { try insert(word, at: 0, source: .manual) }
    func insertWord(_ word: String, at index: Int) async throws -> UserDictionaryEntry { try insert(word, at: index, source: .manual) }
    func addLearnedWord(_ word: String) async throws -> UserDictionaryEntry { try insert(word, at: 0, source: .learned) }
    func rejectedLearnedKeys() async throws -> Set<String> { rejected }
    func rejectLearnedWord(key: String) async throws { rejected.insert(key) }
    func updateWord(id: Int64, word: String) async throws -> UserDictionaryEntry { throw UserDictionaryError.entryNotFound }
    func deleteWord(id: Int64) async throws -> UserDictionaryEntry {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw UserDictionaryError.entryNotFound }
        usage[id] = nil
        return entries.remove(at: index)
    }
    func fetchUsage() async throws -> UserDictionaryUsageSnapshot { UserDictionaryUsageSnapshot(tick: tick, byEntryID: usage) }
    func recordUsage(entryIDs: Set<Int64>, advancingClock: Bool) async throws {
        if advancingClock { tick += 1 }
        for id in entryIDs { usage[id] = (usage[id] ?? .unused).recordingUse(at: tick) }
    }

    private func insert(_ word: String, at index: Int, source: UserDictionaryEntry.Origin) throws -> UserDictionaryEntry {
        let keys = Set(entries.map { UserDictionaryWord.duplicateKey(for: $0.word) })
        if let error = UserDictionaryWord.validationError(for: word, existingKeys: keys) { throw error }
        guard entries.count < UserDictionaryLimit.maxWords else { throw UserDictionaryError.wordLimitReached(limit: UserDictionaryLimit.maxWords) }
        let entry = UserDictionaryEntry(id: nextID, word: UserDictionaryWord.normalize(word), createdAt: .now, updatedAt: .now, source: source)
        nextID += 1
        entries.insert(entry, at: min(index, entries.count))
        return entry
    }
}
