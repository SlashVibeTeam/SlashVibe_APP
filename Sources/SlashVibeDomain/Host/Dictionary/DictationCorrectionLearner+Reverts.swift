import Foundation

/// A learned word the user corrected away: recognition put it in where the user said something that sounds or is spelled
/// like it (a hot word forced in), and the user changed it back.
extension DictationCorrectionLearner {
    /// The learned entries this correction took out of the text. An entry counts when one of its occurrences in the
    /// original was touched by a replacement, the replaced text no longer holds the entry, and old and new pass the same
    /// closeness check as a mishearing (Han by pronunciation, otherwise by spelling). A replacement that fails it is the
    /// user changing their mind, not undoing recognition. Manual entries never count.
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
                guard let replaced = replacement(of: occurrence, by: hunks, original: original, corrected: corrected)
                else { return false }
                return !UserDictionaryHotWords.occurs(entry.word, in: replaced.new)
                    && soundsOrLooksAlike(replaced.old, replaced.new, language)
            }
        }
    }

    /// The original text around an occurrence and what the replacements touching it turned it into; nil when none touches it.
    static func replacement(of occurrence: Range<Int>, by hunks: [Hunk],
                            original: [Character], corrected: [Character]) -> (old: String, new: String)? {
        let spans = hunks.compactMap { hunk -> (removed: Range<Int>, inserted: Range<Int>)? in
            guard let removedFirst = hunk.removed.first, let removedLast = hunk.removed.last,
                  let insertedFirst = hunk.inserted.first, let insertedLast = hunk.inserted.last else { return nil }
            let removed = removedFirst.start..<removedLast.end
            return removed.overlaps(occurrence) ? (removed, insertedFirst.start..<insertedLast.end) : nil
        }
        guard let first = spans.first, let last = spans.last else { return nil }
        let lower = min(occurrence.lowerBound, first.removed.lowerBound)
        let upper = max(occurrence.upperBound, last.removed.upperBound)
        var new = "", cursor = lower
        for span in spans {
            new += String(original[cursor..<span.removed.lowerBound]) + String(corrected[span.inserted])
            cursor = span.removed.upperBound
        }
        new += String(original[cursor..<upper])
        return (String(original[lower..<upper]), new)
    }

    static func soundsOrLooksAlike(_ old: String, _ new: String, _ language: any DictationLanguageSource) -> Bool {
        let a = tokens(in: old).filter(\.isWord), b = tokens(in: new).filter(\.isWord)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if (a + b).contains(where: { $0.kind == .cjk }) {
            return soundsAlike(removed: a, inserted: b, language)
        }
        return distanceRatio(squashed(old), squashed(new)) <= latinDistanceRatio
    }
}
