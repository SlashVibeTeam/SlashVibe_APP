/// Finds the lines of Codex's `config.toml` that start a statement. Connecting and disconnecting share it, so both skip
/// the same multi-line values.
enum CodexConfigScanner {
    struct Line {
        /// The line with its ending ("\n" or "\r\n").
        let range: Range<String.Index>
        /// It starts outside every multi-line string and bracket.
        let isTopLevel: Bool
        /// Where its comment starts, or else its ending.
        let codeEnd: String.Index
        /// It ends inside a single-line string.
        let hasOpenString: Bool
    }

    /// The lines of a TOML text, and whether it ends outside every multi-line string and bracket. Reads UTF-8 bytes:
    /// a combining mark after a quote merges with it into one Character.
    static func scan(_ text: String) -> (lines: [Line], isComplete: Bool) {
        let bytes = text.utf8
        var lines: [Line] = []
        var lineStart = bytes.startIndex
        var startsTopLevel = true
        var quote: UInt8?
        var isMultiline = false
        var commentStart: String.Index?
        var depth = 0
        var hasStrayCloser = false
        var index = bytes.startIndex

        func endLine(at end: String.Index, before next: String.Index) {
            lines.append(Line(range: lineStart..<next, isTopLevel: startsTopLevel,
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
                startsTopLevel = quote == nil && depth == 0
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
                default:
                    break
                }
            }
            index = bytes.index(index, offsetBy: width, limitedBy: bytes.endIndex) ?? bytes.endIndex
        }
        if lineStart < bytes.endIndex { endLine(at: bytes.endIndex, before: bytes.endIndex) }
        return (lines, !isMultiline && depth == 0 && !hasStrayCloser)
    }
}
