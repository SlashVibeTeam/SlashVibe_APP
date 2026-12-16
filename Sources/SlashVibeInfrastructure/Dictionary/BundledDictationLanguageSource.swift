import Foundation
import NaturalLanguage
import SlashVibeDomain

/// Language knowledge for auto-add to dictionary: the bundled Han pronunciation table and common English word list, plus
/// name and language recognition from the system Natural Language framework.
///
/// Both tables are build products (`Resources/Dictionary/`; sources and licenses in `Resources/ThirdPartyNotices/`);
/// a missing or unreadable table is a broken build and fails with `preconditionFailure`.
public struct BundledDictationLanguageSource: DictationLanguageSource {
    private let pinyin: [Character: [String]]
    private let commonEnglishWords: Set<String>

    public static func load(bundle: Bundle = .main) -> BundledDictationLanguageSource {
        guard let pinyinURL = bundle.url(forResource: "hanzi-pinyin", withExtension: "txt"),
              let wordsURL = bundle.url(forResource: "english-common-words", withExtension: "txt") else {
            preconditionFailure("dictionary language tables missing from the bundle — build is broken")
        }
        return load(pinyinTable: pinyinURL, commonWords: wordsURL)
    }

    /// Each pronunciation line is "character reading reading…" (toneless, ordered by frequency); each common-word line is
    /// one lowercase word.
    public static func load(pinyinTable: URL, commonWords: URL) -> BundledDictationLanguageSource {
        guard let pinyinText = try? String(contentsOf: pinyinTable, encoding: .utf8),
              let wordsText = try? String(contentsOf: commonWords, encoding: .utf8) else {
            preconditionFailure("dictionary language tables unreadable — build is broken")
        }
        var pinyin: [Character: [String]] = [:]
        for line in pinyinText.split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count >= 2, fields[0].count == 1, let character = fields[0].first else {
                preconditionFailure("hanzi-pinyin.txt malformed line — build is broken")
            }
            pinyin[character] = fields.dropFirst().map(String.init)
        }
        let words = Set(wordsText.split(separator: "\n").map(String.init))
        return BundledDictationLanguageSource(pinyin: pinyin, commonEnglishWords: words)
    }

    public func pinyinReadings(of character: Character) -> [String] {
        pinyin[character] ?? []
    }

    public func isCommonEnglishWord(_ lowercasedWord: String) -> Bool {
        commonEnglishWords.contains(lowercasedWord)
    }

    /// `NLTagger` is not thread-safe; each call creates a new one.
    public func nameRanges(in text: String) -> [Range<Int>] {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var ranges: [Range<Int>] = []
        let names: Set<NLTag> = [.personalName, .placeName, .organizationName]
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
                             options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, range in
            if let tag, names.contains(tag) {
                let start = text.distance(from: text.startIndex, to: range.lowerBound)
                ranges.append(start..<(start + text[range].count))
            }
            return true
        }
        return ranges
    }

    /// `NLLanguageRecognizer` is likewise created per call.
    public func dominantLanguage(of text: String, minimumConfidence: Double) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let best = recognizer.languageHypotheses(withMaximum: 1).first,
              best.value >= minimumConfidence else { return nil }
        return best.key.rawValue
    }
}
