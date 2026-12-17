import Foundation

/// One edit the user made to pasted transcription text: `original` is the text that was pasted, `corrected` is the same span after the user finished editing.
public struct DictationCorrection: Sendable, Equatable {
    public let original: String
    public let corrected: String

    public init(original: String, corrected: String) {
        self.original = original
        self.corrected = corrected
    }
}

/// Finds the words worth adding to the dictionary from the user's corrections to a transcription result (automatically added to the dictionary).
///
/// Rules and sources: `docs/modules/VoiceInput/dictionary-auto-learn.md`, "Word rules".
/// Splits into Latin words / single Han characters / punctuation, aligns by token, and takes each replacement of the
/// form "a run deleted, immediately followed by a run inserted". Chinese is judged a mishearing by pronunciation
/// (`+Chinese`); English is judged worth learning by proper-name signals (`+Latin`); other languages, with no
/// pronunciation or common-word table, accept only strong proper-name signals (`+OtherLanguages`).
public enum DictationCorrectionLearner {
    /// Maximum number of words learned from a single edit.
    public static let maxWordsPerCorrection = 3
    /// If the share of replaced words (by character for Chinese) in the original exceeds this ratio, it is treated as a rewrite and nothing is learned.
    static let rewriteRatio = 0.5
    /// The original needs at least this many tokens (Chinese counts characters) before the rewrite check applies; in a
    /// shorter sentence, changing two tokens may still be fixing a single name.
    static let rewriteCheckMinWords = 5

    /// Returns the words in this correction worth learning (learned words the user deleted are removed), at most
    /// `maxWordsPerCorrection`. Words already in the dictionary are returned too; the caller decides whether to add a new
    /// word or count a use of an existing one.
    /// - Parameter rejectedKeys: duplicate keys (`UserDictionaryWord.duplicateKey`) of learned words the user deleted;
    ///   they are never learned again.
    public static func learnedWords(from correction: DictationCorrection,
                                    language: any DictationLanguageSource,
                                    rejectedKeys: Set<String> = []) -> [String] {
        let original = correction.original, corrected = correction.corrected
        guard !original.isEmpty, !corrected.isEmpty, original != corrected else { return [] }
        let a = tokens(in: original), b = tokens(in: corrected)
        let originalWordCount = a.filter(\.isWord).count
        guard originalWordCount > 0, b.contains(where: \.isWord) else { return [] }

        let context = Context(original: Array(original), corrected: Array(corrected),
                              originalText: original, correctedText: corrected, language: language,
                              chineseOrEnglish: usesChineseOrEnglishRules(original + corrected, corrected, language))
        let units = substitutions(a: a, b: b).flatMap { units(of: $0, context) }
        // A replacement that passed its own sound or spelling check is a misheard word put right, not rewriting: several
        // of them in a short sentence (three misheard names in a row) are still learned.
        let rewrittenWords = units.reduce(0) { total, unit in
            let kept = isCosmetic(unit.hunk) || unit.word != nil && isSoundOrSpellingMatch(unit.hunk, context)
            return kept ? total : total + unit.hunk.removed.count
        }
        if originalWordCount >= rewriteCheckMinWords {
            guard Double(rewrittenWords) <= Double(originalWordCount) * rewriteRatio else { return [] }
        }

        var seen = rejectedKeys
        var learned: [String] = []
        for unit in units {
            guard let word = unit.word else { continue }
            let key = UserDictionaryWord.duplicateKey(for: word)
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            learned.append(word)
            if learned.count == maxWordsPerCorrection { break }
        }
        return learned
    }

    struct Context {
        let original: [Character]
        let corrected: [Character]
        let originalText: String
        let correctedText: String
        let language: any DictationLanguageSource
        let chineseOrEnglish: Bool
    }

    static func candidate(_ hunk: Hunk, _ context: Context) -> String? {
        guard context.chineseOrEnglish else { return otherLanguageCandidate(hunk, context) }
        let insertedHasCJK = hunk.inserted.contains { $0.kind == .cjk }
        if insertedHasCJK {
            guard !hunk.inserted.contains(where: { $0.kind == .latin }) else { return nil }
            return chineseCandidate(hunk, context)
        }
        return latinCandidate(hunk, fromCJK: hunk.removed.contains { $0.kind == .cjk }, context)
    }

    // MARK: - Tokenization

    enum Kind: Equatable { case latin, cjk, punctuation }

    struct Token: Equatable {
        let text: String
        let kind: Kind
        /// Range in the original string (offset counted in Character).
        let start: Int
        let end: Int
        var isWord: Bool { kind != .punctuation }
    }

    /// Latin letters and digits form one word, with in-word hyphens, apostrophes and dots between letters or digits
    /// (Next.js) counted as part of it. Each Han character (and hiragana, Hangul) is one token; a run of katakana is one
    /// (a katakana loanword is one word); every other non-whitespace character is one punctuation token; whitespace is
    /// neither. Punctuation takes part in alignment: two edits separated by punctuation are judged separately.
    static func tokens(in text: String) -> [Token] {
        let characters = Array(text)
        var result: [Token] = []
        var current = "", currentStart = 0
        func flush(_ index: Int) {
            guard !current.isEmpty else { return }
            result.append(Token(text: current, kind: .latin, start: currentStart, end: currentStart + current.count))
            current = ""
        }
        for (index, character) in characters.enumerated() {
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if isKatakana(character), let last = result.last, last.kind == .cjk, last.end == index,
               last.text.allSatisfy(isKatakana) {
                result[result.count - 1] = Token(text: last.text + String(character), kind: .cjk, start: last.start, end: index + 1)
            } else if isCJK(character) {
                flush(index)
                result.append(Token(text: String(character), kind: .cjk, start: index, end: index + 1))
            } else if isLatinWordCharacter(character) {
                if current.isEmpty { currentStart = index }
                current.append(character)
            } else if !current.isEmpty, "-'’.".contains(character), let next, isLatinWordCharacter(next) {
                current.append(character)
            } else {
                flush(index)
                if !character.isWhitespace {
                    result.append(Token(text: String(character), kind: .punctuation, start: index, end: index + 1))
                }
            }
        }
        flush(characters.count)
        return result
    }

    /// A letter or digit that is not Han, kana or Hangul: what a Latin word is made of.
    public static func isLatinWordCharacter(_ character: Character) -> Bool {
        (character.isLetter || character.isNumber) && !isCJK(character)
    }

    static func isKatakana(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { (0x30A0...0x30FF).contains($0.value) }
    }

    static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x2FA1F: true
            default: false
            }
        }
    }

    // MARK: - Alignment

    struct Hunk {
        let removed: [Token]
        let inserted: [Token]
    }

    /// Longest common subsequence over tokens (punctuation included), taking each "run deleted, immediately followed by a
    /// run inserted" replacement (pure insertions or deletions are not corrections). Comparison is case-sensitive: a case
    /// change (github → GitHub) is a correction too, and the filters decide whether it is worth learning.
    /// A replacement with punctuation on either side is not learned: a punctuation edit is not a mishearing, and text
    /// spanning punctuation is rarely one word.
    static func substitutions(a: [Token], b: [Token]) -> [Hunk] {
        let m = a.count, n = b.count
        guard m * n <= 4_000_000 else { return [] }
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in stride(from: m - 1, through: 0, by: -1) {
            for j in stride(from: n - 1, through: 0, by: -1) {
                dp[i][j] = a[i].text == b[j].text ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var hunks: [Hunk] = []
        var i = 0, j = 0
        var removed: [Token] = [], inserted: [Token] = []
        func close() {
            // A comma or full stop typed next to the fixed word ("react not" → "React, not") is set aside; punctuation
            // inside the span still drops it.
            let removedWords = trimmingSentencePunctuation(removed), insertedWords = trimmingSentencePunctuation(inserted)
            if !removedWords.isEmpty, !insertedWords.isEmpty, removedWords.allSatisfy(\.isWord), insertedWords.allSatisfy(\.isWord) {
                hunks.append(Hunk(removed: removedWords, inserted: insertedWords))
            }
            removed = []; inserted = []
        }
        while i < m || j < n {
            if i < m, j < n, a[i].text == b[j].text {
                close(); i += 1; j += 1
            } else if j < n, i == m || dp[i][j + 1] >= dp[i + 1][j] {
                inserted.append(b[j]); j += 1
            } else {
                removed.append(a[i]); i += 1
            }
        }
        close()
        return hunks
    }

    /// Sentence punctuation, Latin and full-width, that may sit at either end of a changed span.
    static let sentencePunctuation: Set<String> = [",", ".", ";", ":", "!", "?",
                                                    "\u{FF0C}", "\u{3002}", "\u{FF1B}", "\u{FF1A}", "\u{FF01}", "\u{FF1F}", "\u{3001}"]

    static func trimmingSentencePunctuation(_ tokens: [Token]) -> [Token] {
        let isSentencePunctuation = { (token: Token) in token.kind == .punctuation && sentencePunctuation.contains(token.text) }
        guard let first = tokens.firstIndex(where: { !isSentencePunctuation($0) }),
              let last = tokens.lastIndex(where: { !isSentencePunctuation($0) }) else { return [] }
        return Array(tokens[first...last])
    }

    /// Maximum number of words in a learned Latin phrase (e.g. "Claude Code").
    static let maxLatinPhraseWords = 3

    /// A replacement and the word learned from it, if any.
    struct Unit {
        let hunk: Hunk
        let word: String?
    }

    /// English words changed side by side with the same word count before and after are judged word by word. When every
    /// pair is worth learning and the run is short, the run is one name (cloud code → Claude Code); otherwise only the
    /// pairs worth learning are kept (weather vercell → whether Vercel learns Vercel alone).
    static func units(of hunk: Hunk, _ context: Context) -> [Unit] {
        if let split = scriptSplit(hunk, context) { return split }
        // A word only recapitalized or given an apostrophe at either end of the run, and not worth learning by itself
        // (sentence start: "ask chat gpt" → "Ask ChatGPT"), is not part of the name beside it. One that is (the Code of
        // Claude Code) stays.
        if hunk.removed.count > 1, hunk.inserted.count > 1 {
            let head = Hunk(removed: [hunk.removed[0]], inserted: [hunk.inserted[0]])
            if isCosmetic(head), candidate(head, context) == nil {
                return units(of: head, context)
                    + units(of: Hunk(removed: Array(hunk.removed.dropFirst()), inserted: Array(hunk.inserted.dropFirst())), context)
            }
            let tail = Hunk(removed: [hunk.removed[hunk.removed.count - 1]], inserted: [hunk.inserted[hunk.inserted.count - 1]])
            if isCosmetic(tail), candidate(tail, context) == nil {
                return units(of: Hunk(removed: Array(hunk.removed.dropLast()), inserted: Array(hunk.inserted.dropLast())), context)
                    + units(of: tail, context)
            }
        }
        guard hunk.removed.count == hunk.inserted.count, hunk.inserted.count > 1,
              (hunk.removed + hunk.inserted).allSatisfy({ $0.kind == .latin }) else {
            return [Unit(hunk: hunk, word: candidate(hunk, context))]
        }
        let pairs = hunk.inserted.indices.map { index in
            let pair = Hunk(removed: [hunk.removed[index]], inserted: [hunk.inserted[index]])
            return Unit(hunk: pair, word: candidate(pair, context))
        }
        if hunk.inserted.count <= maxLatinPhraseWords, pairs.allSatisfy({ $0.word != nil }),
           let phrase = candidate(hunk, context) {
            return [Unit(hunk: hunk, word: phrase)]
        }
        return pairs
    }

    /// Two misheard words side by side with nothing unchanged between them align as one replacement; when the new text is
    /// a run of Chinese followed by a run of Latin (or the reverse), as in "fei su ke lao de" → the two-character name +
    /// Claude, the old text is cut where both halves are learned on their own. Nil when no cut works.
    static func scriptSplit(_ hunk: Hunk, _ context: Context) -> [Unit]? {
        guard hunk.removed.count >= 2, let first = hunk.inserted.first,
              let boundary = hunk.inserted.firstIndex(where: { ($0.kind == .cjk) != (first.kind == .cjk) }),
              hunk.inserted[boundary...].allSatisfy({ ($0.kind == .cjk) == (hunk.inserted[boundary].kind == .cjk) })
        else { return nil }
        let head = Array(hunk.inserted[..<boundary]), tail = Array(hunk.inserted[boundary...])
        for cut in 1..<hunk.removed.count {
            let parts = [Hunk(removed: Array(hunk.removed[..<cut]), inserted: head),
                         Hunk(removed: Array(hunk.removed[cut...]), inserted: tail)]
            let units = parts.map { Unit(hunk: $0, word: candidate($0, context)) }
            if units.allSatisfy({ $0.word != nil }) { return units }
        }
        return nil
    }

    /// Only case or apostrophes changed (lets → Let's, api → API): the same words, not a rewrite. Unlike
    /// `isRespelling`, a changed dot or hyphen is not cosmetic here.
    static func isCosmetic(_ hunk: Hunk) -> Bool {
        (hunk.removed + hunk.inserted).allSatisfy { $0.kind == .latin }
            && LatinSpelling.key(hunk.removed.map(\.text).joined(), ignoring: .apostrophes)
                == LatinSpelling.key(hunk.inserted.map(\.text).joined(), ignoring: .apostrophes)
    }

    /// Whether the rule that accepted this replacement compared the old and new text: Chinese by pronunciation, English by
    /// spelling. Chinese replaced by English is accepted on proper-name signals alone, and other languages on strong
    /// signals alone, so those still count towards rewriting.
    static func isSoundOrSpellingMatch(_ hunk: Hunk, _ context: Context) -> Bool {
        guard context.chineseOrEnglish else { return false }
        let insertedHasCJK = hunk.inserted.contains { $0.kind == .cjk }
        return insertedHasCJK || !hunk.removed.contains { $0.kind == .cjk }
    }

    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                current[j] = a[i - 1] == b[j - 1] ? previous[j - 1] : 1 + min(previous[j - 1], previous[j], current[j - 1])
            }
            previous = current
        }
        return previous[b.count]
    }

    static func distanceRatio(_ a: String, _ b: String) -> Double {
        let longer = max(a.count, b.count)
        guard longer > 0 else { return 0 }
        return Double(editDistance(Array(a), Array(b))) / Double(longer)
    }
}

/// Observes the edit the user makes to the pasted text in the target input field after pasting (the input for automatically adding words to the dictionary).
/// The implementation reads the target App's input field and takes only the pasted span; the content never leaves the machine.
public protocol DictationEditSource: Sendable {
    /// Called right after `pastedText` was pasted into the currently focused input field. Returns the final form of this text when the user leaves the field, clears it (mostly by pressing Return to send),
    /// or when time runs out, returns the final form of that text; when cancelled by the next delivery, the last reading
    /// before the cancel stands. Returns nil when nothing changed, the field cannot be read, or the position is unclear.
    func observeEdits(afterPasting pastedText: String) async -> DictationCorrection?
}
