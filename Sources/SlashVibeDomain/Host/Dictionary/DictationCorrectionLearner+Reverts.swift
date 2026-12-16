import Foundation

/// A learned word the user corrected away: recognition put it in where the user said something that sounds or is spelled
/// like it (a hot word forced in), and the user changed it back.
extension DictationCorrectionLearner {
    /// The learned entries this correction took out of the text. An entry counts when replacements touch one of its
    /// occurrences in the original, the text they leave there no longer holds the entry (`stillHolds`), at least one of
    /// those replacements is more than a respelling (`isRespelling`), and each such replacement, compared on the changed
    /// part alone, passes the same closeness check as a mishearing (`soundsOrLooksAlike`). A replacement that fails the
    /// check is the user changing their mind, not undoing recognition. Manual entries never count.
    public static func revertedEntries(by correction: DictationCorrection,
                                       in entries: [UserDictionaryEntry],
                                       language: any DictationLanguageSource) -> [UserDictionaryEntry] {
        let learned = entries.filter { $0.source == .learned }
        guard !learned.isEmpty, correction.original != correction.corrected else { return [] }
        let original = Array(correction.original), corrected = Array(correction.corrected)
        let hunks = substitutions(a: tokens(in: correction.original), b: tokens(in: correction.corrected))
        guard !hunks.isEmpty else { return [] }
        return learned.filter { entry in
            UserDictionaryHotWords.occurrences(of: entry.word, in: correction.original).contains { occurrence in
                let touching = hunks.filter { hunk in
                    guard let first = hunk.removed.first, let last = hunk.removed.last else { return false }
                    return (first.start..<last.end).overlaps(occurrence)
                }
                guard !touching.isEmpty else { return false }
                let left = textLeft(at: occurrence, by: touching, original: original, corrected: corrected)
                let changes = touching.filter { !isRespelling($0) }
                return !changes.isEmpty && !stillHolds(entry.word, in: left, language)
                    && changes.allSatisfy { soundsOrLooksAlike($0, language) }
            }
        }
    }

    /// What the replacements touching an occurrence turned it into, over the occurrence widened to cover them.
    static func textLeft(at occurrence: Range<Int>, by touching: [Hunk],
                         original: [Character], corrected: [Character]) -> String {
        let spans = touching.compactMap { hunk -> (removed: Range<Int>, inserted: Range<Int>)? in
            guard let removedFirst = hunk.removed.first, let removedLast = hunk.removed.last,
                  let insertedFirst = hunk.inserted.first, let insertedLast = hunk.inserted.last else { return nil }
            return (removedFirst.start..<removedLast.end, insertedFirst.start..<insertedLast.end)
        }
        guard let first = spans.first, let last = spans.last else { return String(original[occurrence]) }
        let upper = max(occurrence.upperBound, last.removed.upperBound)
        var left = "", cursor = min(occurrence.lowerBound, first.removed.lowerBound)
        for span in spans {
            left += String(original[cursor..<span.removed.lowerBound]) + String(corrected[span.inserted])
            cursor = span.removed.upperBound
        }
        return left + String(original[cursor..<upper])
    }

    /// Whether the text still holds the entry, compared without case, spaces, dots or hyphens: it stayed (respelled
    /// or not), or a word grew from it (LLM → LLMs, Docker file → Dockerfiles, Next.js → NextJS's). The entry with a
    /// plural or possessive ending is always held (Rust's, cursors), even when the common-word table knows it. Any other
    /// single word that grew from it but is a common English word (Go → good, Rust → rusty) is what the user said, so it
    /// does not hold the entry; nor does a word that has the entry inside or at its end (Rust → trust). Han entries have
    /// no word boundaries and are held wherever they appear.
    static func stillHolds(_ entry: String, in text: String, _ language: any DictationLanguageSource) -> Bool {
        guard !entry.contains(where: isCJK) else { return text.range(of: entry, options: .caseInsensitive) != nil }
        let key = LatinSpelling.key(entry, ignoring: .dotsAndHyphens)
        let words = tokens(in: text).filter { $0.kind == .latin }
        return words.indices.contains { start in
            var joined = ""
            for end in start..<words.count {
                joined += LatinSpelling.key(words[end].text, ignoring: .dotsAndHyphens)
                guard joined.count >= key.count else {
                    if key.hasPrefix(joined) { continue } else { return false }
                }
                guard joined.hasPrefix(key) else { return false }
                return joined == key || end > start || LatinSpelling.pluralOrPossessiveEndings.contains(String(joined.dropFirst(key.count)))
                    || !isCommonWord(words[start].text, language)
            }
            return false
        }
    }

    /// Latin text that differs only in case, spaces, dots or hyphens (Docker file → Dockerfile, Next.js → NextJS): the
    /// same word spelled another way, not a correction back. Apostrophes count here: Rust → Rust's is judged by
    /// `stillHolds`.
    static func isRespelling(_ hunk: Hunk) -> Bool {
        (hunk.removed + hunk.inserted).allSatisfy { $0.kind == .latin }
            && LatinSpelling.key(hunk.removed.map(\.text).joined(), ignoring: .dotsAndHyphens)
                == LatinSpelling.key(hunk.inserted.map(\.text).joined(), ignoring: .dotsAndHyphens)
    }

    /// The closeness check the word rules use, on the replaced and replacing tokens only: unchanged neighbours would add
    /// length without distance and let a different word pass (Feishu → Feiji: one of two syllables changed).
    static func soundsOrLooksAlike(_ hunk: Hunk, _ language: any DictationLanguageSource) -> Bool {
        if (hunk.removed + hunk.inserted).contains(where: { $0.kind == .cjk }) {
            return soundsAlike(removed: hunk.removed, inserted: hunk.inserted, language)
        }
        let old = LatinSpelling.key(hunk.removed.map(\.text).joined(), ignoring: .dotsAndHyphens)
        let new = LatinSpelling.key(hunk.inserted.map(\.text).joined(), ignoring: .dotsAndHyphens)
        return distanceRatio(old, new) <= latinDistanceRatio
    }
}
