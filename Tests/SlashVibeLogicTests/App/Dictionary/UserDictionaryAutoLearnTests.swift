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
        let learned = try await coordinator.learn(from: sinead, language: language).added
        cancellable.cancel()
        #expect(learned.map(\.word) == ["Sinead"])
        #expect(coordinator.snapshot.entries.map(\.word) == ["Sinead", "manual"])
        #expect(coordinator.snapshot.entries.first?.source == .learned)
        #expect(publishes == 1)
    }

    @Test func deletingALearnedWordStopsItComingBack() async throws {
        let store = LearningStore()
        let coordinator = UserDictionaryCoordinator(store: store)
        let id = try #require(try await coordinator.learn(from: sinead, language: language).added.first?.id)
        try await coordinator.deleteWord(id: id)
        #expect(try await coordinator.learn(from: sinead, language: language).added.isEmpty)
        // Manual add is unaffected.
        try await coordinator.addWord("Sinead")
        #expect(coordinator.snapshot.entries.map(\.word) == ["Sinead"])
    }

    @Test func correctingAWordAlreadyInTheDictionaryCountsAsAUse() async throws {
        let store = LearningStore()
        let coordinator = UserDictionaryCoordinator(store: store)
        let entry = try await store.addWord("Sinead")
        #expect(try await coordinator.learn(from: sinead, language: language).added.isEmpty)
        #expect(try await store.fetchUsage().byEntryID[entry.id]?.weight == 1)
    }

    /// Which learned word makes room is `UserDictionaryHotWords.evictionCandidate`'s rule, pinned in its own tests.
    @Test func undoBringsBackTheWordThatMadeRoomInAFullDictionary() async throws {
        let store = LearningStore()
        let idle = try await store.addLearnedWord("Grafanna")
        for index in 1..<UserDictionaryLimit.maxWords { _ = try await store.addWord("word\(index)") }
        await store.setTick(UserDictionaryHotWords.evictionIdleTicks)
        let coordinator = UserDictionaryCoordinator(store: store)
        let learning = try await coordinator.learn(from: sinead, language: language)
        #expect(learning.added.map(\.word) == ["Sinead"])
        #expect(learning.evicted == [idle])
        #expect(!coordinator.snapshot.entries.map(\.word).contains(idle.word))
        // Making room is not a user deletion: the word can be learned again later.
        #expect(try await store.rejectedLearnedKeys().isEmpty)

        try await coordinator.undo(learning)
        let words = coordinator.snapshot.entries.map(\.word)
        #expect(words.count == UserDictionaryLimit.maxWords)
        #expect(words.contains(idle.word))
        #expect(!words.contains("Sinead"))
        let restored = try #require(coordinator.snapshot.entries.first { $0.word == idle.word })
        #expect(restored.source == .learned)
        // As idle as when it left: undo is not a use.
        #expect(try await store.fetchUsage().byEntryID[restored.id] == nil)
    }

    @Test(.bug(id: "auto-learn-evicts-own-word", "In a full dictionary, a correction teaching two words let the second push out the first while the notice named both"))
    func twoWordsLearnedAtOnceInAFullDictionaryBothStay() async throws {
        let store = LearningStore()
        let idle = [try await store.addLearnedWord("Grafanna"), try await store.addLearnedWord("Terrafom")]
        for index in 2..<UserDictionaryLimit.maxWords { _ = try await store.addWord("word\(index)") }
        await store.setTick(UserDictionaryHotWords.evictionIdleTicks)
        let coordinator = UserDictionaryCoordinator(store: store)
        let two = DictationCorrection(original: "ask Shunade to deploy on vercell", corrected: "ask Sinead to deploy on Vercel")
        let learning = try await coordinator.learn(from: two, language: language)
        #expect(Set(learning.added.map(\.word)) == ["Sinead", "Vercel"])
        #expect(Set(learning.evicted.map(\.id)) == Set(idle.map(\.id)))
        let words = coordinator.snapshot.entries.map(\.word)
        #expect(words.contains("Sinead") && words.contains("Vercel"))
        #expect(words.count == UserDictionaryLimit.maxWords)
    }

    @Test(.bug(id: "auto-learn-evicts-used-word", "In a full dictionary, a correction that used an idle dictionary word and taught a new one could push out the word it had just used"))
    func aWordTheCorrectionUsesIsCountedAndNotEvicted() async throws {
        let store = LearningStore()
        let vercel = try await store.addLearnedWord("Vercel")
        let grafanna = try await store.addLearnedWord("Grafanna")
        // Both idle; Vercel has the lower weight, so it would be the first to make room.
        try await store.recordUsage(entryIDs: [grafanna.id], advancingClock: false)
        for index in 2..<UserDictionaryLimit.maxWords { _ = try await store.addWord("word\(index)") }
        await store.setTick(UserDictionaryHotWords.evictionIdleTicks)
        let coordinator = UserDictionaryCoordinator(store: store)
        let correction = DictationCorrection(original: "ask Shunade to deploy on vercell", corrected: "ask Sinead to deploy on Vercel")
        let learning = try await coordinator.learn(from: correction, language: language)
        #expect(learning.added.map(\.word) == ["Sinead"])
        #expect(learning.evicted.map(\.id) == [grafanna.id])
        #expect(coordinator.snapshot.entries.contains { $0.id == vercel.id })
        #expect(try await store.fetchUsage().byEntryID[vercel.id]
            == UserDictionaryUsage(weight: 1, lastUsedTick: UserDictionaryHotWords.evictionIdleTicks))
    }

    @Test func aFullDictionaryOfManualWordsLearnsNothing() async throws {
        let store = LearningStore()
        for index in 0..<UserDictionaryLimit.maxWords { _ = try await store.addWord("word\(index)") }
        await store.setTick(UserDictionaryHotWords.evictionIdleTicks * 10)
        let coordinator = UserDictionaryCoordinator(store: store)
        #expect(try await coordinator.learn(from: sinead, language: language).added.isEmpty)
    }

    @Test(.bug(id: "auto-learn-hotword-echo", "On silence the model echoed the hot-word list; when the user deleted it, the echo must not be learned as a correction"))
    func aTranscriptThatEchoesTheHotWordListIsNotLearnedFrom() async throws {
        let store = LearningStore()
        for word in ["Kubernetes", "Grafana", "Terraform"] { _ = try await store.addWord(word) }
        let coordinator = UserDictionaryCoordinator(store: store)
        let echo = DictationCorrection(original: "Kubernetes Grafana Terraform Shunade", corrected: "Kubernetes Grafana Terraform Sinead")
        #expect(try await coordinator.learn(from: echo, language: language).added.isEmpty)
    }

    @Test(.bug(id: "auto-learn-echo-nested-words", "Dictionary words inside longer ones were counted twice, so a short real correction looked like a hot-word echo and was not learned"))
    func aRealCorrectionAmongWordsThatContainOneAnotherIsLearned() async throws {
        let store = LearningStore()
        // Feishu, Feishu Docs, Docs: the short ones sit inside the long one.
        for word in ["\u{98DE}\u{4E66}", "\u{98DE}\u{4E66}\u{6587}\u{6863}", "\u{6587}\u{6863}"] { _ = try await store.addWord(word) }
        let coordinator = UserDictionaryCoordinator(store: store)
        let correction = DictationCorrection(
            original: "\u{98DE}\u{4E66}\u{6587}\u{6863}\u{53D1}\u{7ED9}\u{9EC4}\u{5FD7}\u{519B}",
            corrected: "\u{98DE}\u{4E66}\u{6587}\u{6863}\u{53D1}\u{7ED9}\u{9EC4}\u{667A}\u{519B}")
        #expect(try await coordinator.learn(from: correction, language: language).added.map(\.word) == ["\u{9EC4}\u{667A}\u{519B}"])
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

    // MARK: - Corrected away

    private let cloud = DictationCorrection(original: "I keep the backups in the Claude", corrected: "I keep the backups in the cloud")

    @Test func aLearnedWordCorrectedAwayOnceDropsDownTheHotWordsButStays() async throws {
        let store = LearningStore()
        let claude = try await store.addLearnedWord("Claude")
        _ = try await store.addLearnedWord("Grafana")
        // Delivering the text counted the forced-in word as a use, which put it ahead.
        try await store.recordUsage(entryIDs: [claude.id], advancingClock: true)
        #expect(try await store.fetchHotWords() == ["Claude", "Grafana"])
        let coordinator = UserDictionaryCoordinator(store: store)
        var publishes = 0
        let cancellable = coordinator.$snapshot.dropFirst().sink { _ in publishes += 1 }
        let learning = try await coordinator.learn(from: cloud, language: language)
        cancellable.cancel()
        #expect(learning == UserDictionaryLearning(demoted: [claude]))
        #expect(try await store.fetchHotWords() == ["Grafana", "Claude"])
        #expect(publishes == 0)
    }

    @Test(.bug(id: "auto-learn-forced-hot-word", "A learned hot word recognition kept forcing into what the user said stayed in the dictionary however often the user corrected it away"))
    func aLearnedWordCorrectedAwayTwiceLeavesAndIsNotLearnedBack() async throws {
        let store = LearningStore()
        let claude = try await store.addLearnedWord("Claude")
        let coordinator = UserDictionaryCoordinator(store: store)
        _ = try await coordinator.learn(from: cloud, language: language)
        var publishes = 0
        let cancellable = coordinator.$snapshot.dropFirst().sink { _ in publishes += 1 }
        let learning = try await coordinator.learn(from: cloud, language: language)
        cancellable.cancel()
        #expect(learning == UserDictionaryLearning(removed: [claude]))
        #expect(coordinator.snapshot.entries.isEmpty)
        #expect(publishes == 1)
        let relearn = DictationCorrection(original: "ask cloud about it", corrected: "ask Claude about it")
        #expect(try await coordinator.learn(from: relearn, language: language).added.isEmpty)
    }

    @Test func undoPutsARemovedWordBackWithNoRevertsAndLetsItBeLearnedAgain() async throws {
        let store = LearningStore()
        _ = try await store.addLearnedWord("Claude")
        let coordinator = UserDictionaryCoordinator(store: store)
        _ = try await coordinator.learn(from: cloud, language: language)
        let learning = try await coordinator.learn(from: cloud, language: language)
        try await coordinator.undo(learning)
        #expect(coordinator.snapshot.entries.map(\.word) == ["Claude"])
        let restored = try #require(coordinator.snapshot.entries.first)
        #expect(restored.source == .learned)
        #expect(try await store.rejectedLearnedKeys().isEmpty)
        // Counted as one use, like a newly learned word, so a full dictionary does not drop it first.
        #expect(try await store.fetchUsage().byEntryID[restored.id]?.weight == 1)
        // The count starts again: the next correction only demotes.
        #expect(try await coordinator.learn(from: cloud, language: language).demoted.map(\.word) == ["Claude"])
    }

    @Test(.bug(id: "auto-learn-undo-edited-word", "Undo on the learning notice deleted a word the user had already edited on the dictionary page, and rejected the edited word"))
    func undoLeavesALearnedWordTheUserEditedSinceAndRestoresTheRest() async throws {
        let store = LearningStore()
        let claude = try await store.addLearnedWord("Claude")
        let coordinator = UserDictionaryCoordinator(store: store)
        _ = try await coordinator.learn(from: cloud, language: language)
        let both = DictationCorrection(original: "ask Shunade to check the Claude", corrected: "ask Sinead to check the cloud")
        let learning = try await coordinator.learn(from: both, language: language)
        let sinead = try #require(learning.added.first)
        try await coordinator.updateWord(id: sinead.id, rawWord: "Sineadh")
        try await coordinator.undo(learning)
        #expect(Set(coordinator.snapshot.entries.map(\.word)) == ["Sineadh", claude.word])
        #expect(try await store.rejectedLearnedKeys().isEmpty)
    }

    @Test func oneCorrectionCanRemoveAWordAndLearnAnotherInOnePublish() async throws {
        let store = LearningStore()
        let claude = try await store.addLearnedWord("Claude")
        let coordinator = UserDictionaryCoordinator(store: store)
        _ = try await coordinator.learn(from: cloud, language: language)
        var publishes = 0
        let cancellable = coordinator.$snapshot.dropFirst().sink { _ in publishes += 1 }
        let both = DictationCorrection(original: "ask Shunade to check the Claude", corrected: "ask Sinead to check the cloud")
        let learning = try await coordinator.learn(from: both, language: language)
        cancellable.cancel()
        #expect(learning.added.map(\.word) == ["Sinead"])
        #expect(learning.removed == [claude])
        #expect(coordinator.snapshot.entries.map(\.word) == ["Sinead"])
        #expect(publishes == 1)
        // Undo takes back both.
        try await coordinator.undo(learning)
        #expect(coordinator.snapshot.entries.map(\.word) == ["Claude"])
    }

    @Test func undoInAFullDictionaryPutsTheRemovedWordBackInPlaceOfTheLearnedOne() async throws {
        let store = LearningStore()
        _ = try await store.addLearnedWord("Claude")
        for index in 1..<UserDictionaryLimit.maxWords { _ = try await store.addWord("word\(index)") }
        let coordinator = UserDictionaryCoordinator(store: store)
        _ = try await coordinator.learn(from: cloud, language: language)
        let both = DictationCorrection(original: "ask Shunade to check the Claude", corrected: "ask Sinead to check the cloud")
        let learning = try await coordinator.learn(from: both, language: language)
        #expect(learning.added.map(\.word) == ["Sinead"])
        try await coordinator.undo(learning)
        let words = coordinator.snapshot.entries.map(\.word)
        #expect(words.count == UserDictionaryLimit.maxWords)
        #expect(words.contains("Claude"))
        #expect(!words.contains("Sinead"))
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
    func restoreLearnedWord(_ word: String) async throws -> UserDictionaryEntry {
        let entry = try insert(word, at: 0, source: .learned)
        rejected.remove(UserDictionaryWord.duplicateKey(for: entry.word))
        return entry
    }
    func updateWord(id: Int64, word: String) async throws -> UserDictionaryEntry {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { throw UserDictionaryError.entryNotFound }
        let old = entries[index]
        entries[index] = UserDictionaryEntry(id: id, word: UserDictionaryWord.normalize(word), createdAt: old.createdAt, updatedAt: .now, source: old.source)
        return entries[index]
    }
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
    func recordReverts(entryIDs: Set<Int64>) async throws {
        for id in entryIDs { usage[id] = (usage[id] ?? .unused).recordingRevert(at: tick) }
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
