import Foundation
import Testing
@testable import SlashVibeDomain

/// Which learned words a correction takes out: `docs/modules/VoiceInput/dictionary-auto-learn.md`, "Adding and making
/// room"; the ids match the document's examples. Chinese samples are written as Unicode escapes.
@Suite
struct DictationCorrectionRevertTests {
    private static let feishu = "\u{98DE}\u{4E66}"
    private let entries = [
        UserDictionaryEntry(id: 1, word: "Claude", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 2, word: feishu, createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 3, word: "Grafana", createdAt: .distantPast, updatedAt: .distantPast, source: .manual),
    ]

    private func reverted(_ original: String, _ corrected: String) -> [String] {
        DictationCorrectionLearner.revertedEntries(by: DictationCorrection(original: original, corrected: corrected),
                                                   in: entries, language: DictationCorrectionLearnerTests.language).map(\.word)
    }

    @Test(arguments: [
        // A hot word forced in where the user said something close to it, and put back.
        ("X1", "I keep the backups in the Claude", "I keep the backups in the cloud", ["Claude"]),
        ("X2", "\u{6211}\u{5728}\u{98DE}\u{4E66}\u{4E0A}\u{770B}\u{5230}\u{4E86}", "\u{6211}\u{5728}\u{98DE}\u{901F}\u{4E0A}\u{770B}\u{5230}\u{4E86}", [feishu]),
        // The user changed their mind, not recognition: the new text is not close to the word.
        ("X3", "ask Claude about it", "ask Gemini about it", []),
        ("X4", "\u{6211}\u{5728}\u{98DE}\u{4E66}\u{4E0A}\u{770B}\u{5230}\u{4E86}", "\u{6211}\u{5728}\u{5FAE}\u{4FE1}\u{4E0A}\u{770B}\u{5230}\u{4E86}", []),
        // The word stays: only its case changed, or the edit is elsewhere.
        ("X5", "ask Claude about it", "ask claude about it", []),
        ("X6", "ask Claude about Shunade", "ask Claude about Sinead", []),
        // Words added by hand are the user's own choice and are never taken out.
        ("X7", "set up Grafana today", "set up Graphana today", []),
    ])
    func takesOutOnlyLearnedWordsCorrectedBackToWhatWasSaid(_ id: String, _ original: String, _ corrected: String, _ expected: [String]) {
        #expect(reverted(original, corrected) == expected, "\(id)")
    }
}
