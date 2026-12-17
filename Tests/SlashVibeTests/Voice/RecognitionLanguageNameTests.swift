import Foundation
import Testing
@testable import SlashVibeApp

@Suite("RecognitionLanguageName")
struct RecognitionLanguageNameTests {
    @Test(arguments: [
        // Same name in both languages: shown once.
        ("en", "en", "English", nil),
        // Different names: its own name first, the interface name as the gloss.
        ("es", "en", "Español", "Spanish"),
        ("fr", "de", "Français", "Französisch"),
        // A code the system cannot name is shown as the code.
        ("qqq", "en", "qqq", nil),
    ] as [(String, String, String, String?)])
    func languageMenuNamesEachLanguageInItsOwnTongueWithTheInterfaceNameBeside(
        code: String, interface: String, title: String, gloss: String?
    ) {
        let name = RecognitionLanguageName(code: code, interfaceLocale: Locale(identifier: interface))
        #expect(name.title == title)
        #expect(name.gloss == gloss)
    }

    @Test(arguments: ["en", "de"])
    func languageMenuListsLanguagesByTheirOwnNamesLatinScriptFirstInEveryInterface(interface: String) {
        let ordered = RecognitionLanguageName.ordered(["ru", "es", "el", "en", "de"], interfaceLocale: Locale(identifier: interface))
        #expect(ordered.map(\.code) == ["de", "en", "es", "el", "ru"])
    }
}
