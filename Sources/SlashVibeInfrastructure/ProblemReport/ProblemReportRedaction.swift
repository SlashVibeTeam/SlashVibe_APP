import Foundation

/// Masks personal data in the report text: the home folder becomes `~`, any other name under `/Users` becomes
/// `<user>` and an email address becomes `<email>`. No pattern matches across lines.
struct ProblemReportRedaction {
    /// A path separator as it appears plain, inside JSON, or percent-encoded in a URL.
    private static let separator = #"(?:/|\\/|\\[Uu]002[Ff]|%2[Ff])"#
    private static let escapedCharacter = #"\\(?:[Uu](?!002[Ff])[0-9A-Fa-f]{4}|["\\])"#
    private static let pathUnit = #"(?:\#(escapedCharacter)|(?!%2[Ff])[^/\\"\v])"#
    /// A following key normally starts a new log field. A path separator inside its value can instead close a
    /// folder such as 'Shared A=Name'. A quoted word inside an unquoted folder belongs to that folder too.
    private static let nextKey = #"\h+[\w.-]+="#
    private static let unit = #"(?:(?!\#(nextKey))\#(pathUnit))"#
    private static let assignments = #"(?:\#(nextKey)\#(unit)++)++(?=\#(separator))"#
    private static let character = #"(?:\#(unit)|\#(assignments)|(?<=\h)"\#(unit)*+")"#
    /// A separator or a closing quote disambiguates a name with spaces from prose after a path.
    private static let component = #"\#(character)+(?=\#(separator)|["'](?=$|[\s,;\]})]))"#
    /// In unquoted prose without a closing separator, leave the words and final punctuation alone.
    private static let nameUnit = #"(?:\#(escapedCharacter)|(?!%2[Ff])[^/\\\s"'<>:,;()\{\}\[\]=\&?#|.]|[.'](?=[\p{L}\p{M}\p{N}_]))"#
    private static let name = "(?:\(component)|\(nameUnit)+)"

    private let rules: [(pattern: NSRegularExpression, template: String)]

    init(homeDirectory: String) {
        var rules: [(NSRegularExpression, String)] = []
        var home = homeDirectory
        while home.hasSuffix("/") { home.removeLast() }
        let homePath = Self.homePattern(home)
        let users = "(\(Self.separator)(?i:Users)\(Self.separator))"
        // Match a complete value before a space can make a longer folder look like the current home or Shared.
        // Inside a quoted path, text such as 'status=failed' is part of the folder until the separator or quote.
        func maskFolder(start: String, unit: String, end: String) {
            let pattern = #"\#(start)(?!(?i:\#(homePath))\#(end))\#(users)(?!Shared\#(end))\#(unit)++(?=\#(end))"#
            rules.append((Self.expression(pattern), "$1<user>"))
        }
        maskFolder(start: #"(?<=")"#, unit: Self.pathUnit, end: #"(?:\#(Self.separator)|")"#)
        maskFolder(start: #"(?:^|(?<=\] )|(?<==))"#, unit: Self.character, end: #"(?:$|\#(Self.nextKey))"#)
        if !home.isEmpty {
            rules.append((Self.expression(homePath, options: .caseInsensitive), "~"))
        }
        let shared = "Shared(?!\(Self.name))"
        rules.append((Self.expression("\(users)(?!\(shared))\(Self.name)"), "$1<user>"))
        let part = #"[\p{L}\p{M}\p{N}._%+\-]"#
        let label = #"[\p{L}\p{M}\p{N}\-]+"#
        rules.append((Self.expression("(?<!\(part))\(part)+(?:@|%40)\(label)(?:\\.\(label))*\\.\\p{L}{2,}"), "<email>"))
        self.rules = rules
    }

    func redact(_ text: String) -> String {
        rules.reduce(text) { text, rule in
            rule.pattern.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: rule.template)
        }
    }

    /// The home folder in every spelling a log line may carry. Each character matches composed or decomposed (file
    /// URLs are decomposed), and each of its scalars plain, percent-encoded (URLs) or as a `\Uxxxx` escape
    /// (`NSDictionary` descriptions). The match must end where the folder name ends, so `/Users/sam` leaves
    /// `/Users/sammy` alone.
    private static func homePattern(_ home: String) -> String {
        let characters = home.map { character -> String in
            if character == "/" { return separator }
            let value = String(character)
            let composed = scalarsPattern(value.precomposedStringWithCanonicalMapping)
            let decomposed = scalarsPattern(value.decomposedStringWithCanonicalMapping)
            // Identical alternatives would multiply the backtracking of a near miss. `String` equality cannot tell the
            // two apart: it treats composed and decomposed text as equal.
            return composed.utf8.elementsEqual(decomposed.utf8) ? composed : "(?:\(composed)|\(decomposed))"
        }
        return characters.joined() + "(?!\(name))"
    }

    private static func scalarsPattern(_ text: String) -> String {
        text.unicodeScalars.map { scalar -> String in
            let plain = String(scalar)
            var spellings = [
                NSRegularExpression.escapedPattern(for: plain),
                plain.utf8.map { String(format: "%%%02X", $0) }.joined(),
            ]
            if !scalar.isASCII {
                spellings.append(plain.utf16.map { String(format: "\\\\U%04x", $0) }.joined())
            }
            return "(?:" + spellings.joined(separator: "|") + ")"
        }.joined()
    }

    private static func expression(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            preconditionFailure("Invalid redaction pattern: \(error)")
        }
    }
}
