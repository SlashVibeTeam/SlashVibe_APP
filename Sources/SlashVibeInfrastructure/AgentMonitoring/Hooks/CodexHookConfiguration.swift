import Foundation

/// Adds the hooks flag to a user's `config.toml` without changing any other byte. Only what can affect that line is
/// checked: statement boundaries, table headers, the shape of each assignment, and what sits under `features` and
/// `hooks`. Ambiguity there, or a boundary that cannot be determined, is refused. So is a trust table in `managedKeys`
/// that disables its hook: Codex would skip the handler while the app reads as connected.
enum CodexHookConfiguration {
    private static let unsupported = HookInstaller.InstallError.unsupportedConfiguration

    static func prepare(_ data: Data, installing: Bool, managedKeys: Set<String> = []) throws -> Data {
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else { throw unsupported }
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        let scan = CodexConfigScanner.scan(text)
        guard scan.isComplete, text.components(separatedBy: newline).allSatisfy({ line in
            !line.utf8.contains { $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: "\n") }
        }) else { throw unsupported }

        /// A top-level line and the lines of the multi-line value it opens.
        var statements: [(firstLine: Range<String.Index>, codeEnd: String.Index)] = []
        for line in scan.lines {
            guard !line.hasOpenString else { throw unsupported }
            if line.isTopLevel {
                statements.append((line.range, line.codeEnd))
            } else {
                statements[statements.count - 1].codeEnd = line.codeEnd
            }
        }

        var table: [String] = []
        var tables = Set<[String]>()
        var arrayTables = Set<[String]>()
        var keys = Set<[String]>()
        var flag: Bool?
        var isRootFlag = false
        var featuresHeader: Range<String.Index>?
        for statement in statements {
            let code = text[statement.firstLine.lowerBound..<statement.codeEnd].trimmingCharacters(in: .whitespaces)
            if code.isEmpty { continue }
            if code.utf8.first == UInt8(ascii: "[") {
                let isArray = code.utf8.starts(with: "[[".utf8)
                let brackets = isArray ? 2 : 1
                let (path, rest) = try keyPath(Substring(code.utf8.dropFirst(brackets)))
                guard rest.utf8.elementsEqual(String(repeating: "]", count: brackets).utf8) else { throw unsupported }
                table = path
                keys.removeAll()
                if isArray {
                    guard !tables.contains(path) else { throw unsupported }
                    arrayTables.insert(path)
                    // Each element of an array may hold the same tables again.
                    tables = tables.filter { $0.count <= path.count || !$0.starts(with: path) }
                } else {
                    guard !arrayTables.contains(path), tables.insert(path).inserted else { throw unsupported }
                }
                if path[0] == "features" {
                    guard !(isArray && path.count == 1), path.dropFirst().first != "hooks" else { throw unsupported }
                    if path.count == 1 { featuresHeader = statement.firstLine }
                }
                if path[0] == "hooks" {
                    // The trust writer finds a hook's table by this exact text.
                    let isHookState = path.count == 3 && path[1] == "state" && code == "[hooks.state.\"\(path[2])\"]"
                    guard !isArray, !isRootFlag,
                          path == ["hooks"] || path == ["hooks", "state"] || isHookState else { throw unsupported }
                }
                continue
            }
            let (key, rest) = try keyPath(Substring(code))
            guard rest.utf8.first == UInt8(ascii: "=") else { throw unsupported }
            let value = String(Substring(rest.utf8.dropFirst())).trimmingCharacters(in: .whitespaces)
            guard keys.insert(key).inserted, isValue(value) else { throw unsupported }
            if table.isEmpty && key[0] == "features" { throw unsupported }
            if (table.isEmpty || table == ["features"]) && key[0] == "hooks" {
                guard key.count == 1, flag == nil, let enabled = Bool(value) else { throw unsupported }
                if installing && !enabled { throw HookInstaller.InstallError.userDisabledCodexHooks }
                flag = enabled
                isRootFlag = table.isEmpty
            }
            if table == ["hooks"] && key[0] == "state" { throw unsupported }
            if table == ["hooks", "state"] { throw unsupported }
            if table.first == "hooks" && table.count == 3 {
                guard key.count == 1, CodexHookTrustWriter.hookStateKeys.contains(key[0]),
                      !(managedKeys.contains(table[2]) && key[0] == "enabled" && value == "false")
                else { throw unsupported }
            }
        }
        guard installing, flag == nil else { return data }

        let addition: String
        let position: String.Index
        if let featuresHeader {
            let hasEnding = text[featuresHeader].utf8.last == UInt8(ascii: "\n")
            addition = hasEnding ? "hooks = true" + newline : newline + "hooks = true"
            position = featuresHeader.upperBound
        } else {
            let lacksEnding = !text.isEmpty && text.utf8.last != UInt8(ascii: "\n")
            addition = (lacksEnding ? newline : "") + "[features]" + newline + "hooks = true" + newline
            position = text.endIndex
        }
        // Inserted into the original bytes: decoding drops a byte order mark.
        var output = data
        let decodedStart = data.count - text.utf8.count
        output.insert(contentsOf: addition.utf8,
                      at: data.startIndex + decodedStart + text.utf8.distance(from: text.startIndex, to: position))
        return output
    }

    /// The dotted key at the start of `text`, unquoted, and what follows it.
    private static func keyPath(_ text: Substring) throws -> (path: [String], rest: Substring) {
        var path: [String] = []
        var rest = text
        repeat {
            if !path.isEmpty { rest = Substring(rest.utf8.dropFirst()) }
            rest = rest.drop { $0 == " " || $0 == "\t" }
            guard let match = rest.range(of: #"^(?:[A-Za-z0-9_-]+|"(?:[^"\\]|\\.)*"|'[^']*')"#,
                                         options: .regularExpression) else { throw unsupported }
            let token = rest[match]
            switch token.utf8.first {
            case UInt8(ascii: "'"):
                path.append(String(Substring(token.utf8.dropFirst().dropLast())))
            case UInt8(ascii: "\""):
                guard let name = try? JSONDecoder().decode(String.self, from: Data(token.utf8))
                else { throw unsupported }
                path.append(name)
            default:
                path.append(String(token))
            }
            rest = rest[match.upperBound...].drop { $0 == " " || $0 == "\t" }
        } while rest.utf8.first == UInt8(ascii: ".")
        return (path, rest)
    }

    /// A string, array or inline table by its two ends; otherwise a boolean, number, date or time.
    private static func isValue(_ value: String) -> Bool {
        let bytes = value.utf8
        if bytes.count > 1, ["\"\"", "''", "[]", "{}"].contains(where: {
            bytes.first == $0.utf8.first && bytes.last == $0.utf8.last
        }) { return true }
        let integer = #"0x[0-9A-Fa-f_]+|0o[0-7_]+|0b[01_]+"#
        let decimal = #"[+-]?(?:inf|nan|\d[\d_]*(?:\.\d[\d_]*)?(?:[eE][+-]?\d[\d_]*)?)"#
        let time = #"\d\d:\d\d(?::\d\d(?:\.\d+)?)?"#
        let date = #"\d{4}-\d\d-\d\d(?:[Tt ]"# + time + #"(?:[Zz]|[+-]\d\d:\d\d)?)?"#
        return value.range(of: "^(?:true|false|\(integer)|\(decimal)|\(date)|\(time))$",
                           options: .regularExpression) != nil
    }
}
