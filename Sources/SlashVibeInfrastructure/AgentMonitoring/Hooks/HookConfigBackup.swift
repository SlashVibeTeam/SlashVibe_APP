import Foundation

/// The two copies of an agent configuration file kept next to it (design/mechanisms.md "Hook installation"):
/// `<config>.slashvibe-backup`, the file right before the latest change, overwritten each time; and
/// `<config>.slashvibe-original`, the file before SlashVibe's first change, never overwritten or removed. Codex `config.toml` is
/// the exception mechanisms.md describes.
///
/// An empty or missing file leaves no copy. A copy that cannot be written throws `HookInstaller.InstallError.backupFailed`: the
/// caller must then leave the configuration unchanged, so no configuration file is changed without its copies.
///
/// A copy takes the file's own permissions, since a configuration can hold keys the user keeps from other accounts. They are
/// set on every write: an atomic write keeps the permissions of a copy already there.
enum HookConfigBackup {
    static let suffix = ".slashvibe-backup"
    static let originalSuffix = ".slashvibe-original"

    static func write(_ contents: Data?, of path: String) throws {
        try copy(contents, of: path, to: path + suffix)
    }

    /// A directory in the original's place is not one: writing the original then fails.
    static func hasOriginal(of path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path + originalSuffix, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    /// Only for a file that `hasOriginal` finds none for: an original is never replaced.
    static func writeOriginal(_ contents: Data?, of path: String) throws {
        try copy(contents, of: path, to: path + originalSuffix)
    }

    private static func copy(_ contents: Data?, of path: String, to destination: String) throws {
        guard let contents, !contents.isEmpty else { return }
        do {
            try contents.write(to: URL(fileURLWithPath: destination), options: .atomic)
            let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            let permissions = try? FileManager.default.attributesOfItem(atPath: file)[.posixPermissions]
            try FileManager.default.setAttributes([.posixPermissions: permissions ?? 0o600], ofItemAtPath: destination)
        } catch {
            throw HookInstaller.InstallError.backupFailed(path: path, reason: HookInstaller.InstallError.reason(of: error))
        }
    }
}
