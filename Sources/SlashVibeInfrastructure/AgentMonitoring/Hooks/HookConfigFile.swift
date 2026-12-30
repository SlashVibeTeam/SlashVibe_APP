import Darwin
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
    /// The file whose bytes were inspected also supplies the access rules, even when it is an older backup.
    struct CopySource {
        let url: URL
        let data: Data
    }

    /// The path the agent reads. Errors and copies are named after it.
    let path: String
    /// What is read and written: the end of the link chain for a linked configuration.
    let url: URL
    let original: Data?
    var contents: Data?
    var current: CopySource? { original.map { CopySource(url: url, data: $0) } }
    var userOriginal: CopySource?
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

    /// A link to the rolling backup would lose the original on the very next write. An occupied slot that is not a
    /// regular file fails the exclusive rename below.
    var hasOriginal: Bool {
        var info = stat()
        let copy = URL(fileURLWithPath: path).appendingPathExtension(Self.originalSuffix)
        return lstat(copy.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// The rolling backup already there; nil = there is none. One that cannot be read may be the only copy of the user's file,
    /// so it fails like a copy that cannot be written.
    func previousBackup() throws -> CopySource? {
        do {
            return try Self.read(backupURL, of: path).map { CopySource(url: backupURL, data: $0) }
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
            let destination = URL(fileURLWithPath: file.path).appendingPathExtension(originalSuffix)
            try file.copy(file.userOriginal, to: destination, replacing: false)
        }
        let changes = files.filter { $0.contents != $0.original }
        for file in changes {
            try file.check(file.original)
            try file.copy(file.current, to: file.backupURL, replacing: true)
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

    /// A parent directory may grant access through inherited ACLs even for mode 0600. Isolate the copy before any
    /// content is written, then publish it in one rename. Another writer's original always wins.
    private func copy(_ source: CopySource?, to destination: URL, replacing: Bool) throws {
        guard let source else { return }
        do {
            let directory = destination.deletingLastPathComponent()
                .appendingPathComponent(".slashvibe-\(UUID().uuidString)", isDirectory: true)
            guard mkdir(directory.path, 0o700) == 0 else { throw Self.fileError() }
            defer {
                do { try FileManager.default.removeItem(at: directory) }
                catch { SlashVibeLog.log("Could not remove the private hook copy directory", category: .agent, level: .warning) }
            }
            guard let empty = acl_init(0) else { throw Self.fileError() }
            defer { acl_free(UnsafeMutableRawPointer(empty)) }
            guard acl_set_file(directory.path, ACL_TYPE_EXTENDED, empty) == 0 else { throw Self.fileError() }
            let staged = directory.appendingPathComponent("copy")
            try Self.stage(source, at: staged)
            if replacing, let previous = userOriginal, previous.url == backupURL {
                guard try previousBackup()?.data == previous.data else { throw HookInstaller.InstallError.concurrentEdit }
            }
            let flags = replacing ? 0 : UInt32(RENAME_EXCL)
            guard renamex_np(staged.path, destination.path, flags) == 0 else { throw Self.fileError() }
        } catch let error as HookInstaller.InstallError {
            throw error
        } catch {
            throw HookInstaller.InstallError.backupFailed(path: path, reason: HookInstaller.InstallError.reason(of: error))
        }
    }

    private static func stage(_ source: CopySource, at staged: URL) throws {
        let input = Darwin.open(source.url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw fileError() }
        defer { Darwin.close(input) }
        // Use the source security descriptor intact, including entries inherited at its original location.
        guard let security = filesec_init() else { throw fileError() }
        defer { filesec_free(security) }
        var before = stat()
        guard fstatx_np(input, &before, security) == 0 else { throw fileError() }
        guard before.st_mode & S_IFMT == S_IFREG else { throw HookInstaller.InstallError.concurrentEdit }

        let output = Darwin.open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(0o600))
        guard output >= 0 else { throw fileError() }
        defer { Darwin.close(output) }
        // Establish the source's access rules on the empty file before copying the first byte.
        var copied = stat()
        guard fchmodx_np(output, security) == 0, fstat(output, &copied) == 0 else { throw fileError() }
        guard copied.st_mode == before.st_mode, copied.st_uid == before.st_uid, copied.st_gid == before.st_gid else {
            throw POSIXError(.EPERM)
        }
        guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else { throw fileError() }
        var after = stat()
        guard try Data(contentsOf: staged) == source.data,
              lstat(source.url.path, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw HookInstaller.InstallError.concurrentEdit
        }
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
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
