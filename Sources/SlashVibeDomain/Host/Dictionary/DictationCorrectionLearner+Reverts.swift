import Foundation

/// A learned word the user corrected away: recognition put it in where the user said something that sounds or is spelled
/// like it (a hot word forced in), and the user changed it back.
extension DictationCorrectionLearner {
    /// The learned entries this correction took out of the text. An entry counts when replacements touch one of its
    /// occurrences in the original, the text they leave there no longer holds the entry, not even inside a longer word
    /// (LLM → LLMs, Docker → Dockerfile: the word grew, it was not wrong), and each of those replacements, compared on
    /// the changed part alone, passes the same closeness check as a mishearing (Han by pronunciation, otherwise by
    /// spelling). A replacement that fails it is the user changing their mind, not undoing recognition. Manual entries
    /// never count.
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
                return left.range(of: entry.word, options: .caseInsensitive) == nil
                    && touching.allSatisfy { soundsOrLooksAlike($0, language) }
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

    /// The closeness check the word rules use, on the replaced and replacing tokens only: unchanged neighbours would add
    /// length without distance and let a different word pass (Feishu → Feiji: one of two syllables changed).
    static func soundsOrLooksAlike(_ hunk: Hunk, _ language: any DictationLanguageSource) -> Bool {
        if (hunk.removed + hunk.inserted).contains(where: { $0.kind == .cjk }) {
            return soundsAlike(removed: hunk.removed, inserted: hunk.inserted, language)
        }
        let old = hunk.removed.map(\.text).joined(), new = hunk.inserted.map(\.text).joined()
        return distanceRatio(squashed(old), squashed(new)) <= latinDistanceRatio
    }
}
