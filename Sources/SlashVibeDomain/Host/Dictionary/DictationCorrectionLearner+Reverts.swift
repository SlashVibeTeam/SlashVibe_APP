import Foundation

/// A learned word the user corrected away: recognition put it in where the user said something that sounds or is spelled
/// like it (a hot word forced in), and the user changed it back.
extension DictationCorrectionLearner {
    /// The learned entries this correction took out of the text. An entry counts when replacements touch one of its
    /// occurrences in the original, no word of the text they leave there starts with the entry (`beginsAWord`), and each
    /// of those replacements, compared on the changed part alone, passes the same closeness check as a mishearing (Han
    /// by pronunciation, otherwise by spelling) without being the same spelling (`soundsOrLooksAlike`). A replacement
    /// that fails it is the user changing their mind, not undoing recognition. Manual entries never count.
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
                return !beginsAWord(entry.word, in: left)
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

    /// Whether the entry still starts a word of the text: it stayed, or the word only grew (LLM → LLMs, Docker →
    /// Dockerfile). Inside or at the end of a longer word it does not (Rust in trust): that word is what the user said.
    /// Han entries have no word boundaries and count anywhere, case is ignored.
    static func beginsAWord(_ word: String, in text: String) -> Bool {
        guard !word.contains(where: isCJK) else { return text.range(of: word, options: .caseInsensitive) != nil }
        var searchStart = text.startIndex
        while let range = text.range(of: word, options: .caseInsensitive, range: searchStart..<text.endIndex) {
            if range.lowerBound == text.startIndex || !isLatinWordCharacter(text[text.index(before: range.lowerBound)]) {
                return true
            }
            searchStart = text.index(after: range.lowerBound)
        }
        return false
    }

    /// The closeness check the word rules use, on the replaced and replacing tokens only: unchanged neighbours would add
    /// length without distance and let a different word pass (Feishu → Feiji: one of two syllables changed). Latin text
    /// that differs only in case, spaces, dots or hyphens (Docker file → Dockerfile, Next.js → NextJS) is the same word
    /// spelled another way, not a correction back.
    static func soundsOrLooksAlike(_ hunk: Hunk, _ language: any DictationLanguageSource) -> Bool {
        if (hunk.removed + hunk.inserted).contains(where: { $0.kind == .cjk }) {
            return soundsAlike(removed: hunk.removed, inserted: hunk.inserted, language)
        }
        let old = squashed(hunk.removed.map(\.text).joined()), new = squashed(hunk.inserted.map(\.text).joined())
        return old != new && distanceRatio(old, new) <= latinDistanceRatio
    }
}
