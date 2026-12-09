import Foundation

/// English corrections, and Chinese replaced by English: only words that look like proper names are learned — names,
/// brands, terms, acronyms.
extension DictationCorrectionLearner {
    /// Spelling change: when the edit distance between old and new word, divided by the longer one, exceeds this, it is a
    /// different word rather than a mishearing (the threshold OpenWhispr uses).
    static let latinDistanceRatio = 0.65
    /// Stricter when both old and new are common words (Jon → John, Katherine → Kathryn): a large difference is a content
    /// edit (Monday → Tuesday).
    static let commonWordDistanceRatio = 0.34

    static func latinCandidate(_ hunk: Hunk, fromCJK: Bool, _ context: Context) -> String? {
        guard hunk.inserted.count <= maxLatinPhraseWords,
              let first = hunk.inserted.first, let last = hunk.inserted.last else { return nil }
        let word = UserDictionaryWord.normalize(String(context.corrected[first.start..<last.end]))
        let words = hunk.inserted.map(\.text)
        guard word.count >= 2, word.count <= UserDictionaryLimit.maxCharactersPerWord,
              word.contains(where: \.isLetter),
              !words.allSatisfy({ stopWords.contains($0.lowercased()) }) else { return nil }
        let atSentenceStart = !fromCJK && isSentenceStart(first.start, in: context.corrected)
        guard words.contains(where: { looksLikeName($0, atSentenceStart: atSentenceStart && $0 == words[0], context.language) })
        else { return nil }
        if fromCJK { return word }

        let oldText = hunk.removed.map(\.text).joined(separator: " ")
        let oldLower = oldText.lowercased().filter { !$0.isWhitespace }, newLower = word.lowercased().filter { !$0.isWhitespace }
        // Changing only an apostrophe (lets → let's, dont → don't) fixes spelling, not a mishearing.
        guard oldLower.filter({ !isApostrophe($0) }) != newLower.filter({ !isApostrophe($0) }) || oldLower == newLower
        else { return nil }
        // Changing only case, spaces, dots or hyphens: brand spelling (github → GitHub) and joining (git hub → GitHub,
        // next js → Next.js).
        if squashed(oldText) == squashed(word) { return word }

        let oldWords = hunk.removed.map { $0.text.lowercased() }, newWords = words.map { $0.lowercased() }
        let allCommon = (oldWords + newWords).allSatisfy { context.language.isCommonEnglishWord($0) }
        if allCommon, oldWords.count == 1, newWords.count == 1, isInflection(oldWords[0], newWords[0]) { return nil }
        let threshold = allCommon ? commonWordDistanceRatio : latinDistanceRatio
        guard distanceRatio(squashed(oldText), squashed(word)) <= threshold else { return nil }
        return word
    }

    /// Proper-name signals, any one of: an inner capital (iPhone), an all-caps acronym of at least two letters (PR, API), a
    /// digit (EC2), not a common word (Vercel), a capital initial mid-sentence (Cursor, John; not at sentence start).
    static func looksLikeName(_ word: String, atSentenceStart: Bool, _ language: any DictationLanguageSource) -> Bool {
        let letters = word.filter(\.isLetter)
        guard !letters.isEmpty, !stopWords.contains(word.lowercased()) else { return false }
        if word.dropFirst().contains(where: \.isUppercase) { return true }
        if letters.count >= 2, letters.allSatisfy(\.isUppercase) { return true }
        if word.contains(where: \.isNumber) { return true }
        if !language.isCommonEnglishWord(word.lowercased()) { return true }
        return !atSentenceStart && word.first?.isUppercase == true
    }

    /// Whether what precedes this position (skipping whitespace) is the start of the text or sentence-ending punctuation.
    static func isSentenceStart(_ offset: Int, in characters: [Character]) -> Bool {
        var index = offset - 1
        while index >= 0, characters[index].isWhitespace { index -= 1 }
        return index < 0 || ".!?\u{3002}\u{FF01}\u{FF1F}\n".contains(characters[index])
    }

    static func squashed(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace && $0 != "." && $0 != "-" }
    }

    static func isApostrophe(_ character: Character) -> Bool { character == "'" || character == "’" }

    /// An inflection (number, tense) is a grammar fix, not a mishearing. Judged only when both are common words
    /// (postgress → Postgres is not a plural).
    static func isInflection(_ a: String, _ b: String) -> Bool {
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        guard long.hasPrefix(short) else { return false }
        return ["s", "es", "ed", "d", "ing", "er", "est", "'s", "’s"].contains(String(long.dropFirst(short.count)))
    }

    /// Function words never learned whatever the edit: swapping one for another is a content edit, and capitalizing one
    /// only marks sentence start or emphasis.
    static let stopWords: Set<String> = Set("""
    the and for not with you this but his from they say her she will one all would there their what out about who \
    get which when make can like time just him know take into year your good some could them see other than then now \
    look only come over think also back after use two how our work first well way even new want because any these give \
    day most are was were been has had did does said went made got came took saw knew thought where why here very much \
    many still too again off down never every own same another both each few more less last next while before through \
    under between should might must being have that its yes okay ok hey
    """.split(separator: " ").map(String.init))
}
