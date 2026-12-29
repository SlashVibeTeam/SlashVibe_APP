import Foundation
import Testing
@testable import SlashVibeApplication
import SlashVibeDomain

@Suite("UserDictionaryCoordinator")
@MainActor
struct UserDictionaryCoordinatorTests {
    @Test
    func aReadFinishingAfterAnEditCannotReplaceTheNewWords() async throws {
        let store = MockUserDictionaryStore()
        let coordinator = UserDictionaryCoordinator(store: store)
        _ = try await store.addWord("first")
        await store.holdNextReply()
        let old = Task { try await coordinator.load() }
        try #require(await eventuallyHolds { await store.isWaiting })
        try await coordinator.addWord("new")
        await store.releaseReply()
        try await old.value
        #expect(coordinator.snapshot.entries.map(\.word) == ["new", "first"])
    }

    @Test
    func editsCommitWhilePagesAreBusyAndSlowPagesReceiveOnlyTheLatestWords() async throws {
        let coordinator = UserDictionaryCoordinator(store: MockUserDictionaryStore())
        let snapshots = coordinator.makeSnapshotStream()
        let done = DispatchSemaphore(value: 0)
        let edits = Task.detached {
            defer { done.signal() }
            try await coordinator.addWord("first")
            try await coordinator.addWord("second")
        }
        #expect(finishedWhileBusy(done))
        try await edits.value
        var slow = snapshots.makeAsyncIterator()
        let reopened = coordinator.makeSnapshotStream()
        var page = reopened.makeAsyncIterator()
        #expect(await slow.next()?.entries.map(\.word) == ["second", "first"])
        #expect(await page.next() == coordinator.snapshot)
    }

    private func finishedWhileBusy(_ done: DispatchSemaphore) -> Bool {
        done.wait(timeout: .now() + 2) == .success
    }

    @Test
    func loadAndCommandsCommitConsolidatedSnapshots() async throws {
        let store = MockUserDictionaryStore()
        let coordinator = UserDictionaryCoordinator(store: store)

        try await coordinator.load()
        #expect(coordinator.snapshot.entries.isEmpty)

        try await coordinator.addWord("one")
        try await coordinator.addWord("two")
        #expect(coordinator.snapshot.entries.map(\.word) == ["two", "one"])

        let firstID = try #require(coordinator.snapshot.entries.first?.id)
        try await coordinator.updateWord(id: firstID, rawWord: "two updated")
        #expect(coordinator.snapshot.entries.map(\.word) == ["two updated", "one"])

        let secondID = try #require(coordinator.snapshot.entries.last?.id)
        try await coordinator.deleteWord(id: secondID)
        #expect(coordinator.snapshot.entries.map(\.word) == ["two updated"])

        try await coordinator.undoDelete()
        #expect(coordinator.snapshot.entries.map(\.word) == ["two updated", "one"])
    }

    @Test(.bug(id: "dictionary-delete-stale-index", "A concurrent edit shifted the row being deleted"))
    func aDelayedDeleteOnlyRemovesTheSelectedWord() async throws {
        let store = MockUserDictionaryStore()
        let coordinator = UserDictionaryCoordinator(store: store)
        let entries = try await coordinator.importWords(["first", "selected", "last"])

        await store.holdNextReply()
        let deletion = Task { try await coordinator.deleteWord(id: entries[1].id) }
        try #require(await eventuallyHolds { await store.isWaiting })
        try await coordinator.deleteWord(id: entries[0].id)
        await store.releaseReply()
        try await deletion.value

        #expect(coordinator.snapshot.entries == [entries[2]])
        try await coordinator.undoDelete()
        #expect(coordinator.snapshot.entries.map(\.word) == ["selected", "last"])
        #expect(try await store.fetchEntries() == coordinator.snapshot.entries)
    }

    @Test(.bug(id: "dictionary-undo-stale-index", "Undo could insert beyond the end after another deletion"))
    func delayedUndoPreservesTheNextDeletionAndItsUndo() async throws {
        let store = MockUserDictionaryStore()
        let coordinator = UserDictionaryCoordinator(store: store)
        let entries = try await coordinator.importWords(["first", "last"])
        try await coordinator.deleteWord(id: entries[1].id)

        await store.holdNextReply()
        let undo = Task { try await coordinator.undoDelete() }
        try #require(await eventuallyHolds { await store.isWaiting })
        try await coordinator.deleteWord(id: entries[0].id)
        await store.releaseReply()
        try await undo.value

        #expect(coordinator.snapshot.entries.map(\.word) == ["last"])
        try await coordinator.undoDelete()
        #expect(coordinator.snapshot.entries.map(\.word) == ["first", "last"])
        #expect(try await store.fetchEntries() == coordinator.snapshot.entries)
    }

    @Test
    func aReloadThatAlreadyReflectsAWriteDoesNotApplyItTwice() async throws {
        let store = MockUserDictionaryStore()
        let coordinator = UserDictionaryCoordinator(store: store)
        let entries = try await coordinator.importWords(["selected", "other"])
        await store.holdNextReply()
        let deletion = Task { try await coordinator.deleteWord(id: entries[0].id) }
        try #require(await eventuallyHolds { await store.isWaiting })
        try await coordinator.load()
        await store.releaseReply()
        try await deletion.value
        #expect(coordinator.snapshot.entries == [entries[1]])

        await store.holdNextReply()
        let undo = Task { try await coordinator.undoDelete() }
        try #require(await eventuallyHolds { await store.isWaiting })
        try await coordinator.load()
        await store.releaseReply()
        try await undo.value
        #expect(coordinator.snapshot.entries.map(\.word) == ["selected", "other"])
    }

    @Test
    func undoingAnImportKeepsConcurrentAdditions() async throws {
        let store = MockUserDictionaryStore()
        let coordinator = UserDictionaryCoordinator(store: store)
        try await coordinator.importWords(["imported", "batch"])
        await store.holdNextReply()
        let undo = Task { try await coordinator.undoLastImport() }
        try #require(await eventuallyHolds { await store.isWaiting })
        try await coordinator.addWord("keep")
        await store.releaseReply()
        try await undo.value

        #expect(coordinator.snapshot.entries.map(\.word) == ["keep"])
        #expect(try await store.fetchEntries() == coordinator.snapshot.entries)
    }
}

actor MockUserDictionaryStore: UserDictionaryStore {
    private var entries: [UserDictionaryEntry] = []
    private var nextID: Int64 = 1
    private let now = Date(timeIntervalSince1970: 1_772_000_000)
    private var holdReply = false
    private var pending: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { pending != nil }

    func holdNextReply() { holdReply = true }

    func releaseReply() {
        pending?.resume()
        pending = nil
    }

    private func waitIfRequested() async {
        guard holdReply else { return }
        holdReply = false
        await withCheckedContinuation { pending = $0 }
    }

    func fetchEntries() async throws -> [UserDictionaryEntry] {
        let result = entries
        await waitIfRequested()
        return result
    }

    func addWord(_ word: String) async throws -> UserDictionaryEntry {
        try await insertWord(word, at: 0)
    }

    func insertWord(_ word: String, at index: Int) async throws -> UserDictionaryEntry {
        let normalized = UserDictionaryWord.normalize(word)
        let entry = UserDictionaryEntry(
            id: nextID,
            word: normalized,
            createdAt: now,
            updatedAt: now
        )
        nextID += 1
        entries.insert(entry, at: min(max(0, index), entries.count))
        await waitIfRequested()
        return entry
    }

    func updateWord(id: Int64, word: String) async throws -> UserDictionaryEntry {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            throw UserDictionaryError.entryNotFound
        }
        let updated = UserDictionaryEntry(
            id: id,
            word: UserDictionaryWord.normalize(word),
            createdAt: entries[index].createdAt,
            updatedAt: now
        )
        entries[index] = updated
        return updated
    }

    func deleteWord(id: Int64) async throws -> UserDictionaryEntry {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            throw UserDictionaryError.entryNotFound
        }
        let deleted = entries.remove(at: index)
        await waitIfRequested()
        return deleted
    }
}
