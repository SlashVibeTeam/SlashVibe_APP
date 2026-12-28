import Foundation

/// The one way SlashVibe changes an agent's configuration file (design/mechanisms.md "Hook installation").
///
/// Prepare every change before touching user files. Each write has an undo image,
/// but an intervening edit always wins over an automatic restore.
///
/// Two copies are kept next to a file: `<config>.slashvibe-backup`, the file right before the latest change, overwritten
/// each time; and `<config>.slashvibe-original`, the file before SlashVibe's first change, taken from `userOriginal` and never
/// replaced. A copy takes the file's own permissions, since a configuration can hold keys the user keeps from other accounts.
/// A change whose copy cannot be written is not made.
struct HookConfigFile {
    /// The path the agent reads. Errors and copies are named after it.
    let path: String
    /// What is read and written: the end of the link chain for a linked configuration.
    let url: URL
    let original: Data?
    var contents: Data?
    /// The user's own file, set by the caller to be kept if there is no original yet.
    var userOriginal: Data?
    private let backupURL: URL

    private static let backupSuffix = "slashvibe-backup"
    private static let originalSuffix = "slashvibe-original"

    /// `backupDirectory` is for a generated plugin script, which is backed up there and must not be a link. A configuration
    /// the user linked elsewhere, as dotfiles managers do, is changed at the link's target and stays a link.
    init(_ path: String, backupDirectory: URL? = nil) throws {
        self.path = path
        let configured = URL(fileURLWithPath: path)
        url = try backupDirectory == nil ? Self.linkedFile(of: configured) : configured
        let backup = backupDirectory?.appendingPathComponent(configured.lastPathComponent) ?? configured
        backupURL = backup.appendingPathExtension(Self.backupSuffix)
        original = try Self.read(url, of: path)
        contents = original
    }

    /// A directory in the original's place is not one: writing the original then fails.
    var hasOriginal: Bool {
        var isDirectory: ObjCBool = false
        let copy = URL(fileURLWithPath: path).appendingPathExtension(Self.originalSuffix)
        return FileManager.default.fileExists(atPath: copy.path, isDirectory: &isDirectory) && !isDirectory.boolValue
    }

    /// The rolling backup already there; nil = there is none. One that cannot be read may be the only copy of the user's file,
    /// so it fails like a copy that cannot be written.
    func previousBackup() throws -> Data? {
        do {
            return try Self.read(backupURL, of: path)
        } catch HookInstaller.InstallError.configUnreadable(_, let reason) {
            throw HookInstaller.InstallError.backupFailed(path: path, reason: reason)
        } catch {
            throw HookInstaller.InstallError.backupFailed(path: path, reason: "\(error)")
        }
    }

    @discardableResult
    static func apply(_ files: [Self], using manager: FileManager, finish: () throws -> Void = {}) throws -> [Self] {
        // Originals first: a backup below may overwrite the only copy of the user's file.
        for file in files where !file.hasOriginal {
            try file.copy(file.userOriginal, to: URL(fileURLWithPath: file.path).appendingPathExtension(originalSuffix))
        }
        let changes = files.filter { $0.contents != $0.original }
        for file in changes {
            try file.check(file.original)
            try file.copy(file.original, to: file.backupURL)
        }
        var written: [Self] = []
        do {
            for file in files {
                try file.check(file.original)
                guard file.original != file.contents else { continue }
                try file.write(file.contents, using: manager)
                written.append(file)
            }
            try finish()
            return written
        } catch {
            try restore(written, using: manager)
            throw error
        }
    }

    static func restore(_ written: [Self], using manager: FileManager) throws {
        var recoveryFailed = false
        for file in written.reversed() {
            do {
                try file.check(file.contents)
                try file.write(file.original, using: manager)
            } catch {
                SlashVibeLog.log("Hook recovery requires manual review of .slashvibe-backup", category: .agent, level: .error)
                recoveryFailed = true
            }
        }
        if recoveryFailed { throw HookInstaller.InstallError.restoreFailed }
    }

    /// nil = there is no file. What is not a regular file is not changed, and a file that cannot be read is never taken as absent.
    private static func read(_ url: URL, of path: String) throws -> Data? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw HookInstaller.InstallError.unsupportedConfiguration
            }
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile { return nil }
        catch CocoaError.fileNoSuchFile { return nil }
        catch let error as HookInstaller.InstallError { throw error }
        catch {
            throw HookInstaller.InstallError.configUnreadable(path: path, reason: HookInstaller.InstallError.reason(of: error))
        }
    }

    /// The end of a chain of links, also when no file is there yet: removing the last SlashVibe hook can remove the linked file,
    /// and `resolvingSymlinksInPath` returns the link itself when its target is missing. A relative target starts at the real
    /// directory of its link: under a linked `~/.claude`, `..` leads out of the directory it is linked to, not out of the home
    /// directory.
    private static func linkedFile(of url: URL) throws -> URL {
        var file = url
        // The system's own limit on a chain of links (MAXSYMLINKS).
        for _ in 0..<32 {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: file.path) else { return file }
            file = URL(fileURLWithPath: target, relativeTo: file.deletingLastPathComponent().resolvingSymlinksInPath()).absoluteURL
        }
        throw HookInstaller.InstallError.configUnreadable(path: url.path, reason: HookInstaller.InstallError.reason(of: POSIXError(.ELOOP)))
    }

    /// The permissions are set on every write: an atomic write keeps those of a copy already there.
    private func copy(_ data: Data?, to destination: URL) throws {
        guard let data else { return }
        do {
            try data.write(to: destination, options: .atomic)
            let permissions = try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
            try FileManager.default.setAttributes([.posixPermissions: permissions ?? 0o600], ofItemAtPath: destination.path)
        } catch {
            throw HookInstaller.InstallError.backupFailed(path: path, reason: HookInstaller.InstallError.reason(of: error))
        }
    }

    private func check(_ expected: Data?) throws {
        guard try Self.read(url, of: path) == expected else { throw HookInstaller.InstallError.concurrentEdit }
    }

    private func write(_ data: Data?, using manager: FileManager) throws {
        do {
            if let data { try data.write(to: url, options: .atomic) }
            else { try manager.removeItem(atPath: url.path) }
        } catch {
            throw HookInstaller.InstallError.configUnwritable(path: path, reason: HookInstaller.InstallError.reason(of: error))
        }
    }
}
