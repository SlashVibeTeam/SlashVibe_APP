import Foundation

/// Plugin snapshots and the smaller cloud recognition window have different
/// geometry and disclosure rules. Both prefer exact spelling from AX.
public enum HostScreenLineMerger {
    /// Geometry-first merge (scene-routing.md "cross-source dedup"): each OCR line is checked for duplication against the AX lines;
    /// a spatial overlap, an exact whole-line match, or a whitespace-stripped substring match on any one deletes that OCR line; the rest keep their original text and order.
    /// A mixed OCR block deletes only the sub-lines that hit. Returns nil when both sources are empty; when a single source is empty it degrades to the other.
    public static func mergedScreenLines(
        axLines: [String]?,
        axRects: [HostScreenRect?]?,
        ocrLines: [String]?,
        ocrRects: [[HostScreenRect?]]?
    ) -> [String]? {
        let ax = axLines ?? []
        let ocr = ocrLines ?? []
        guard !(ax.isEmpty && ocr.isEmpty) else { return nil }
        let filteredOCR = removingDuplicateLines(
            axLines: ax,
            axRects: axRects ?? Array(repeating: nil, count: ax.count),
            ocrLines: ocr,
            ocrRects: ocrRects
        )
        let merged = ax + filteredOCR
        return merged.isEmpty ? nil : merged
    }

    /// Minimum length for OCR whitespace-stripped substring matching: short lines get only exact and spatial checks, to avoid deleting short words by mistake.
    private static let substringMatchMinimum = 12

    static func removingDuplicateLines(
        axLines: [String],
        axRects: [HostScreenRect?],
        ocrLines: [String],
        ocrRects: [[HostScreenRect?]]?
    ) -> [String] {
        let axTrimmed = Set(axLines.map { $0.trimmingCharacters(in: .whitespaces) })
        // Haystack for whitespace-stripped substring matching: all AX text, whitespace-stripped and concatenated. Where head/tail middle sections are elided,
        // a false substring could in theory be stitched across segments — it would need an OCR line's text to bridge two far-apart passages, so the probability is negligible.
        let axCompacted = axLines.map { $0.filter { !$0.isWhitespace } }.joined(separator: "\n")
        var keptBlocks: [String] = []
        for (blockIndex, block) in ocrLines.enumerated() {
            let subLines = block.components(separatedBy: .newlines)
            let blockRects = ocrRects?[safe: blockIndex] ?? []
            var kept: [String] = []
            var changed = false
            for (lineIndex, line) in subLines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { kept.append(line); continue }
                let lineRect = blockRects[safe: lineIndex] ?? nil
                if isDuplicate(trimmed, lineRect: lineRect, axLines: axLines, axRects: axRects,
                              axTrimmed: axTrimmed, axCompacted: axCompacted) {
                    changed = true
                } else {
                    kept.append(line)
                }
            }
            if !changed { keptBlocks.append(block) }
            else if kept.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                keptBlocks.append(kept.joined(separator: "\n"))
            }
        }
        return keptBlocks
    }

    /// Judgment order: spatial overlap (both sources' line rects present) → exact whole line → whitespace-stripped substring (ASCII boundary intact).
    private static func isDuplicate(
        _ line: String,
        lineRect: HostScreenRect?,
        axLines: [String],
        axRects: [HostScreenRect?],
        axTrimmed: Set<String>,
        axCompacted: String
    ) -> Bool {
        if axTrimmed.contains(line) { return true }
        if let lineRect {
            for index in axLines.indices {
                guard let axRect = axRects[safe: index] ?? nil else { continue }
                if axRect.intersectionArea(with: lineRect) >= 0.5 * lineRect.width * lineRect.height
                    || axRect.contains(lineRect.midX, lineRect.midY) {
                    return true
                }
            }
        }
        let compacted = line.filter { !$0.isWhitespace }
        guard compacted.count >= substringMatchMinimum,
              let range = axCompacted.range(of: compacted) else { return false }
        let startIndex = axCompacted.distance(from: axCompacted.startIndex, to: range.lowerBound)
        return hasIdentifierBoundaries(Array(axCompacted), start: startIndex, length: compacted.count)
    }

    /// ASCII identifier boundary: the matched range must not cut an identifier (a run of letters/digits/path separators) in half
    /// (for example a token like `src/identifiers.swift` does not count as a substring hit).
    private static func hasIdentifierBoundaries(_ characters: [Character], start: Int, length: Int) -> Bool {
        func isIdentifierCharacter(_ character: Character) -> Bool {
            character.isASCII && (character.isLetter || character.isNumber || "_./:\\-".contains(character))
        }
        let end = start + length
        if start > 0, isIdentifierCharacter(characters[start]), isIdentifierCharacter(characters[start - 1]) {
            return false
        }
        if end < characters.count, isIdentifierCharacter(characters[end - 1]), isIdentifierCharacter(characters[end]) {
            return false
        }
        return true
    }

}

extension Array {
    /// Out-of-bounds-safe access (dedup aligns the two sources' rectangles by line, defaulting to nil when lengths differ).
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension HostScreenLineMerger {
    /// Both inputs are already scoped to the same small region around the insertion point.
    /// AX containers can span unrelated labels, so geometry alone cannot suppress OCR here.
    public static func cloudContext(
        ax: HostScreenTextContext?, ocr: HostScreenLineSnapshot?, limit: Int
    ) -> String? {
        var lines: [String] = []
        var remaining = min(limit, 240)
        let axLines = ax?.lines ?? []
        let ocrLines = ocr?.lines ?? []
        for block in axLines + ocrLines {
            for raw in block.split(whereSeparator: \.isNewline) {
                let line = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let cost = line.unicodeScalars.count + (lines.isEmpty ? 0 : 1)
                guard cost <= remaining, line.contains(where: \.isLetter),
                      !sensitive(line), !lines.contains(line) else { continue }
                let compact = line.filter { !$0.isWhitespace }
                guard !lines.contains(where: { existing in
                    let candidate = existing.filter { !$0.isWhitespace }
                    if candidate == compact { return true }
                    guard compact.count >= substringMatchMinimum,
                          let match = candidate.range(of: compact) else { return false }
                    return hasIdentifierBoundaries(
                        Array(candidate), start: candidate.distance(from: candidate.startIndex, to: match.lowerBound),
                        length: compact.count
                    )
                }) else { continue }
                remaining -= cost
                lines.append(line)
                if lines.count == 6 { return lines.joined(separator: "\n") }
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private static func sensitive(_ line: String) -> Bool {
        let text = line.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            .filter { !$0.isWhitespace }
        return sensitiveMarkers.contains { text.contains($0) }
    }

    // Compare labels in every supported script regardless of the spoken language.
    private static let sensitiveMarkers = [
        "://", "www.", "@", "password", "passwd", "secret", "apikey", "api_key",
        "api-key", "token", "bearer", "sk-", "verificationcode", "securitycode",
        "验证码", "密码", "密钥", "驗證碼", "密碼", "金鑰",
        "contraseña", "contrasena", "códigodeverificación", "codigodeverificacion",
        "motdepasse", "codedevérification", "codedeverification",
        "passwort", "bestätigungscode", "verifizierungscode",
        "senha", "códigodeverificação", "codigodeverificacao",
        "パスワード", "暗証番号", "認証コード", "確認コード", "비밀번호", "인증코드", "인증번호",
        "codicediverifica", "пароль", "кодподтверждения", "wachtwoord", "verificatiecode"
    ]
}
