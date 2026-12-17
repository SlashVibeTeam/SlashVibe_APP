import Foundation

/// Chinese corrections: first decide whether it was a mishearing (similar pronunciation), then find the word boundary.
extension DictationCorrectionLearner {
    /// The pinyin edit distance between the replaced and replacing characters, divided by the longer one, must not exceed
    /// this for a mishearing (e.g. dou bao → dou bao with another character, ji du → ji duo); content edits such as
    /// "fine → not fine", "test → quiz" or "three o'clock → four o'clock" all exceed it.
    static let pinyinDistanceRatio = 0.34
    /// Length range, in characters, of a learned Chinese word.
    static let cjkWordLength = 2...6

    static func chineseCandidate(_ hunk: Hunk, _ context: Context) -> String? {
        guard soundsAlike(removed: hunk.removed, inserted: hunk.inserted, context.language),
              let span = chineseWordSpan(hunk, context) else { return nil }
        let word = String(context.corrected[span])
        guard word.allSatisfy(isCJK), word.count <= UserDictionaryLimit.maxCharactersPerWord else { return nil }
        return word
    }

    // MARK: - Pronunciation

    /// Only the first few readings of a polyphonic character count (the table is ordered by frequency): rare readings make
    /// unrelated characters accidentally homophones (two common characters both list "fu" as a rare reading).
    static let readingsPerCharacter = 2

    /// Compares only the changed part. With equal lengths it compares character by character, taking the closest pair of
    /// readings for each (any common reading of a polyphonic character counts); with different lengths it joins the first
    /// reading of each side. A deleted Latin word uses its letters as the reading ("fei shu" → the two-character name).
    /// A character missing from the table has an unknown reading and is never judged similar.
    static func soundsAlike(removed: [Token], inserted: [Token], _ language: any DictationLanguageSource) -> Bool {
        guard let old = readings(of: removed, language), let new = readings(of: inserted, language) else { return false }
        if old.count == new.count {
            var distance = 0, length = 0
            for (oldReadings, newReadings) in zip(old, new) {
                let best = oldReadings.flatMap { a in newReadings.map { b in (a, b) } }
                    .map { (editDistance(Array(fuzzy($0.0)), Array(fuzzy($0.1))), max($0.0.count, $0.1.count)) }
                    .min { $0.0 < $1.0 }!
                distance += best.0
                length += best.1
            }
            return length > 0 && Double(distance) / Double(length) <= pinyinDistanceRatio
        }
        let oldJoined = old.map { fuzzy($0[0]) }.joined(), newJoined = new.map { fuzzy($0[0]) }.joined()
        return distanceRatio(oldJoined, newJoined) <= pinyinDistanceRatio
    }

    /// One set of readings per Han character and one per Latin word (its lowercase letters); nil when any Han character
    /// has no reading.
    static func readings(of tokens: [Token], _ language: any DictationLanguageSource) -> [[String]]? {
        var result: [[String]] = []
        for token in tokens {
            if token.kind == .cjk {
                guard let character = token.text.first else { return nil }
                let readings = language.pinyinReadings(of: character).prefix(readingsPerCharacter)
                guard !readings.isEmpty else { return nil }
                result.append(Array(readings))
            } else {
                result.append([token.text.lowercased().filter(\.isLetter)])
            }
        }
        return result
    }

    /// Common Mandarin near-sounds count as the same: flat and retroflex initials (z/zh, c/ch, s/sh), n/l, and front and
    /// back nasals (an/ang, en/eng, in/ing). Wider pairs such as f/h, p/t, k/g are left out: they would make a content
    /// edit look like a mishearing.
    static func fuzzy(_ syllable: String) -> String {
        var s = syllable
        if s.hasPrefix("zh") || s.hasPrefix("ch") || s.hasPrefix("sh") { s.remove(at: s.index(after: s.startIndex)) }
        if s.hasPrefix("l") { s = "n" + s.dropFirst() }
        if s.hasSuffix("ang") || s.hasSuffix("eng") || s.hasSuffix("ing") { s.removeLast() }
        return s
    }

    // MARK: - Boundary

    /// Takes the first that holds, in order: a name the system recognizes → word segmentation of the corrected sentence →
    /// segmentation of the original sentence (when both have the same length) → the change itself.
    /// Single neighbouring characters are no longer pulled in; a word missing from the system dictionary is split into
    /// single characters and left to name recognition and the original-sentence segmentation.
    static func chineseWordSpan(_ hunk: Hunk, _ context: Context) -> Range<Int>? {
        guard let first = hunk.inserted.first, let last = hunk.inserted.last else { return nil }
        let core = first.start..<last.end
        if let name = context.language.nameRanges(in: context.correctedText).first(where: { $0.overlaps(core) }),
           cjkWordLength.contains(name.count) {
            return name
        }
        if let span = coveringWords(core, in: context.correctedText), cjkWordLength.contains(span.count) {
            return span
        }
        if let span = mappedOriginalWords(hunk, context), cjkWordLength.contains(span.count) {
            return span
        }
        return cjkWordLength.contains(core.count) ? core : nil
    }

    /// With equal lengths, the word of the original sentence that covers the changed characters is moved to the same
    /// position in the corrected sentence (a misheard product name → the real one).
    /// After the move, the unchanged characters of that word must match on both sides; otherwise another edit sits next to
    /// it and the word is not used.
    static func mappedOriginalWords(_ hunk: Hunk, _ context: Context) -> Range<Int>? {
        guard let removedFirst = hunk.removed.first, let removedLast = hunk.removed.last,
              let insertedFirst = hunk.inserted.first, let insertedLast = hunk.inserted.last else { return nil }
        let removedCore = removedFirst.start..<removedLast.end, insertedCore = insertedFirst.start..<insertedLast.end
        guard removedCore.count == insertedCore.count,
              let span = coveringWords(removedCore, in: context.originalText) else { return nil }
        let shift = insertedCore.lowerBound - removedCore.lowerBound
        let mapped = (span.lowerBound + shift)..<(span.upperBound + shift)
        guard mapped.lowerBound >= 0, mapped.upperBound <= context.corrected.count else { return nil }
        for offset in span where !removedCore.contains(offset) {
            guard context.original[offset] == context.corrected[offset + shift] else { return nil }
        }
        return mapped
    }

    /// The union of the words from system segmentation (Foundation `.byWords`, which handles Chinese) that overlap `range`.
    static func coveringWords(_ range: Range<Int>, in text: String) -> Range<Int>? {
        var lower: Int?, upper: Int?
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { _, wordRange, _, _ in
            let start = text.distance(from: text.startIndex, to: wordRange.lowerBound)
            let word = start..<(start + text[wordRange].count)
            guard word.overlaps(range) else { return }
            lower = min(lower ?? word.lowerBound, word.lowerBound)
            upper = max(upper ?? word.upperBound, word.upperBound)
        }
        guard let lower, let upper else { return nil }
        return lower..<upper
    }
}
