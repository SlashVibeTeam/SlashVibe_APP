import Foundation
import SlashVibeDomain

/// The consumer stays resident across pauses. The source supplies both the check time and the activation
/// that must still be valid after the handoff to the registry.
public actor SessionLivenessScanner {
    private let evidence: AsyncStream<SessionLivenessBatch>
    private let emit: @Sendable (SessionLivenessBatch) async -> Void
    private let diagnostic: @Sendable (String) -> Void
    private var subscriberTask: Task<Void, Never>?
    private var isSuspended = true

    public init(
        evidence: AsyncStream<SessionLivenessBatch>,
        emit: @escaping @Sendable (SessionLivenessBatch) async -> Void,
        diagnostic: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.evidence = evidence
        self.emit = emit
        self.diagnostic = diagnostic
    }

    public func activate() {
        isSuspended = false
        guard subscriberTask == nil else { return }
        subscriberTask = Task {
            for await batch in evidence {
                guard !isSuspended, batch.activation.isValid else {
                    diagnostic("liveness.discard probe=\(batch.probeID) stage=queue")
                    continue
                }
                guard !batch.facts.isEmpty else { continue }
                await emit(batch)
            }
        }
    }

    public func deactivate() {
        isSuspended = true
    }

    /// The owner finishes the stream first, so shutdown never abandons a consumer inside its last handoff.
    public func shutdown() async {
        isSuspended = true
        await subscriberTask?.value
    }
}

extension SessionLivenessBatch {
    public var events: [SessionLivenessEvent] {
        facts.map { SessionLivenessEvent(sessionID: $0.sessionID, liveness: $0.liveness, checkedAt: checkedAt) }
    }
}
