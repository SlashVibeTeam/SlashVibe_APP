import Foundation

/// When two pieces of Latin text count as the same word, for every dictionary rule that asks. A comparison builds a
/// `key` and names the spelling details it ignores on top of case and whitespace, which are always ignored; one set of
/// endings says which longer words are still the same word.
enum LatinSpelling {
    /// Spelling details a comparison may ignore on top of case and whitespace.
    struct Details: OptionSet, Sendable {
        let rawValue: Int
        /// `'` and `’`: lets → let's, dont → don't.
        static let apostrophes = Details(rawValue: 1 << 0)
        /// `.` and `-`: next js → Next.js, Claude Code → Claude-Code.
        static let dotsAndHyphens = Details(rawValue: 1 << 1)
    }

    /// The text lowercased, without whitespace and without the ignored details. Equal keys: the same word spelled
    /// another way.
    static func key(_ text: String, ignoring details: Details = []) -> String {
        text.lowercased().filter { character in
            !character.isWhitespace
                && !(details.contains(.apostrophes) && isApostrophe(character))
                && !(details.contains(.dotsAndHyphens) && (character == "." || character == "-"))
        }
    }

    /// Plural and possessive: the word plus one of these is the same word (cursors, Rust's, users'). Compared on keys.
    static let pluralOrPossessiveEndings: Set<String> = ["s", "es", "'s", "\u{2019}s", "s'", "s\u{2019}"]
    /// Plural and possessive, tense and degree: the same word changed for grammar (run → runs, test → tested,
    /// fast → faster).
    static let inflectionEndings = pluralOrPossessiveEndings.union(["ed", "d", "ing", "er", "est"])

    /// Whether the longer key is the shorter one plus an inflection ending.
    static func isInflection(_ a: String, _ b: String) -> Bool {
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        return long.hasPrefix(short) && inflectionEndings.contains(String(long.dropFirst(short.count)))
    }

    private static func isApostrophe(_ character: Character) -> Bool { character == "'" || character == "\u{2019}" }
}
