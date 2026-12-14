import CryptoKit
import Darwin
import Foundation

final class POSIXCDCPortOwnershipLease: @unchecked Sendable {
    private static let activeLeases = POSIXCDCPortOwnershipRegistry()

    let portPath: String
    let lockFileURL: URL

    private let lock = NSLock()
    private var descriptor: Int32
    private var borrowerCount = 0
    private var releasePending = false

    private init(portPath: String, lockFileURL: URL, descriptor: Int32) {
        self.portPath = portPath
        self.lockFileURL = lockFileURL
        self.descriptor = descriptor
    }

    static func acquire(
        portPath: String,
        lockDirectory: URL = FileManager.default.temporaryDirectory
    ) throws -> POSIXCDCPortOwnershipLease {
        let canonicalPath = URL(fileURLWithPath: portPath).resolvingSymlinksInPath().path
        let lockFileURL = lockDirectory
            .appendingPathComponent(lockFileName(forCanonicalPath: canonicalPath))
        let lockPath = lockFileURL.path

        let reserved = activeLeases.reserve(lockPath)
        guard reserved else {
            throw POSIXCDCConnectionError.advisoryLockFailed(canonicalPath, EBUSY)
        }

        do {
            try FileManager.default.createDirectory(
                at: lockDirectory,
                withIntermediateDirectories: true
            )
            let descriptor = Darwin.open(
                lockPath,
                O_RDWR | O_CREAT | O_CLOEXEC,
                S_IRUSR | S_IWUSR
            )
            guard descriptor >= 0 else {
                throw POSIXCDCConnectionError.advisoryLockFailed(canonicalPath, errno)
            }
            do {
                guard Darwin.fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else {
                    throw POSIXCDCConnectionError.advisoryLockFailed(canonicalPath, errno)
                }
                var exclusiveLock = flock()
                exclusiveLock.l_type = Int16(F_WRLCK)
                exclusiveLock.l_whence = Int16(SEEK_SET)
                guard Darwin.fcntl(descriptor, F_SETLK, &exclusiveLock) == 0 else {
                    throw POSIXCDCConnectionError.advisoryLockFailed(canonicalPath, errno)
                }
                writeOwnerMetadata(
                    descriptor: descriptor,
                    portPath: canonicalPath
                )
                return POSIXCDCPortOwnershipLease(
                    portPath: canonicalPath,
                    lockFileURL: lockFileURL,
                    descriptor: descriptor
                )
            } catch {
                Darwin.close(descriptor)
                throw error
            }
        } catch {
            activeLeases.release(lockPath)
            throw error
        }
    }

    func release() {
        let descriptor = lock.withLock { () -> Int32 in
            releasePending = true
            return takeDescriptorIfReleasableLocked()
        }
        releaseDescriptor(descriptor)
    }

    func beginBorrowing() throws {
        try lock.withLock {
            guard descriptor >= 0, !releasePending else {
                throw POSIXCDCConnectionError.advisoryLockFailed(portPath, EBUSY)
            }
            borrowerCount += 1
        }
    }

    func endBorrowing() {
        let descriptor = lock.withLock { () -> Int32 in
            precondition(borrowerCount > 0, "CDC ownership lease borrower underflow.")
            borrowerCount -= 1
            return takeDescriptorIfReleasableLocked()
        }
        releaseDescriptor(descriptor)
    }

    private func takeDescriptorIfReleasableLocked() -> Int32 {
        guard releasePending, borrowerCount == 0 else { return -1 }
        let current = descriptor
        descriptor = -1
        return current
    }

    private func releaseDescriptor(_ descriptor: Int32) {
        guard descriptor >= 0 else { return }
        _ = Darwin.ftruncate(descriptor, 0)
        _ = Darwin.fsync(descriptor)
        var unlocked = flock()
        unlocked.l_type = Int16(F_UNLCK)
        unlocked.l_whence = Int16(SEEK_SET)
        _ = Darwin.fcntl(descriptor, F_SETLK, &unlocked)
        Darwin.close(descriptor)
        Self.activeLeases.release(lockFileURL.path)
    }

    deinit {
        release()
    }

    static func lockFileName(forCanonicalPath canonicalPath: String) -> String {
        let readableName = URL(fileURLWithPath: canonicalPath).lastPathComponent.prefix(80)
        let digest = SHA256.hash(data: Data(canonicalPath.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "slashvibe-screen-cdc-\(readableName)-\(digest).lock"
    }

    func matches(portPath: String) -> Bool {
        self.portPath == URL(fileURLWithPath: portPath).resolvingSymlinksInPath().path
    }

    private static func writeOwnerMetadata(descriptor: Int32, portPath: String) {
        let metadata: [String: Any] = [
            "pid": Int(getpid()),
            "user": NSUserName(),
            "port": portPath,
            "owner": "mac-host",
            "acquired_at": ISO8601DateFormatter().string(from: Date()),
        ]
        guard var data = try? JSONSerialization.data(withJSONObject: metadata) else { return }
        data.append(0x0A)
        _ = Darwin.ftruncate(descriptor, 0)
        _ = data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return 0 }
            return Darwin.write(descriptor, baseAddress, buffer.count)
        }
        _ = Darwin.fsync(descriptor)
    }
}

private final class POSIXCDCPortOwnershipRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: Set<String> = []

    func reserve(_ path: String) -> Bool {
        lock.withLock { paths.insert(path).inserted }
    }

    func release(_ path: String) {
        _ = lock.withLock { paths.remove(path) }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
