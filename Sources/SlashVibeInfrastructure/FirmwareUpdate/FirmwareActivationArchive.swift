import Darwin
import Foundation

/// Ends a record, on the user's request or because the device can never answer for it: the original is archived as is,
/// not written as "upgrade succeeded", and the device is not operated.
enum FirmwareActivationArchive {
    static func move(_ source: URL, imageVersion: String? = nil, reasons: [String] = []) throws {
        guard FileManager.default.fileExists(atPath: source.path) else { return }
        let directory = source.deletingLastPathComponent().appendingPathComponent("Archived", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let destination = directory.appendingPathComponent("record-\(UUID().uuidString)-\(source.lastPathComponent)")
        // Atomic move within the same file system; a corrupted JSON is also kept as is, to avoid a parse failure causing a permanent lock.
        guard rename(source.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // A resolved journal is archived through here too, so the line states what archiving proves, not what was known.
        let image = imageVersion.map { " for image \($0)" } ?? ""
        let why = reasons.isEmpty ? "" : " The App archived it by itself: \(reasons.joined(separator: "; "))."
        SlashVibeLog.log(
            "Archived firmware update record \(source.lastPathComponent)\(image) as \(destination.lastPathComponent); archiving does not confirm its result.\(why)",
            category: .update, level: .warning)
        for url in [directory, source.deletingLastPathComponent()] {
            let fd = open(url.path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }
}
