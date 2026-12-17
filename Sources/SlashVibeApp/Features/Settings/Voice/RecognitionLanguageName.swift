import Foundation

/// How the recognition language menu names a language: in its own language first, so a reader finds the one they speak,
/// with the interface-language name as a gloss. Both names come from the system; a code it does not know is shown as is.
struct RecognitionLanguageName {
    let code: String
    let title: String
    /// nil when the interface-language name reads the same as `title`, or the system has no second name.
    let gloss: String?

    init(code: String, interfaceLocale: Locale) {
        let ownLocale = Locale(identifier: code)
        let own = ownLocale.localizedString(forIdentifier: code)?.capitalized(with: ownLocale)
        let interface = interfaceLocale.localizedString(forIdentifier: code)?.capitalized(with: interfaceLocale)
        self.code = code
        title = own ?? interface ?? code
        gloss = interface == title ? nil : interface
    }

    /// The menu order of multilingual language pickers: by each language's own name under the root (language-neutral) Unicode collation,
    /// so Latin-script names come first, then Greek, Cyrillic, Arabic, Indic, Thai and the CJK names, the same in every interface language.
    static func ordered(_ codes: [String], interfaceLocale: Locale) -> [RecognitionLanguageName] {
        let root = Locale(identifier: "")
        return codes.map { RecognitionLanguageName(code: $0, interfaceLocale: interfaceLocale) }
            .sorted { $0.title.compare($1.title, locale: root) == .orderedAscending }
    }
}
