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
        UserDictionaryEntry(id: 4, word: "Claude Code", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 5, word: "LLM", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 6, word: "Docker", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 7, word: "Rust", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 8, word: "Docker file", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 9, word: "Next.js", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 10, word: "Go", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 11, word: "Vite", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 12, word: "Visual Studio Code", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 13, word: "Cursor", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 14, word: "iPhone", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 15, word: "Swift", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
        UserDictionaryEntry(id: 16, word: "Python", createdAt: .distantPast, updatedAt: .distantPast, source: .learned),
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
        // Only part of the word changed, and that part is a different word: judged on the change alone.
        ("X8", "\u{6211}\u{5728}\u{98DE}\u{4E66}\u{4E0A}\u{770B}\u{5230}\u{4E86}", "\u{6211}\u{5728}\u{98DE}\u{673A}\u{4E0A}\u{770B}\u{5230}\u{4E86}", []),
        ("X9", "ask Claude Code to do it", "ask Claude Opus to do it", []),
        ("X10", "ask Claude Code to do it", "ask cloud code to do it", ["Claude", "Claude Code"]),
        // The word grew, it was not wrong.
        ("X11", "ask the LLM", "ask the LLMs", []),
        ("X12", "edit the Docker file", "edit the Dockerfile", []),
        // The word the user said holds the entry inside or at its end: it is still put back.
        ("X13", "we can Rust the team", "we can trust the team", ["Rust"]),
        // The same word spelled another way: only spaces, dots, hyphens or case changed.
        ("X14", "build it with Next.js", "build it with NextJS", []),
        ("X15", "ask Claude Code to do it", "ask Claude-Code to do it", []),
        // A common word that starts with the entry is what the user said, not the entry grown.
        ("X16", "this looks Go to me", "this looks good to me", ["Go"]),
        ("X17", "please Vite them", "please invite them", ["Vite"]),
        // Grown and respelled at once is still the entry.
        ("X18", "check the Docker file", "check the Dockerfiles", []),
        ("X19", "build it with Next.js", "build it with NextJS's", []),
        // A respelled part does not hide a real correction back in the same place.
        ("X20", "open Visual Studio Code now", "open virtual Studio code now", ["Visual Studio Code"]),
        // A plural or possessive is the same word, even when the table knows it as a common word.
        ("X21", "check Rust docs", "check Rust's docs", []),
        ("X22", "read Claude notes", "read Claude\u{2019}s notes", []),
        ("X23", "read the Go docs", "read the Go's docs", []),
        ("X24", "move the Cursor", "move the cursors", []),
        // Other common words grown from the entry are what the user said.
        ("X25", "keep it Go", "keep it going", ["Go"]),
        ("X26", "the pipe is Rust", "the pipe is rusty", ["Rust"]),
        // Names grown from the entry are the entry grown.
        ("X27", "buy two iPhone", "buy two iPhones", []),
        ("X28", "build it in Swift", "build it in SwiftUI", []),
        ("X29", "run Python", "run Python3", []),
    ])
    func takesOutOnlyLearnedWordsCorrectedBackToWhatWasSaid(_ id: String, _ original: String, _ corrected: String, _ expected: [String]) {
        #expect(reverted(original, corrected) == expected, "\(id)")
    }
}
