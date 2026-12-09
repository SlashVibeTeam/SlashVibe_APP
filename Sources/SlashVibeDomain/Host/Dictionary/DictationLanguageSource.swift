import Foundation

/// Language knowledge the auto-add word rules need: Han pronunciations, common English words, names in a sentence, and
/// the language of a sentence. The implementation bundles the pronunciation and common-word tables and uses the system
/// Natural Language framework for names; the word rules do not depend on where these come from.
public protocol DictationLanguageSource: Sendable {
    /// All readings of a Han character (toneless, ü written as v); empty when the table lacks it.
    func pinyinReadings(of character: Character) -> [String]
    /// Whether a lowercase English word is common (such as whether, cursor, john).
    func isCommonEnglishWord(_ lowercasedWord: String) -> Bool
    /// Ranges of person, place and organization names in a sentence (offsets counted in Characters).
    func nameRanges(in text: String) -> [Range<Int>]
    /// The most likely language of a sentence (BCP-47, such as `en`, `es`, `zh-Hans`); nil below `minimumConfidence`.
    func dominantLanguage(of text: String, minimumConfidence: Double) -> String?
}
