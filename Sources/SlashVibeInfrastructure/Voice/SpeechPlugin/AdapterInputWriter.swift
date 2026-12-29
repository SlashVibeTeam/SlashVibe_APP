import Foundation

/// The lock guards admission and byte accounting. The serial queue checks authorization
/// immediately before each blocking write and owns the final close.
final class AdapterInputWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let backlogLimit: Int
    private let onFailure: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "com.slashvibe.speech-adapter.stdin")
    private let lock = NSLock()
    private var queuedBytes = 0
    private var closed = false

    init(handle: FileHandle, backlogLimit: Int, onFailure: @escaping @Sendable (String) -> Void) {
        self.handle = handle
        self.backlogLimit = backlogLimit
        self.onFailure = onFailure
    }

    /// false = the backlog exceeded the limit, and this line was not written.
    func write(size: Int, authorized: @escaping @Sendable () -> Data?) -> Bool {
        lock.lock()
        if closed {
            lock.unlock()
            return true
        }
        guard queuedBytes + size <= backlogLimit else {
            lock.unlock()
            return false
        }
        queuedBytes += size
        lock.unlock()
        queue.async { [self] in
            do {
                if let data = authorized() { try handle.write(contentsOf: data) }
            } catch {
                if !isClosed { onFailure("\(error)") }
            }
            lock.lock()
            queuedBytes -= size
            lock.unlock()
        }
        return true
    }

    /// Closes after the queued lines are written, and the adapter reads EOF.
    func close() {
        lock.lock()
        let wasClosed = closed
        closed = true
        lock.unlock()
        guard !wasClosed else { return }
        queue.async { [handle] in try? handle.close() }
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }
}
