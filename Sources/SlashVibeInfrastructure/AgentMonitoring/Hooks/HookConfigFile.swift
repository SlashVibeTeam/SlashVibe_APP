import Foundation

/// The one way SlashVibe writes an agent's configuration file (design/mechanisms.md "Hook installation").
enum HookConfigFile {
    /// A change worked out for one file, not written yet. Writing it backs the file up first.
    struct Change {
        let path: String
        let before: Data?
        let after: Data

        func write() throws {
            try HookConfigBackup.write(before, of: path)
            try HookConfigFile.write(after, to: path)
        }
    }

    /// Replaces the file, or removes it when `contents` is nil. A path that is a symbolic link, as dotfiles managers make them,
    /// changes the file it leads to and stays a link: an atomic write to the link itself puts a plain file in its place.
    /// Throws `HookInstaller.InstallError.configUnwritable` when the file cannot be changed.
    static func write(_ contents: Data?, to path: String) throws {
        do {
            let file = try linkedFile(of: URL(fileURLWithPath: path))
            guard let contents else { return try FileManager.default.removeItem(at: file) }
            try contents.write(to: file, options: .atomic)
        } catch {
            throw HookInstaller.InstallError.configUnwritable(path: path, reason: HookInstaller.InstallError.reason(of: error))
        }
    }

    /// The end of a chain of links, also when no file is there yet: removing the last SlashVibe hook can remove the linked file, and
    /// `resolvingSymlinksInPath` returns the link itself when its target is missing. A relative target starts at the real directory
    /// of its link: under a linked `~/.claude`, `..` leads out of the directory it is linked to, not out of the home directory.
    private static func linkedFile(of url: URL) throws -> URL {
        var file = url
        // The system's own limit on a chain of links (MAXSYMLINKS); a loop fails like any other unwritable file.
        for _ in 0..<32 {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: file.path) else { return file }
            file = URL(fileURLWithPath: target, relativeTo: file.deletingLastPathComponent().resolvingSymlinksInPath()).absoluteURL
        }
        throw POSIXError(.ELOOP)
    }
}
