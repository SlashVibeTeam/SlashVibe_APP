import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// The input reader commits the registry and grant in a single turn. The lock
/// also fences synchronous tutorial changes, host callbacks and stop against that turn.
final class ScreenInputBinding: @unchecked Sendable {
    struct Grant: Sendable {
        var id = UUID()
        // A gesture reset replaces id but keeps the connection. A disconnect
        // revokes both, even though the transport still reports the same generation.
        let connectionID: UUID
        let policy: DeviceEndpointPolicy
        var tutorial: Bool
        // Degraded → ready can reuse a wire generation. Only requests made
        // after recovery may grant input, even if a previous receipt is late.
        let afterSequence: UInt64

        func permitsDisplay(_ generation: EndpointBindingGeneration, sequence: UInt64) -> Bool {
            sequence > afterSequence && policy.permitsDisplay(generation)
        }
    }

    private let lock = NSLock()
    // Only changes are emitted. The last two alternating values retain a disconnect
    // even if a reconnect arrives while the monitor is releasing a previous approval.
    private let route = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(2))
    private var inputAvailable = false
    var inputAvailability: AsyncStream<Bool> { route.stream }

    deinit {
        stepSubmission?.cancel()
        route.continuation.finish()
    }

    private let voiceTargets: VoiceTargetResolver
    private var lastDeviceInput: Date?
    private var board: TaskBoardSnapshot?
    private var requests: ScreenDisplayRequests?

    init(voiceRoutingPolicy: VoiceRoutingPolicy = .presentedDetail) {
        voiceTargets = VoiceTargetResolver(policy: voiceRoutingPolicy)
    }

    var displayRequests: ScreenDisplayRequests? {
        get { lock.withLock { requests } }
        set { lock.withLock { requests = newValue } }
    }

    // Browsing depends only on the last edge. Never hold the input reader
    // behind an entire monitor update just to extend the reorder deadline.
    func noteDeviceInput() { lock.withLock { lastDeviceInput = Date() } }

    func takeLastDeviceInput() -> Date? {
        lock.withLock {
            defer { lastDeviceInput = nil }
            return lastDeviceInput
        }
    }

    var tutorialBoard: TaskBoardSnapshot? { lock.withLock { board } }

    func setTutorialBoard(_ next: TaskBoardSnapshot?) -> UInt64 {
        lock.withLock {
            board = next
            return requests?.sequence ?? 0
        }
    }

    func recordVoiceTargets(_ targets: [UInt64: VoiceTarget], for grant: Grant) {
        lock.withLock {
            if current?.connectionID == grant.connectionID { voiceTargets.record(targets) }
        }
    }

    func voiceTarget(for input: ScreenInputEvent?) -> VoiceTarget {
        lock.withLock {
            let handoff = input?.target.flatMap { latestHandoff.voiceInputTarget(for: $0.taskID) }
            return voiceTargets.resolve(input, handoffTarget: handoff)
        }
    }

    private var current: Grant?
    private var tutorial = false
    private var latestHandoff = HostSessionHandoffCoordinator()
    private var pendingAdmission: UUID?

    private var stepSubmission: Task<Void, Never>?

    // A tutorial can take over while a mapped wait is sleeping, with no
    // subsequent key edge. Revoke at the change of grant itself. Cancellation
    // handlers can run synchronously, so never invoke them under the lock.
    private func changingGrant<Result>(_ update: () -> Result) -> Result {
        var expired: Task<Void, Never>?
        let result = lock.withLock {
            let previous = current?.id
            let result = update()
            if previous != current?.id {
                pendingAdmission = nil
                expired = stepSubmission
                stepSubmission = nil
            }
            return result
        }
        expired?.cancel()
        return result
    }

    @VoiceCaptureActor
    func submit(_ steps: [KeymapStep], to runner: KeymapStepRunner, for grant: Grant) {
        // The input reader is the only submitter. A revocation can race it
        // between cancelling the previous chain and registering the next.
        let previous = lock.withLock { current?.id == grant.id ? stepSubmission : nil }
        previous?.cancel()
        lock.withLock {
            guard current?.id == grant.id else { return }
            stepSubmission = runner.submit(steps, replacing: nil)
        }
    }

    var handoff: HostSessionHandoffCoordinator {
        get { lock.withLock { latestHandoff } }
        set { lock.withLock { latestHandoff = newValue } }
    }

    /// Reserve a place behind earlier handoffs and presses in the same turn
    /// that decides whether ordinary dictation can start immediately.
    func deferVoiceStart(_ input: ScreenInputEvent?) -> (id: UUID, blocked: Bool)? {
        lock.withLock {
            let blocked = input?.target.map { $0.taskID == latestHandoff.blockedTask } ?? false
            guard tutorial || pendingAdmission != nil || blocked || input?.otherCandidate != nil else { return nil }
            let id = UUID()
            pendingAdmission = id
            return (id, blocked && input?.otherCandidate == nil)
        }
    }

    func finishAdmission(_ id: UUID) {
        lock.withLock { if pendingAdmission == id { pendingAdmission = nil } }
    }

    var grant: Grant? { lock.withLock { current } }
    var isAwaitingAdmission: Bool { lock.withLock { pendingAdmission != nil } }

    struct Change: Sendable {
        let state: ScreenConnectionState
        let policy: DeviceEndpointPolicy
        let replacingGrant: Bool
    }

    func commit(_ state: ScreenConnectionState, to store: DeviceEndpointStore, afterSequence: UInt64 = 0) -> Change? {
        changingGrant {
            guard !Task.isCancelled else { return nil }
            let ingestion = store.ingestScreenConnectionState(state)
            guard ingestion.accepted else { return nil }
            let policy = DeviceEndpointPolicy(registry: store.endpointRegistry,
                                              expectedBindingGeneration: state.bindingGeneration)
            let replacing = current?.policy.isReady != true || !policy.isReady
                || current?.policy.expectedBindingGeneration != policy.expectedBindingGeneration
            if replacing {
                if current != nil { publishAvailabilityLocked(false) }
                current = Grant(connectionID: UUID(), policy: policy, tutorial: tutorial, afterSequence: afterSequence)
                latestHandoff.reset()
                voiceTargets.reset()
            }
            publishAvailabilityLocked(policy.isReady && state.deviceInfo?.supportsInputReturn == true)
            var connection = state
            connection.phase = ScreenConnectionPhase(status: ingestion.currentEndpoint.status)
            connection.bindingGeneration = ingestion.currentBindingGeneration == .initial ? nil : ingestion.currentBindingGeneration
            return Change(state: connection, policy: policy, replacingGrant: replacing)
        }
    }

    private func publishAvailabilityLocked(_ available: Bool) {
        guard inputAvailable != available else { return }
        inputAvailable = available
        route.continuation.yield(available)
    }

    func setTutorial(_ value: Bool) {
        changingGrant {
            tutorial = value
            current?.id = UUID()
            current?.tutorial = value
        }
    }

    func invalidateGestures(_ grant: Grant) {
        changingGrant {
            guard current?.id == grant.id else { return }
            current?.id = UUID()
        }
    }

    func revoke() {
        changingGrant {
            current = nil
            voiceTargets.reset()
            publishAvailabilityLocked(false)
        }
    }
}
