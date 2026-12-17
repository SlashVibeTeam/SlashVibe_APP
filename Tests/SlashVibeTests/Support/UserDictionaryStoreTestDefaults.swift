import Foundation
import SlashVibeDomain

/// Most dictionary store doubles in tests do not care about auto-add or use weights: by default a learned word is added
/// like a manual one, no learned word has been deleted, and nothing has been used.
/// Effective only in the test module; the production SQLite store has its own implementation.
extension UserDictionaryStore {
    func addLearnedWord(_ word: String) async throws -> UserDictionaryEntry { try await addWord(word) }
    func rejectedLearnedKeys() async throws -> Set<String> { [] }
    func rejectLearnedWord(key: String) async throws {}
    func fetchUsage() async throws -> UserDictionaryUsageSnapshot { UserDictionaryUsageSnapshot(tick: 0, byEntryID: [:]) }
    func recordUsage(entryIDs: Set<Int64>, advancingClock: Bool) async throws {}
    func restoreLearnedWord(_ word: String) async throws -> UserDictionaryEntry { try await addWord(word) }
    func recordReverts(entryIDs: Set<Int64>) async throws {}
}
