import Foundation

/// Prepare every change before touching user files. Each write has an undo image,
/// but an intervening edit always wins over an automatic restore.
struct HookConfigFile {
    let url: URL
    let original: Data?
    var contents: Data?
    private let backupURL: URL

    init(_ path: String, backupDirectory: URL? = nil) throws {
        url = URL(fileURLWithPath: path)
        let backup = backupDirectory?.appendingPathComponent(url.lastPathComponent) ?? url
        backupURL = backup.appendingPathExtension("slashvibe-backup")
        original = try Self.read(url)
        contents = original
    }

    private static func read(_ url: URL) throws -> Data? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw HookInstaller.InstallError.unsupportedConfiguration
            }
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile { return nil }
        catch CocoaError.fileNoSuchFile { return nil }
    }

    @discardableResult
    static func apply(_ files: [Self], using manager: FileManager, finish: () throws -> Void = {}) throws -> [Self] {
        let changes = files.filter { $0.contents != $0.original }
        for file in changes {
            try file.check(file.original)
            try file.original?.write(to: file.backupURL, options: .atomic)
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

    private func check(_ expected: Data?) throws {
        guard try Self.read(url) == expected else { throw HookInstaller.InstallError.concurrentEdit }
    }

    private func write(_ data: Data?, using manager: FileManager) throws {
        if let data { try data.write(to: url, options: .atomic) }
        else { try manager.removeItem(atPath: url.path) }
    }
}
