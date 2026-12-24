import Foundation

/// A single period of permission for one provider. Resumption always uses a new instance.
/// The lock serializes revocation with the synchronous commit of a finished reduction. No I/O or suspension belongs inside it.
public final class AgentMonitoringActivation: @unchecked Sendable {
    /// A relay accepted before this activation remains outside its consent, even when its frame arrives later.
    public let beganAt = ContinuousClock.now
    private let lock = NSLock()
    private var valid = true

    public init() {}

    public var isValid: Bool { lock.withLock { valid } }

    public func invalidate() {
        lock.withLock { valid = false }
    }

    public func commitIfValid(_ commit: () -> Void) -> Bool {
        lock.withLock {
            guard valid else { return false }
            commit()
            return true
        }
    }
}
