import Foundation

/// Use weight of one entry: plus one per use, decaying exponentially per dictation rather than per day (a month away
/// from the app does not cool a word down). Modeled on the weight decay in librime `algo/dynamics.h`.
public struct UserDictionaryUsage: Sendable, Equatable {
    /// Weight at the last use (not decayed).
    public let weight: Double
    /// Dictation counter at the last use.
    public let lastUsedTick: Int64

    public static let unused = UserDictionaryUsage(weight: 0, lastUsedTick: 0)
    /// Every this many dictations the weight drops to 1/e (it halves in about 139).
    public static let decayTicks = 200.0

    public init(weight: Double, lastUsedTick: Int64) {
        self.weight = weight
        self.lastUsedTick = lastUsedTick
    }

    public func weight(at tick: Int64) -> Double {
        weight * exp(-Double(max(0, tick - lastUsedTick)) / Self.decayTicks)
    }

    public func recordingUse(at tick: Int64) -> UserDictionaryUsage {
        UserDictionaryUsage(weight: weight(at: tick) + 1, lastUsedTick: tick)
    }
}

/// Dictionary usage: the current dictation counter plus each entry's weight (an entry with no record counts as unused).
public struct UserDictionaryUsageSnapshot: Sendable, Equatable {
    public let tick: Int64
    public let byEntryID: [Int64: UserDictionaryUsage]

    public init(tick: Int64, byEntryID: [Int64: UserDictionaryUsage]) {
        self.tick = tick
        self.byEntryID = byEntryID
    }

    public func weight(of entry: UserDictionaryEntry) -> Double {
        (byEntryID[entry.id] ?? .unused).weight(at: tick)
    }

    public func lastUsedTick(of entry: UserDictionaryEntry) -> Int64 {
        (byEntryID[entry.id] ?? .unused).lastUsedTick
    }
}

/// Hot-word ordering, counting and eviction rules (stateless).
public enum UserDictionaryHotWords {
    /// A learned word must go unused for at least this many dictations before it may make room in a full dictionary.
    public static let evictionIdleTicks: Int64 = 200

    /// Upload order: manual words first, the rest by weight from high to low, ties keeping dictionary order.
    /// The recognition service truncates from the end at its count limit, so earlier words are the last to be cut.
    public static func ordered(_ entries: [UserDictionaryEntry], usage: UserDictionaryUsageSnapshot) -> [UserDictionaryEntry] {
        entries.enumerated().sorted { lhs, rhs in
            let (l, r) = (lhs.element, rhs.element)
            if (l.source == .manual) != (r.source == .manual) { return l.source == .manual }
            let (lw, rw) = (usage.weight(of: l), usage.weight(of: r))
            return lw != rw ? lw > rw : lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Which entries appear in this transcript: entries with Han characters match as substrings, Latin words at word
    /// boundaries, both case-insensitive.
    public static func usedEntryIDs(in text: String, entries: [UserDictionaryEntry]) -> Set<Int64> {
        Set(entries.filter { occurs($0.word, in: text) }.map(\.id))
    }

    /// The word that makes room in a full dictionary: among learned words unused for at least `evictionIdleTicks`
    /// dictations, the one with the lowest weight. Manual words never make room; nil when none qualifies.
    public static func evictionCandidate(in entries: [UserDictionaryEntry], usage: UserDictionaryUsageSnapshot) -> UserDictionaryEntry? {
        entries
            .filter { $0.source == .learned && usage.tick - usage.lastUsedTick(of: $0) >= evictionIdleTicks }
            .min { usage.weight(of: $0) < usage.weight(of: $1) }
    }

    /// The transcript looks like the model echoing the hot-word list (common for Whisper-like models on silence) rather
    /// than what the user said: at least 3 dictionary words appear and they make up over 75% of the characters.
    /// Modeled on Handy `echoes_vocabulary`.
    public static func isEcho(_ text: String, words: [String]) -> Bool {
        let matched = words.filter { occurs($0, in: text) }
        guard matched.count >= 3 else { return false }
        let total = text.filter { !$0.isWhitespace && !$0.isPunctuation }.count
        let covered = matched.reduce(0) { $0 + $1.filter { !$0.isWhitespace }.count }
        return total > 0 && Double(covered) >= Double(total) * 0.75
    }

    static func occurs(_ word: String, in text: String) -> Bool {
        guard !word.isEmpty else { return false }
        if word.contains(where: DictationCorrectionLearner.isCJK) {
            return text.range(of: word, options: .caseInsensitive) != nil
        }
        var searchStart = text.startIndex
        while let range = text.range(of: word, options: .caseInsensitive, range: searchStart..<text.endIndex) {
            let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
            let after = range.upperBound < text.endIndex ? text[range.upperBound] : nil
            let isBoundary = { (c: Character?) in c.map { !DictationCorrectionLearner.isLatinWordCharacter($0) } ?? true }
            if isBoundary(before), isBoundary(after) { return true }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }
}
