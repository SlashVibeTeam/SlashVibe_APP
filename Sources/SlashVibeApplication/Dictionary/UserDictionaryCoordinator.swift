import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// The dictionary actor is the only writer. A file preview needs the last committed entries
/// synchronously, even while a correction is being learned or the next store read is pending.
public actor UserDictionaryCoordinator {
    private let snapshots = EndpointStreamFanout<UserDictionarySnapshot>(retainsLatest: true)
    public nonisolated var snapshot: UserDictionarySnapshot { snapshots.retainedValue ?? .empty }
    private(set) var revision: UInt64 = 0

    private let store: any UserDictionaryStore
    private var lastDeleted: (entry: UserDictionaryEntry, index: Int)?
    private var lastImported: [UserDictionaryEntry]?

    public init(store: any UserDictionaryStore) {
        self.store = store
        snapshots.yield(.empty)
    }

    public nonisolated func makeSnapshotStream() -> AsyncStream<UserDictionarySnapshot> {
        snapshots.subscribe(.bufferingNewest(1))
    }

    public func load() async throws {
        try await refreshEntries(clearingUndo: true)
    }

    // A concurrent edit can commit while the store is reading. Read again so an initial
    // load keeps both pre-existing entries and that edit, including its Undo.
    private func refreshEntries(clearingUndo: Bool = false) async throws {
        let started = revision
        while true {
            let reading = revision
            let entries = try await store.fetchEntries()
            guard revision == reading else { continue }
            if clearingUndo && started == reading {
                lastDeleted = nil
                lastImported = nil
            }
            publish(entries)
            return
        }
    }

    public func addWord(_ rawWord: String) async throws {
        let entry = try await store.addWord(rawWord)
        lastDeleted = nil
        lastImported = nil
        var entries = snapshot.entries
        guard !entries.contains(where: { $0.id == entry.id }) else { return }
        entries.insert(entry, at: 0)
        publish(entries)
    }

    public func updateWord(id: Int64, rawWord: String) async throws {
        let updated = try await store.updateWord(id: id, word: rawWord)
        lastDeleted = nil
        lastImported = nil
        var entries = snapshot.entries
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            try await refreshEntries()
            return
        }
        entries[index] = updated
        publish(entries)
    }

    /// Batch import: words must be the added words of the preview plan (deduplicated, valid, within capacity);
    /// no business validation here, relying on the store's per-item validation as the backstop.
    /// The whole batch is inserted at the head of the list, keeping file order within the batch; if any item fails, the already-written part is rolled back and an error is thrown.
    /// A single-word operation makes the previous batch non-undoable (see the lastImported cleanup policy).
    @discardableResult
    public func importWords(
        _ words: [String],
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> [UserDictionaryEntry] {
        guard !words.isEmpty else { return [] }
        var imported: [UserDictionaryEntry] = []
        imported.reserveCapacity(words.count)
        do {
            // store.addWord inserts at the head, so write in reverse order to keep file order within the batch
            for (offset, word) in words.reversed().enumerated() {
                let entry = try await store.addWord(word)
                imported.insert(entry, at: 0)
                onProgress?(offset + 1, words.count)
            }
        } catch {
            for entry in imported {
                _ = try? await store.deleteWord(id: entry.id)
            }
            throw error
        }

        lastDeleted = nil
        lastImported = imported
        var entries = snapshot.entries
        let added = Set(imported.map(\.id))
        entries.removeAll { added.contains($0.id) }
        entries.insert(contentsOf: imported, at: 0)
        publish(entries)
        return imported
    }

    public func undoLastImport() async throws {
        guard let imported = lastImported else { return }
        for entry in imported {
            _ = try await store.deleteWord(id: entry.id)
        }
        if lastImported == imported { lastImported = nil }
        let removed = Set(imported.map(\.id))
        publish(snapshot.entries.filter { !removed.contains($0.id) })
    }

    /// Auto-add to dictionary: learn from the user's correction to a transcription result.
    /// A learned word the user corrected away (`DictationCorrectionLearner.revertedEntries`) is demoted the first time and
    /// removed the second, recorded as rejected so it is not learned back. New words go to the head of the dictionary; a
    /// word already in it is counted as one use (being misheard again shows it matters); a learned word the user deleted is
    /// not added; when the dictionary is full, a learned word unused for long makes room
    /// (`UserDictionaryHotWords.evictionCandidate`, never a word this run just added), and with nothing to make room
    /// the remaining words are not added.
    /// Publishes at most one snapshot, and none when the entries did not change.
    @discardableResult
    public func learn(from correction: DictationCorrection,
                      language: any DictationLanguageSource) async throws -> UserDictionaryLearning {
        var entries = try await store.fetchEntries()
        var changed = false

        let reverted = DictationCorrectionLearner.revertedEntries(by: correction, in: entries, language: language)
        var demoted: [UserDictionaryEntry] = [], removed: [UserDictionaryEntry] = []
        if !reverted.isEmpty {
            let usage = try await store.fetchUsage()
            for entry in reverted {
                guard usage.reverts(of: entry) + 1 >= UserDictionaryHotWords.revertsBeforeRemoval else {
                    demoted.append(entry)
                    continue
                }
                _ = try await store.deleteWord(id: entry.id)
                try await store.rejectLearnedWord(key: UserDictionaryWord.duplicateKey(for: entry.word))
                entries.removeAll { $0.id == entry.id }
                removed.append(entry)
                changed = true
            }
            if !demoted.isEmpty {
                try await store.recordReverts(entryIDs: Set(demoted.map(\.id)))
            }
        }

        var evicted: [UserDictionaryEntry] = []
        let learned = try await addLearnedWords(from: correction, language: language, entries: &entries,
                                                evicted: &evicted, changed: &changed)
        if changed {
            lastDeleted = nil
            lastImported = nil
            // One commit: the store is the source of truth (the user may have edited the dictionary page meanwhile); learned words are already at the head.
            try await refreshEntries()
        }
        return UserDictionaryLearning(added: learned, demoted: demoted, removed: removed, evicted: evicted)
    }

    /// Takes back what one learning run did, as the notice's Undo: words it added are deleted and rejected first, which
    /// frees their places in a full dictionary; then words it removed are restored with their revert count cleared, taken
    /// off the rejected list and counted as one use, like a newly learned word; then words that made room for the added
    /// ones come back as learned words with no use, as idle as when they left. A word the user already deleted, edited
    /// since it was learned, or added again by hand, is left as it is. Every step is tried and one snapshot is published;
    /// the first failure is thrown afterwards.
    public func undo(_ learning: UserDictionaryLearning) async throws {
        var failure: Error?
        let current = Dictionary(try await store.fetchEntries().map { ($0.id, $0.word) }, uniquingKeysWith: { first, _ in first })
        for entry in learning.added {
            // Edited on the dictionary page since: the entry is now the user's word, not what this run learned.
            guard current[entry.id] == entry.word else { continue }
            do {
                let deleted = try await store.deleteWord(id: entry.id)
                try await store.rejectLearnedWord(key: UserDictionaryWord.duplicateKey(for: deleted.word))
            } catch UserDictionaryError.entryNotFound {
                continue
            } catch {
                failure = failure ?? error
            }
        }
        var restoredIDs = Set<Int64>()
        for entry in learning.removed + learning.evicted {
            do {
                let restored = try await store.restoreLearnedWord(entry.word)
                if learning.removed.contains(entry) { restoredIDs.insert(restored.id) }
            } catch UserDictionaryError.duplicateWord {
                continue
            } catch {
                failure = failure ?? error
            }
        }
        if !restoredIDs.isEmpty {
            do {
                try await store.recordUsage(entryIDs: restoredIDs, advancingClock: false)
            } catch {
                failure = failure ?? error
            }
        }
        lastDeleted = nil
        lastImported = nil
        try await refreshEntries()
        if let failure { throw failure }
    }

    private func addLearnedWords(from correction: DictationCorrection, language: any DictationLanguageSource,
                                 entries: inout [UserDictionaryEntry], evicted: inout [UserDictionaryEntry],
                                 changed: inout Bool) async throws -> [UserDictionaryEntry] {
        guard !UserDictionaryHotWords.isEcho(correction.original, words: entries.map(\.word)) else { return [] }
        let words = DictationCorrectionLearner.learnedWords(
            from: correction, language: language, rejectedKeys: try await store.rejectedLearnedKeys())
        guard !words.isEmpty else { return [] }

        let existing = Dictionary(entries.map { (UserDictionaryWord.duplicateKey(for: $0.word), $0.id) },
                                  uniquingKeysWith: { first, _ in first })
        var usedIDs = Set(words.compactMap { existing[UserDictionaryWord.duplicateKey(for: $0)] })
        var learned: [UserDictionaryEntry] = []
        for word in words where existing[UserDictionaryWord.duplicateKey(for: word)] == nil {
            if entries.count >= UserDictionaryLimit.maxWords {
                // A word this correction used or learned has no use recorded yet and would look idle: it never makes
                // room, or the use recorded below would miss it and the notice could name a word that is already gone.
                guard let candidate = UserDictionaryHotWords.evictionCandidate(
                    in: entries.filter { !usedIDs.contains($0.id) }, usage: try await store.fetchUsage())
                else { break }
                // Making room is not a user deletion: the word is not recorded as rejected and can be learned again later.
                evicted.append(try await store.deleteWord(id: candidate.id))
                entries.removeAll { $0.id == candidate.id }
                changed = true
            }
            do {
                let entry = try await store.addLearnedWord(word)
                learned.append(entry)
                entries.insert(entry, at: 0)
                usedIDs.insert(entry.id)
                changed = true
            } catch UserDictionaryError.duplicateWord {
                continue
            }
        }
        if !usedIDs.isEmpty {
            try await store.recordUsage(entryIDs: usedIDs, advancingClock: false)
        }
        return learned
    }

    /// Called after a dictation's text is delivered: the dictation counter advances by one and each entry that appears in
    /// the text is counted as one use (hot words are ordered by use).
    /// Only the stored usage changes; no snapshot is published (the dictionary page does not show usage).
    public nonisolated func recordUse(in text: String) async throws {
        let entries = try await store.fetchEntries()
        try await store.recordUsage(entryIDs: UserDictionaryHotWords.usedEntryIDs(in: text, entries: entries),
                                    advancingClock: true)
    }

    public func deleteWord(id: Int64) async throws {
        guard let originalIndex = snapshot.entries.firstIndex(where: { $0.id == id }) else {
            throw UserDictionaryError.entryNotFound
        }
        let deleted = try await store.deleteWord(id: id)
        if deleted.source == .learned {
            // Deleting an auto-added word = this word should not be learned: record it so it is not auto-added back later (manual adds are unaffected).
            try await store.rejectLearnedWord(key: UserDictionaryWord.duplicateKey(for: deleted.word))
        }
        // Another edit may have shifted the row, or a reload may already reflect the deletion.
        var entries = snapshot.entries
        let index = entries.firstIndex { $0.id == id }
        lastDeleted = (deleted, index ?? originalIndex)
        lastImported = nil

        guard let index else { return }
        entries.remove(at: index)
        publish(entries)
    }

    public func undoDelete() async throws {
        guard let lastDeleted else { return }
        let index = min(lastDeleted.index, snapshot.entries.count)
        let restored = try await store.insertWord(lastDeleted.entry.word, at: index)
        if self.lastDeleted?.entry.id == lastDeleted.entry.id { self.lastDeleted = nil }

        var entries = snapshot.entries
        guard !entries.contains(where: { $0.id == restored.id }) else { return }
        entries.insert(restored, at: min(index, entries.count))
        publish(entries)
    }

    private func publish(_ entries: [UserDictionaryEntry]) {
        let next = UserDictionarySnapshot(
            entries: entries,
            maxWords: UserDictionaryLimit.maxWords,
            maxCharactersPerWord: UserDictionaryLimit.maxCharactersPerWord
        )
        revision &+= 1
        snapshots.yield(next)
    }
}

/// What one learning run changed in the dictionary.
public struct UserDictionaryLearning: Sendable, Equatable {
    /// Words learned from the correction and added.
    public let added: [UserDictionaryEntry]
    /// Learned words the user corrected away for the first time: still in the dictionary, lower in the upload order.
    public let demoted: [UserDictionaryEntry]
    /// Learned words the user corrected away again: removed and rejected.
    public let removed: [UserDictionaryEntry]
    /// Idle learned words deleted to make room for `added` in a full dictionary; not rejected, and not shown in the notice.
    public let evicted: [UserDictionaryEntry]

    public init(added: [UserDictionaryEntry] = [], demoted: [UserDictionaryEntry] = [], removed: [UserDictionaryEntry] = [],
                evicted: [UserDictionaryEntry] = []) {
        self.added = added
        self.demoted = demoted
        self.removed = removed
        self.evicted = evicted
    }

    /// Whether the user has anything to see: demotion alone changes no entry and shows nothing.
    public var changesEntries: Bool { !added.isEmpty || !removed.isEmpty }
}
