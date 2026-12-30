import Foundation

/// Reads Codex's `config.toml` statement by statement. Connecting and disconnecting share it, so both see the same
/// tables and keys, however spelled, and skip the same multi-line values.
enum CodexConfigScanner {
    /// A top-level line together with the lines of the multi-line value it opens.
    struct Statement {
        enum Content {
            case blank
            case comment
            /// A table header and its decoded path.
            case table([String], isArray: Bool)
            /// An assignment: its decoded key, and where its value stands, without the space or comment after it. A
            /// scalar value is no array or inline table, and runs past its line only as a multi-line string; any other
            /// shape may be an unclosed value that took in the lines after it.
            case setting([String], value: Range<String.Index>, isScalar: Bool)
            /// An unreadable line that starts with "[" may still be a header, so it ends the table before it.
            case unreadable(startsWithBracket: Bool)
        }

        /// From its first line through the ending of its last.
        let range: Range<String.Index>
        let content: Content
    }

    private struct Line {
        /// The line with its ending ("\n" or "\r\n").
        let range: Range<String.Index>
        /// It starts outside every multi-line string and bracket.
        let isTopLevel: Bool
        /// It starts inside a multi-line string.
        let startsInString: Bool
        /// Where its comment starts, or else its ending.
        let codeEnd: String.Index
        /// It ends inside a single-line string.
        let hasOpenString: Bool
    }

    /// The text of the file, and the byte order mark that decoding drops and every rewrite puts back.
    static func decode(_ data: Data) -> (byteOrderMark: Data, text: String)? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return (data.prefix(data.count - text.utf8.count), text)
    }

    /// The statements of a TOML text, covering all of it, and whether it ends outside every multi-line string and
    /// bracket.
    static func statements(_ text: String) -> (statements: [Statement], isComplete: Bool) {
        statements(text[...])
    }

    /// The entries of the inline table that is the whole of `value`, their keys decoded; nil when it is no inline table or
    /// cannot be read.
    static func inlineTable(
        _ value: Range<String.Index>, in text: String
    ) -> [(key: [String], value: Range<String.Index>)]? {
        let bytes = text[value].utf8
        guard bytes.count > 1, bytes.first == UInt8(ascii: "{"), bytes.last == UInt8(ascii: "}") else { return nil }
        let inside = Substring(bytes.dropFirst().dropLast())
        let scan = scan(inside)
        guard scan.isComplete else { return nil }
        var entries: [(key: [String], value: Range<String.Index>)] = []
        var start = inside.startIndex
        for end in scan.commas + [inside.endIndex] {
            var settings = 0
            for statement in statements(inside[start..<end]).statements {
                switch statement.content {
                case .blank, .comment:
                    continue
                case .table, .unreadable:
                    return nil
                case let .setting(key, value, _):
                    entries.append((key, value))
                    settings += 1
                }
            }
            // Only the last piece may be empty: after a trailing comma, or in a table without entries.
            guard settings == 1 || (settings == 0 && end == inside.endIndex) else { return nil }
            if end < inside.endIndex { start = text.utf8.index(after: end) }
        }
        return entries
    }

    private static func statements(_ text: Substring) -> (statements: [Statement], isComplete: Bool) {
        let scan = scan(text)
        var groups: [(range: Range<String.Index>, codeEnd: String.Index, hasOpenString: Bool,
                      continuesInString: Bool)] = []
        for line in scan.lines {
            if line.isTopLevel {
                groups.append((line.range, line.codeEnd, line.hasOpenString, true))
            } else {
                // The first line is always top-level.
                let last = groups.count - 1
                groups[last].range = groups[last].range.lowerBound..<line.range.upperBound
                groups[last].codeEnd = line.codeEnd
                groups[last].hasOpenString = groups[last].hasOpenString || line.hasOpenString
                groups[last].continuesInString = groups[last].continuesInString && line.startsInString
            }
        }
        let statements = groups.map { group in
            let code = trimmed(text[group.range.lowerBound..<group.codeEnd])
            let content: Statement.Content
            if group.hasOpenString {
                content = .unreadable(startsWithBracket: code.utf8.first == UInt8(ascii: "["))
            } else if code.isEmpty {
                content = text.utf8[group.codeEnd..<group.range.upperBound].first == UInt8(ascii: "#")
                    ? .comment : .blank
            } else {
                content = self.content(of: code, continuesInString: group.continuesInString)
            }
            return Statement(range: group.range, content: content)
        }
        return (statements, scan.isComplete)
    }

    private static func content(of code: Substring, continuesInString: Bool) -> Statement.Content {
        let bytes = code.utf8
        if bytes.first == UInt8(ascii: "[") {
            let isArray = bytes.starts(with: "[[".utf8)
            let brackets = isArray ? 2 : 1
            guard let (path, rest, _) = keyPath(Substring(bytes.dropFirst(brackets))),
                  rest.utf8.elementsEqual(repeatElement(UInt8(ascii: "]"), count: brackets))
            else { return .unreadable(startsWithBracket: true) }
            return .table(path, isArray: isArray)
        }
        guard let (key, rest, _) = keyPath(code), rest.utf8.first == UInt8(ascii: "=") else {
            return .unreadable(startsWithBracket: false)
        }
        let value = trimmed(Substring(rest.utf8.dropFirst()))
        let isCollection = value.utf8.first == UInt8(ascii: "[") || value.utf8.first == UInt8(ascii: "{")
        let isMultilineString = continuesInString
            && (value.utf8.starts(with: "\"\"\"".utf8) || value.utf8.starts(with: "'''".utf8))
        return .setting(key, value: value.startIndex..<value.endIndex,
                        isScalar: !isCollection && (!value.utf8.contains(UInt8(ascii: "\n")) || isMultilineString))
    }

    /// TOML whitespace.
    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t")
    }

    /// `text` without the space around it, its indices still those of the whole text.
    private static func trimmed(_ text: Substring) -> Substring {
        let bytes = text.utf8.drop(while: isSpace)
        let end = bytes.lastIndex { !isSpace($0) }.map(bytes.index(after:)) ?? bytes.startIndex
        return Substring(bytes[..<end])
    }

    /// The final name in a single table header, including quotes, excluding surrounding whitespace and comments.
    static func lastTableKey(in header: Substring) -> Range<String.Index>? {
        keyPath(Substring(trimmed(header).utf8.dropFirst()))?.lastKey
    }

    /// The dotted key at the start of `text`, decoded, and what follows it.
    private static func keyPath(_ text: Substring) -> (path: [String], rest: Substring, lastKey: Range<String.Index>)? {
        func isBare(_ byte: UInt8) -> Bool {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "-"): true
            default: false
            }
        }
        var path: [String] = []
        var rest = text.utf8[...]
        var lastKey: Range<String.Index>
        repeat {
            if !path.isEmpty { rest = rest.dropFirst() }
            rest = rest.drop(while: isSpace)
            let start = rest.startIndex
            let bare = rest.prefix(while: isBare)
            if !bare.isEmpty {
                path.append(String(decoding: bare, as: UTF8.self))
                rest = rest[bare.endIndex...]
            } else {
                guard let string = quotedString(rest) else { return nil }
                path.append(string.value)
                rest = string.rest
            }
            lastKey = start..<rest.startIndex
            rest = rest.drop(while: isSpace)
        } while rest.first == UInt8(ascii: ".")
        return (path, Substring(rest), lastKey)
    }

    /// The single-line basic or literal string at the start of `bytes`, decoded, and what follows its closing quote.
    static func quotedString(_ bytes: Substring.UTF8View) -> (value: String, rest: Substring.UTF8View)? {
        var rest = bytes
        guard let quote = rest.popFirst(), quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") else { return nil }
        var value: [UInt8] = []
        while let byte = rest.popFirst() {
            if byte == quote { return (String(decoding: value, as: UTF8.self), rest) }
            if quote == UInt8(ascii: "'") {
                value.append(byte)
            } else if byte == UInt8(ascii: "\\") {
                guard let scalar = escapedScalar(&rest) else { return nil }
                value.append(contentsOf: String(scalar).utf8)
            } else {
                // A basic string holds no control character but tab.
                guard byte == UInt8(ascii: "\t") || (byte >= 0x20 && byte != 0x7F) else { return nil }
                value.append(byte)
            }
        }
        return nil
    }

    /// The character a basic-string escape stands for, consuming what follows its backslash.
    private static func escapedScalar(_ rest: inout Substring.UTF8View) -> Unicode.Scalar? {
        let digits: Int
        switch rest.popFirst() {
        case UInt8(ascii: "b"): return "\u{8}"
        case UInt8(ascii: "t"): return "\t"
        case UInt8(ascii: "n"): return "\n"
        case UInt8(ascii: "f"): return "\u{C}"
        case UInt8(ascii: "r"): return "\r"
        case UInt8(ascii: "e"): return "\u{1B}"
        case UInt8(ascii: "\""): return "\""
        case UInt8(ascii: "\\"): return "\\"
        case UInt8(ascii: "x"): digits = 2
        case UInt8(ascii: "u"): digits = 4
        case UInt8(ascii: "U"): digits = 8
        default: return nil
        }
        let hex = rest.prefix(digits)
        // Checked digit by digit: the integer parser would also take a sign.
        guard hex.count == digits, hex.allSatisfy({ Character(Unicode.Scalar($0)).isHexDigit }),
              let code = UInt32(String(decoding: hex, as: UTF8.self), radix: 16) else { return nil }
        rest.removeFirst(digits)
        return Unicode.Scalar(code)
    }

    /// The lines of a TOML text, the commas outside every string, bracket and comment, and whether it ends outside every
    /// multi-line string and bracket. Reads UTF-8 bytes: a combining mark after a quote merges with it into one Character.
    private static func scan(_ text: Substring) -> (lines: [Line], commas: [String.Index], isComplete: Bool) {
        let bytes = text.utf8
        var lines: [Line] = []
        var commas: [String.Index] = []
        var lineStart = bytes.startIndex
        var startsTopLevel = true
        var startsInString = false
        var quote: UInt8?
        var isMultiline = false
        var commentStart: String.Index?
        var depth = 0
        var hasStrayCloser = false
        var index = bytes.startIndex

        func endLine(at end: String.Index, before next: String.Index) {
            lines.append(Line(range: lineStart..<next, isTopLevel: startsTopLevel, startsInString: startsInString,
                              codeEnd: commentStart ?? end, hasOpenString: quote != nil && !isMultiline))
        }

        /// Length of the run of `byte` starting at `index`, counted up to `limit`.
        func run(of byte: UInt8, upTo limit: Int) -> Int {
            bytes[index...].prefix(limit).prefix { $0 == byte }.count
        }

        while index < bytes.endIndex {
            let byte = bytes[index]
            var width = 1
            if byte == UInt8(ascii: "\n") {
                let next = bytes.index(after: index)
                var end = index
                if end > lineStart, bytes[bytes.index(before: end)] == UInt8(ascii: "\r") {
                    end = bytes.index(before: end)
                }
                endLine(at: end, before: next)
                lineStart = next
                commentStart = nil
                if !isMultiline { quote = nil }
                startsInString = quote != nil
                startsTopLevel = !startsInString && depth == 0
            } else if commentStart != nil {
                // Nothing in a comment opens or closes a value.
            } else if let open = quote {
                if byte == UInt8(ascii: "\\"), open == UInt8(ascii: "\"") {
                    // An escaped byte is content; a line end is still counted as one.
                    if bytes[index...].dropFirst().first != UInt8(ascii: "\n") { width = 2 }
                } else if byte == open {
                    // Up to two quotes before the closing three are content.
                    width = isMultiline ? run(of: open, upTo: 5) : 1
                    if !isMultiline || width >= 3 {
                        quote = nil
                        isMultiline = false
                    }
                }
            } else {
                switch byte {
                case UInt8(ascii: "#"):
                    commentStart = index
                case UInt8(ascii: "\""), UInt8(ascii: "'"):
                    quote = byte
                    isMultiline = run(of: byte, upTo: 3) == 3
                    if isMultiline { width = 3 }
                case UInt8(ascii: "["), UInt8(ascii: "{"):
                    depth += 1
                case UInt8(ascii: "]"), UInt8(ascii: "}"):
                    if depth == 0 { hasStrayCloser = true } else { depth -= 1 }
                case UInt8(ascii: ","):
                    if depth == 0 { commas.append(index) }
                default:
                    break
                }
            }
            index = bytes.index(index, offsetBy: width, limitedBy: bytes.endIndex) ?? bytes.endIndex
        }
        if lineStart < bytes.endIndex { endLine(at: bytes.endIndex, before: bytes.endIndex) }
        return (lines, commas, !isMultiline && depth == 0 && !hasStrayCloser)
    }
}
