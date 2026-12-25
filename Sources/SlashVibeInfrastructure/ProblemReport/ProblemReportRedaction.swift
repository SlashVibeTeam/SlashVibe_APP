import Foundation

/// Masks personal data in the report text: the home folder becomes `~`, any other name under `/Users` becomes
/// `<user>` and an email address becomes `<email>`. No pattern matches across lines.
struct ProblemReportRedaction {
    /// A path separator as it appears plain, inside JSON, or percent-encoded in a URL.
    private static let separator = #"(?:/|\\/|%2[Ff])"#
    /// One character of a folder name, which JSON and `NSDictionary` descriptions may write as a `\uxxxx` escape.
    private static let nameUnit = #"(?:\\[Uu][0-9A-Fa-f]{4}|(?!%2[Ff])[^/\\\s"'<>:,;()\{\}\[\]=\&?#|])"#

    private let rules: [(pattern: NSRegularExpression, template: String)]

    init(homeDirectory: String) {
        var rules: [(NSRegularExpression, String)] = []
        var home = homeDirectory
        while home.hasSuffix("/") { home.removeLast() }
        if !home.isEmpty {
            rules.append((Self.expression(Self.homePattern(home), options: .caseInsensitive), "~"))
        }
        let unit = Self.nameUnit
        // A name with spaces is taken only when a separator closes it; otherwise the words after the path would go too.
        let name = "(?:\(unit)+(?: \(unit)+){1,3}(?=\(Self.separator))|\(unit)+)"
        rules.append((Self.expression("(\(Self.separator)Users\(Self.separator))(?!Shared(?!\(unit)))\(name)"), "$1<user>"))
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
        return characters.joined() + #"(?![\p{L}\p{M}\p{N}_\-]|\.[\p{L}\p{N}_]|%[C-F][0-9A-F]|\\U[0-9A-F]{4})"#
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
