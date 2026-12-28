import Foundation

/// The `hooks = true` feature flag in Codex's `config.toml`, which Codex needs before it runs any hook.
enum CodexHooksFeatureFlag {
    /// Idempotently ensure the TOML config file contains the hooks feature flag, and self-heal historical leftovers.
    ///
    /// The flag is a key named exactly `hooks` at top level or in the `[features]` table, or the top-level key `features.hooks`.
    /// - One that is there is kept; a second one in the same table is a duplicate TOML key, which makes the whole config fail to
    ///   parse, and is removed. `hooks = false` throws `userDisabledCodexHooks`: user config is never silently overridden.
    /// - None: it is written into the `[features]` table, or as a new table at the end of the file. A file that sets `features` by
    ///   top-level keys cannot take a second definition of the table and throws `configUnreadable`.
    /// - A `hooks = true` in `[hooks.state]` or a sub-table of it is SlashVibe's own misplaced flag and is removed. Every other
    ///   `hooks` key belongs to the user and stays.
    ///
    /// Pure: returns the file's new contents, or nil when it needs no change. `data` nil = the file does not exist; contents
    /// that are not UTF-8 text throw `configUnreadable`.
    static func applied(to data: Data?, at path: String) throws -> Data? {
        let lines: [String]
        var lineEnd = "\n"
        if let data {
            guard let content = String(data: data, encoding: .utf8) else {
                throw HookInstaller.InstallError.configUnreadable(path: path, reason: "not UTF-8 text")
            }
            // Swift reads CRLF as one character, so a split at "\n" alone would miss it.
            if content.contains("\r\n" as Character) { lineEnd = "\r\n" }
            lines = content.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }.map(String.init)
        } else {
            lines = []
        }

        var cleaned: [String] = []
        var changed = false
        /// The table the current line is in; nil before the first header.
        var table: String?
        var tablesWithFlag: Set<String> = []
        var featuresHeaderIndex: Int?
        var featuresSetAtTopLevel = false
        for line in lines {
            let statement = withoutComment(line)
            if statement.hasPrefix("[") {
                table = bareName(statement)
                if table == "features", featuresHeaderIndex == nil { featuresHeaderIndex = cleaned.count }
                cleaned.append(line)
                continue
            }
            let parts = statement.split(separator: "=", maxSplits: 1)
            let key = parts.count == 2 ? bareName(String(parts[0])) : ""
            let value = parts.count == 2 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            let flagTable: String? = switch (table, key) {
            case (nil, "hooks"): ""
            case (nil, "features.hooks"), ("features", "hooks"): "features"
            default: nil
            }
            if let flagTable {
                guard value != "false" else { throw HookInstaller.InstallError.userDisabledCodexHooks }
                guard tablesWithFlag.insert(flagTable).inserted else {
                    changed = true
                    continue
                }
            } else if table == nil, key == "features" || key.hasPrefix("features.") {
                featuresSetAtTopLevel = true
            } else if let table, table == "hooks.state" || table.hasPrefix("hooks.state."), key == "hooks", value == "true" {
                changed = true
                continue
            }
            cleaned.append(line)
        }

        if tablesWithFlag.isEmpty {
            changed = true
            if let featuresHeaderIndex {
                cleaned.insert("hooks = true", at: featuresHeaderIndex + 1)
            } else if featuresSetAtTopLevel {
                throw HookInstaller.InstallError.configUnreadable(path: path, reason: "features is set by top-level keys, not a [features] table")
            } else {
                while cleaned.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
                    cleaned.removeLast()
                }
                cleaned += ["", "[features]", "hooks = true"]
            }
        }

        guard changed else { return nil }
        return Data((cleaned.joined(separator: lineEnd) + lineEnd).utf8)
    }

    /// Whether the user wrote `hooks = false`. A file that is missing or cannot be edited does not say so.
    static func isTurnedOff(in data: Data?) -> Bool {
        do {
            _ = try applied(to: data, at: "")
            return false
        } catch {
            return error as? HookInstaller.InstallError == .userDisabledCodexHooks
        }
    }

    /// The line without its trailing comment: a `#` inside a quoted key or value does not start one.
    private static func withoutComment(_ line: String) -> String {
        var quote: Character?
        for index in line.indices {
            let character = line[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "#" {
                return line[..<index].trimmingCharacters(in: .whitespaces)
            }
        }
        return line.trimmingCharacters(in: .whitespaces)
    }

    /// A table header or a key without its brackets, spaces and quotes.
    private static func bareName(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet(charactersIn: "[] \t\"'"))
    }
}
