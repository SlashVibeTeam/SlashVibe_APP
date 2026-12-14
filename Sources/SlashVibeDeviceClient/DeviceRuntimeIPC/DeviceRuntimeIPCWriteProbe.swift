import Foundation

/// Concurrent-write probe on the same connection. The host send side has several independent write paths (requests and receipts each take one),
/// and after being serialized via `writeQueue` only one write should ever be in flight on the same fd. Here we only record "how many
/// writes are on the same fd right now" without changing behavior: a concurrency >1 means serialization failed, and the peer's subsequent frame decode failure
/// means the byte stream was corrupted; only write timeouts mean the peer's read side stalled.
final class DeviceRuntimeIPCWriteProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = 0
    private var maximum = 0

    /// Returns the number of concurrent writes after entering (including itself).
    func begin() -> Int {
        lock.lock()
        defer { lock.unlock() }
        inFlight += 1
        maximum = max(maximum, inFlight)
        return inFlight
    }

    func end() {
        lock.lock()
        inFlight = max(0, inFlight - 1)
        lock.unlock()
    }

    /// Peak concurrent writes observed in this session; logged along with the disconnect reason when the session ends.
    var maximumInFlight: Int {
        lock.lock()
        defer { lock.unlock() }
        return maximum
    }
}
