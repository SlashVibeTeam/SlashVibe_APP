import Foundation

/// Languages other than Chinese and English: with no pronunciation or common-word table, ordinary word edits (Spanish
/// casa → cosa, Russian кот → кит), accent or grammar edits (esta → está) and German noun capitalization cannot be told
/// from proper names, so only strong signals count.
extension DictationCorrectionLearner {
    /// For an all-Latin sentence, the system language recognizer must be at least this confident before it counts as a
    /// language other than English. Short sentences are unstable ("open a PR" was once taken for Portuguese at 0.28);
    /// below this the English rules apply.
    static let otherLatinLanguageConfidence = 0.8

    /// The script decides first: kana (Japanese) or a script other than Latin and Han (Cyrillic, Arabic, Hangul, Thai…) is
    /// another language; Han characters mean Chinese. Only an all-Latin sentence asks the system language recognizer,
    /// because mixed Chinese-English text and short sentences fool it (a mixed sentence naming Claude Code → French).
    static func usesChineseOrEnglishRules(_ text: String, _ corrected: String,
                                          _ language: any DictationLanguageSource) -> Bool {
        var hasHan = false
        for character in text where character.isLetter {
            if character.unicodeScalars.contains(where: { (0x3040...0x30FF).contains($0.value) }) { return false }
            if isCJK(character) {
                if character.unicodeScalars.contains(where: { (0xAC00...0xD7AF).contains($0.value) }) { return false }
                hasHan = true
            } else if !isLatinScript(character) {
                return false
            }
        }
        if hasHan { return true }
        let code = language.dominantLanguage(of: corrected, minimumConfidence: otherLatinLanguageConfidence)
        return code == nil || code == "en"
    }

    /// A run of Latin words in the inserted part is learned only when any of these holds:
    /// it replaces another script with Latin letters (гитхаб → GitHub, a katakana name → Claude, a Thai word → LINE);
    /// it joins words (toko pedia → Tokopedia); it has an inner capital, an all-caps acronym of at least two letters, or a
    /// digit (PR, EC2).
    static func otherLanguageCandidate(_ hunk: Hunk, _ context: Context) -> String? {
        let removedHasLatin = hunk.removed.contains { $0.kind == .latin && $0.text.allSatisfy(isLatinScript) }
        for run in latinRuns(in: hunk.inserted) where run.count <= maxLatinPhraseWords {
            guard let first = run.first, let last = run.last else { continue }
            let word = UserDictionaryWord.normalize(String(context.corrected[first.start..<last.end]))
            guard word.count >= 2, word.count <= UserDictionaryLimit.maxCharactersPerWord,
                  word.contains(where: \.isLetter) else { continue }
            let removedText = hunk.removed.map(\.text).joined(separator: " ")
            let merged = hunk.removed.count >= 2 && run.count == 1 && LatinSpelling.key(removedText, ignoring: .dotsAndHyphens) == LatinSpelling.key(word, ignoring: .dotsAndHyphens)
            if !removedHasLatin || merged || run.contains(where: { hasStrongNameSignal($0.text) }) { return word }
        }
        return nil
    }

    static func hasStrongNameSignal(_ word: String) -> Bool {
        let letters = word.filter(\.isLetter)
        if word.dropFirst().contains(where: \.isUppercase) { return true }
        if letters.count >= 2, letters.allSatisfy(\.isUppercase) { return true }
        return word.contains(where: \.isNumber) && !letters.isEmpty
    }

    /// Latin letters (with diacritics, covering Spanish, French, German, Vietnamese and others), digits, and in-word
    /// hyphens, apostrophes and dots.
    static func isLatinScript(_ character: Character) -> Bool {
        if character.isNumber || "-'’.".contains(character) { return true }
        guard let scalar = character.unicodeScalars.first, character.isLetter else { return false }
        switch scalar.value {
        case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F, 0x1E00...0x1EFF: return scalar.value != 0xD7 && scalar.value != 0xF7
        default: return false
        }
    }

    private static func latinRuns(in tokens: [Token]) -> [[Token]] {
        var runs: [[Token]] = [], current: [Token] = []
        for token in tokens {
            if token.kind == .latin, token.text.allSatisfy(isLatinScript) {
                current.append(token)
            } else if !current.isEmpty {
                runs.append(current)
                current = []
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }
}
