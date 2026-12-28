import Foundation

/// Only edit unambiguous, single-line settings. Ambiguous table paths and
/// multiline values can hide another assignment or put it in a different table.
enum CodexHookConfiguration {
    /// Whether the user wrote `hooks = false`. A file that is missing or cannot be edited does not say so.
    static func turnsHooksOff(_ data: Data?) -> Bool {
        guard let data else { return false }
        do {
            _ = try prepare(data, installing: true)
            return false
        } catch {
            return error as? HookInstaller.InstallError == .userDisabledCodexHooks
        }
    }

    static func prepare(_ data: Data, installing: Bool) throws -> Data {
        let unsupported = HookInstaller.InstallError.unsupportedConfiguration
        guard let text = String(data: data, encoding: .utf8),
              !text.contains("\0") else { throw unsupported }
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        var lines = text.components(separatedBy: newline)
        var section = ""
        var rootFlag = false
        var features: Int?
        var flag: Bool?
        var tables = Set<String>()
        var keys = Set<String>()
        for (index, raw) in lines.enumerated() {
            guard !raw.contains(where: \.isNewline) else { throw unsupported }
            let line = try statement(raw)
            if line.isEmpty { continue }
            if line.hasPrefix("[") {
                guard line.hasSuffix("]"), !line.hasPrefix("[[") else { throw unsupported }
                section = line.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                guard section.range(of: #"^(?:[\w-]+|"[^"\\]+"|'[^']+')(?:\.(?:[\w-]+|"[^"\\]+"|'[^']+'))*$"#,
                                    options: .regularExpression) != nil,
                      tables.insert(section).inserted else { throw unsupported }
                keys.removeAll()
                let root = section.prefix { $0 != "." }.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if root == "features" {
                    guard section == "features" else { throw unsupported }
                    features = index
                }
                if root == "hooks" {
                    guard !rootFlag, line.hasPrefix("[\(section)]") else { throw unsupported }
                    guard section == "hooks" || section == "hooks.state" ||
                            (section.hasPrefix("hooks.state.\"") && section.hasSuffix("\"") &&
                             section.filter({ $0 == "\"" }).count == 2) else { throw unsupported }
                }
                continue
            }
            guard let split = line.firstIndex(of: "=") else { throw unsupported }
            let key = line[..<split].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: split)...].trimmingCharacters(in: .whitespaces)
            guard key.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
                  keys.insert(key).inserted, !value.isEmpty else { throw unsupported }
            if section.isEmpty && key == "features" { throw unsupported }
            if (section.isEmpty || section == "features") && key == "hooks" {
                guard flag == nil, let enabled = Bool(value) else { throw unsupported }
                if installing && !enabled { throw HookInstaller.InstallError.userDisabledCodexHooks }
                rootFlag = section.isEmpty
                flag = enabled
            }
            if section.hasPrefix("hooks.state.\""), key != "trusted_hash" { throw unsupported }
            if section == "hooks", key == "state" { throw unsupported }
            if section == "hooks.state" { throw unsupported }
            guard value == "true" || value == "false" || Double(value) != nil ||
                    (value.hasPrefix("\"") && value.hasSuffix("\"")) ||
                    (value.hasPrefix("'") && value.hasSuffix("'")) ||
                    (value.hasPrefix("[") && value.hasSuffix("]")) ||
                    (value.hasPrefix("{") && value.hasSuffix("}")) else { throw unsupported }
        }
        guard installing, flag == nil else { return data }
        if let features {
            lines.insert("hooks = true", at: features + 1)
        } else {
            if lines.last == "" { lines.removeLast() }
            lines += ["[features]", "hooks = true", ""]
        }
        return Data(lines.joined(separator: newline).utf8)
    }

    private static func statement(_ line: String) throws -> String {
        var quote: Character?
        var escaped = false
        var closing: [Character] = []
        for (index, character) in line.enumerated() {
            if escaped { escaped = false; continue }
            if let current = quote {
                if character == "\\" && current == "\"" { escaped = true }
                else if current == character { quote = nil }
                continue
            }
            switch character {
            case "#":
                guard closing.isEmpty else { throw HookInstaller.InstallError.unsupportedConfiguration }
                return String(line.prefix(index)).trimmingCharacters(in: .whitespaces)
            case "'", "\"": quote = character
            case "[": closing.append("]")
            case "{": closing.append("}")
            case "]", "}":
                guard closing.popLast() == character else { throw HookInstaller.InstallError.unsupportedConfiguration }
            default: break
            }
        }
        guard closing.isEmpty, quote == nil else {
            throw HookInstaller.InstallError.unsupportedConfiguration
        }
        return line.trimmingCharacters(in: .whitespaces)
    }
}
