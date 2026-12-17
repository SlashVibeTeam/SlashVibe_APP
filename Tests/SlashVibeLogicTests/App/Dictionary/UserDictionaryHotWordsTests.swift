import Foundation
import Testing
import SlashVibeDomain

/// Hot-word ordering, counting and eviction: `docs/modules/VoiceInput/dictionary-auto-learn.md`, "Hot-word order";
/// R1–R3 match the document.
@Suite
struct UserDictionaryHotWordsTests {
    private func entry(_ id: Int64, _ word: String, _ source: UserDictionaryEntry.Origin) -> UserDictionaryEntry {
        UserDictionaryEntry(id: id, word: word, createdAt: .distantPast, updatedAt: .distantPast, source: source)
    }

    @Test func r1ManualWordsComeFirstThenLearnedWordsByWeight() {
        let entries = [entry(1, "cold", .learned), entry(2, "hot", .learned), entry(3, "manual", .manual), entry(4, "warm", .learned)]
        let usage = UserDictionaryUsageSnapshot(tick: 10, byEntryID: [
            2: UserDictionaryUsage(weight: 5, lastUsedTick: 10),
            4: UserDictionaryUsage(weight: 2, lastUsedTick: 10),
        ])
        #expect(UserDictionaryHotWords.ordered(entries, usage: usage).map(\.word) == ["manual", "hot", "warm", "cold"])
    }

    @Test func r3WeightDecaysWithDictationsNotWithTime() {
        let usage = UserDictionaryUsage(weight: 1, lastUsedTick: 0)
        #expect(usage.weight(at: 0) == 1)
        let afterHalfLife = usage.weight(at: Int64((UserDictionaryUsage.decayTicks * log(2)).rounded()))
        #expect(abs(afterHalfLife - 0.5) < 0.01)
        #expect(usage.recordingUse(at: 0) == UserDictionaryUsage(weight: 2, lastUsedTick: 0))
    }

    @Test func r2OnlyLongUnusedLearnedWordsCanMakeRoom() {
        let entries = [entry(1, "manual", .manual), entry(2, "recent", .learned), entry(3, "stale", .learned)]
        let tick = UserDictionaryHotWords.evictionIdleTicks + 5
        let usage = UserDictionaryUsageSnapshot(tick: tick, byEntryID: [
            2: UserDictionaryUsage(weight: 1, lastUsedTick: tick),
            3: UserDictionaryUsage(weight: 9, lastUsedTick: 0),
        ])
        #expect(UserDictionaryHotWords.evictionCandidate(in: entries, usage: usage)?.word == "stale")
        let fresh = UserDictionaryUsageSnapshot(tick: 1, byEntryID: [:])
        #expect(UserDictionaryHotWords.evictionCandidate(in: entries, usage: fresh) == nil)
    }

    @Test func countsChineseWordsAsSubstringsAndLatinWordsOnWordBoundaries() {
        let entries = [entry(1, "\u{8C46}\u{5305}", .learned), entry(2, "Code", .manual), entry(3, "Next.js", .learned), entry(4, "AI", .manual)]
        #expect(UserDictionaryHotWords.usedEntryIDs(in: "\u{7528}\u{8C46}\u{5305}\u{5199} code\u{FF0C}\u{518D}\u{90E8}\u{7F72} next.js", entries: entries) == [1, 2, 3])
        #expect(UserDictionaryHotWords.usedEntryIDs(in: "Claude Codex said hi", entries: entries).isEmpty)
    }
}
