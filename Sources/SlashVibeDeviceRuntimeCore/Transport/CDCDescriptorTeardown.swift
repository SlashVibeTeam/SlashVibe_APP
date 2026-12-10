import Foundation

/// Descriptor teardown for one open: closes the descriptor, returns the lease and ends the byte stream. Runs once and can be awaited.
final class CDCDescriptorTeardown: @unchecked Sendable {
    private let lock = NSLock()
    private var action: (() -> Void)?
    private var finished = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func arm(_ action: @escaping () -> Void) {
        lock.withLock {
            precondition(self.action == nil && !finished, "descriptor teardown armed twice")
            self.action = action
        }
    }

    func run() {
        let action = lock.withLock { () -> (() -> Void)? in
            defer { self.action = nil }
            return self.action
        }
        guard let action else { return }
        action()
        let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            finished = true
            defer { waiters.removeAll() }
            return waiters
        }
        resumed.forEach { $0.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let done = lock.withLock { () -> Bool in
                if finished { return true }
                waiters.append(continuation)
                return false
            }
            if done { continuation.resume() }
        }
    }
}
