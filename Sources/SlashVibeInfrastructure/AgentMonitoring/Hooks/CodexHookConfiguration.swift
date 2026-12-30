import Foundation

/// Adds the hooks flag to a user's `config.toml` without changing any other byte. Only what can affect that line is
/// checked: statement boundaries, table headers, the shape of each assignment, and what sits under `features` and
/// `hooks`. Ambiguity there, or a boundary that cannot be determined, is refused. So is a trust table in `managedKeys`
/// that disables its hook: Codex would skip the handler while the app reads as connected.
enum CodexHookConfiguration {
    private static let unsupported = HookInstaller.InstallError.unsupportedConfiguration

    static func prepare(_ data: Data, installing: Bool, managedKeys: Set<String> = []) throws -> Data {
        guard let decoded = CodexConfigScanner.decode(data), !decoded.text.contains("\0") else { throw unsupported }
        let text = decoded.text
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        let (statements, isComplete) = CodexConfigScanner.statements(text)
        guard isComplete, text.components(separatedBy: newline).allSatisfy({ line in
            !line.utf8.contains { $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: "\n") }
        }) else { throw unsupported }

        var table: [String] = []
        // By their bytes: TOML tells apart names that `String` equality, comparing normalized forms, would merge.
        var tables = Set<[[UInt8]]>()
        var arrayTables = Set<[[UInt8]]>()
        var keys = Set<[[UInt8]]>()
        var flag: Bool?
        var isRootFlag = false
        var featuresHeader: Range<String.Index>?
        for statement in statements {
            switch statement.content {
            case .blank, .comment:
                continue
            case .unreadable:
                throw unsupported
            case let .table(path, isArray):
                table = path
                keys.removeAll()
                let name = path.map { Array($0.utf8) }
                if isArray {
                    guard !tables.contains(name) else { throw unsupported }
                    arrayTables.insert(name)
                    // Each element of an array may hold the same tables again.
                    tables = tables.filter { $0.count <= name.count || !$0.starts(with: name) }
                } else {
                    guard !arrayTables.contains(name), tables.insert(name).inserted else { throw unsupported }
                }
                if path[0] == "features" {
                    guard !(isArray && path.count == 1), path.dropFirst().first != "hooks" else { throw unsupported }
                    if path.count == 1 { featuresHeader = statement.range }
                }
                if path[0] == "hooks" {
                    let isHookState = path.count == 3 && path[1] == "state"
                    guard !isArray, !isRootFlag,
                          path == ["hooks"] || path == ["hooks", "state"] || isHookState else { throw unsupported }
                }
            case let .setting(key, valueRange, isScalar):
                let value = String(text[valueRange])
                guard keys.insert(key.map { Array($0.utf8) }).inserted, isValue(value) else { throw unsupported }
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
                    guard key.count == 1, CodexHookTrustWriter.hookStateKeys.contains(key[0]), isScalar,
                          !(managedKeys.contains(table[2]) && key[0] == "enabled" && value == "false")
                    else { throw unsupported }
                }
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
        var output = text
        output.insert(contentsOf: addition, at: position)
        return decoded.byteOrderMark + Data(output.utf8)
    }

    /// A state belongs to a handler, even when removing a preceding hook changes both array indices.
    /// Rename headers together, from the original positions. An occupied destination must itself be moving.
    static func movingHandlerState(
        _ moves: [HookConfigMutation.Move], hooksPath: String, in data: Data
    ) throws -> Data {
        guard !moves.isEmpty else { return data }
        var destinations: [String: String] = [:]
        for move in moves {
            guard let label = CodexHookTrustWriter.eventKeyLabel(move.event) else { throw unsupported }
            let prefix = "\(hooksPath):\(label):"
            destinations[prefix + "\(move.oldGroup):\(move.oldHandler)"] = prefix + "\(move.newGroup):\(move.newHandler)"
        }
        let affected = Set(destinations.keys).union(destinations.values)
        guard let decoded = CodexConfigScanner.decode(data) else { throw unsupported }
        let text = decoded.text
        let (statements, complete) = CodexConfigScanner.statements(text)
        guard complete else { throw unsupported }

        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let state = ["hooks", "state"]
        var table: [String] = []
        var seen = Set<String>()
        var output = ""
        var start = text.startIndex
        for statement in statements {
            switch statement.content {
            case let .table(path, isArray):
                table = path
                guard path.starts(with: state), path.count >= 3, affected.contains(path[2]) else { continue }
                guard path.count == 3, !isArray, let destination = destinations[path[2]], seen.insert(path[2]).inserted,
                      let key = CodexConfigScanner.lastTableKey(in: text[statement.range]) else { throw unsupported }
                output.append(contentsOf: text[start..<key.lowerBound])
                output += String(decoding: try encoder.encode(destination), as: UTF8.self)
                start = key.upperBound
            case let .setting(key, value, _):
                // Inline or dotted state has no standalone header to move.
                let path = table + key
                if (path == ["hooks"] && text[value].hasPrefix("{")) || path == state ||
                    (table.count < 3 && path.starts(with: state) && path.count > 2 && affected.contains(path[2])) {
                    throw unsupported
                }
            case .unreadable(startsWithBracket: true):
                throw unsupported
            case .blank, .comment, .unreadable:
                continue
            }
        }
        output.append(contentsOf: text[start...])
        return decoded.byteOrderMark + Data(output.utf8)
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
