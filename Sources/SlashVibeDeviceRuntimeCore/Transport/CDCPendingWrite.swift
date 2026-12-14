import Foundation

/// The cancel flag is protected by its own lock; other mutable state is read and written only on the write queue.
final class CDCPendingWrite: @unchecked Sendable {
    let data: Data
    let generation: UInt64
    var deadline: ContinuousClock.Instant?
    var lastAttemptAt: UInt64?
    var schedulingGraceUsed = false
    var servicedNanoseconds: UInt64 = 0
    let startedAt: UInt64
    let validation: @Sendable () -> Bool
    /// Called only on the write queue; the caller must finish the assignment before dispatching the job onto the write queue.
    var completion: @Sendable (Result<Void, Error>) -> Void = { _ in }
    var offset = 0
    var syscallNanoseconds: UInt64 = 0
    var sleepNanoseconds: UInt64 = 0
    var eagainCount = 0

    private let cancelLock = NSLock()
    private var cancelFlag = false

    /// The cancellation flag is read and written across threads: onCancel sets it on the caller's thread, and the write loop reads it on the write queue.
    var isCancelled: Bool { cancelLock.withLock { cancelFlag } }

    func cancel() { cancelLock.withLock { cancelFlag = true } }

    init(
        data: Data,
        generation: UInt64,
        startedAt: UInt64,
        validation: @escaping @Sendable () -> Bool
    ) {
        self.data = data
        self.generation = generation
        self.startedAt = startedAt
        self.validation = validation
    }
}

private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
