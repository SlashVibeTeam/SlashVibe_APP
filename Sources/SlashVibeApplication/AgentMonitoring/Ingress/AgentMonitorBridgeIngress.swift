import Foundation
import SlashVibeDomain
import SlashVibeDeviceProtocols

/// Bridge ingress serial owner (shared by the hook ingestion chain and the outbound write-back chain).
///
/// Sits between `HookTransport` and `AgentMonitorCoordinator`: processes serially in frame arrival order —
/// calls the provider adapter (`CodexObservationAdapter` / `ClaudeObservationAdapter`) to parse raw hook frames into ordered `AgentObservation`s; for `.writeBack`
/// userInput requests it first atomically registers a route in `AgentWritebackCoordinator` (bound to the frame's connectionID),
/// and a conflict rejects the whole frame; on success the whole batch is handed to the coordinator for reduction. When the adapter rejects a whole frame, only
/// `frameID` + a readable reason are recorded (not the raw payload), exposed through `rejections` and then discarded.
///
/// disconnect: subscribe to the transport disconnect event → `AgentWritebackCoordinator` removes all routes of that connection → for each revoked inputID
/// produce a `ResponseRouteUnavailable` for the coordinator to reduce.
///
/// Serialism: this actor isolates all frame processing and route registration; the coordinator is itself an actor and further
/// serializes reduction. Adapters are stateless pure functions; the Pre→Permission binding state is maintained across frames by the
/// `HookToolPermissionBinder` held by this actor.
///
/// Approval yield follows the provider-declared `HookLanePolicy` (injected lane by
/// lane from Composition); yielded approvals never enter the binder or Presence and
/// the blocking frame is answered with empty stdout — no decision. Blocking frames
/// that register no route release the connection: no unowned relay may remain
/// waiting, for any provider.
public actor AgentMonitorBridgeIngress {

    private weak var coordinator: AgentMonitorCoordinator?
    private let routeRuntime: AgentWritebackCoordinator
    private let lanes: [AgentProduct: HookLaneConfiguration]
    private let ancestryLog: (@Sendable (AgentProduct, String, ProcessAncestry) -> Void)?
    private var permissionBinders: [AgentProduct: HookToolPermissionBinder] = [:]
    private var elicitationPairers: [AgentProduct: HookElicitationPairer] = [:]
    private let rejectionContinuation: AsyncStream<HookAdapterRejection>.Continuation
    public let rejections: AsyncStream<HookAdapterRejection>
    private let yieldContinuation: AsyncStream<HookLaneYieldEvent>.Continuation
    public let yieldEvents: AsyncStream<HookLaneYieldEvent>

    private var transportTask: Task<Void, Never>?
    private var screenInputAvailable = false
    private var modeTask: Task<Void, Never>?
    private var isActive = false
    private var isStopped = false
    private var lifecycleGeneration: UInt64 = 0
    private var inFlightHandlers = 0
    /// The session whose request has a route but is not in a published snapshot yet. The snapshot still shows the approval
    /// policy from before the request's frame, so `releaseIneligibleHooks` leaves the session to the sweep that ends the frame.
    private var publishingSession: SessionID?

    public init(
        routeRuntime: AgentWritebackCoordinator,
        lanes: [AgentProduct: HookLaneConfiguration],
        ancestryLog: (@Sendable (AgentProduct, String, ProcessAncestry) -> Void)? = nil
    ) {
        self.routeRuntime = routeRuntime
        self.lanes = lanes
        self.ancestryLog = ancestryLog
        for (product, lane) in lanes where lane.pairingMechanisms.contains(.elicitationBatch) {
            elicitationPairers[product] = HookElicitationPairer()
        }
        let (stream, continuation) = AsyncStream.makeStream(of: HookAdapterRejection.self)
        self.rejections = stream
        self.rejectionContinuation = continuation
        let (yieldStream, yieldContinuation) = AsyncStream.makeStream(of: HookLaneYieldEvent.self)
        self.yieldEvents = yieldStream
        self.yieldContinuation = yieldContinuation
    }

    public func setScreenInputAvailable(_ available: Bool) async {
        guard screenInputAvailable != available else { return }
        screenInputAvailable = available
        if !available { await releaseIneligibleHooks() }
    }

    /// Pending tool and question correlations from a previous activation cannot own a new reply.
    public func resetPairing(for product: AgentProduct) {
        permissionBinders[product] = nil
        if elicitationPairers[product] != nil { elicitationPairers[product] = HookElicitationPairer() }
    }

    /// Inject the coordinator (weak reference, to avoid a strong-reference cycle with coordinator→routeRuntime).
    public func attach(_ coordinator: AgentMonitorCoordinator) {
        self.coordinator = coordinator
        if modeTask == nil {
            modeTask = Task { [weak self, weak coordinator] in
                guard let coordinator else { return }
                for await _ in await coordinator.makeSnapshotStream() {
                    await self?.releaseIneligibleHooks()
                }
            }
        }
    }

    /// A resident consumer survives suspend. EOF must follow reduction and route registration.
    public func attach(_ transport: any HookFrameSource) {
        precondition(!isStopped, "Cannot revive a terminated ingress")
        isActive = true
        lifecycleGeneration &+= 1
        guard transportTask == nil else { return }
        transportTask = Task { [weak self] in
            for await event in transport.events {
                guard let self else { return }
                guard let generation = await self.currentGeneration() else { continue }
                switch event {
                case .frame(let connection, let frame):
                    await self.ingestTransportFrame(frame, on: connection, generation: generation)
                case .disconnected(let connection):
                    await self.handleConnectionLost(connection, generation: generation)
                }
            }
        }
    }

    /// Gate disabled: pause transport consumption; keep the single consumer and event stream, and resume after reactivation.
    public func deactivate() async -> [UserInputID] {
        isActive = false
        lifecycleGeneration &+= 1
        while inFlightHandlers > 0 {
            await Task.yield()
        }
        return await routeRuntime.deactivate()
    }

    /// Process exit path: end the diagnostic rejected-frame stream.
    public func shutdown() async {
        isStopped = true
        _ = await deactivate()
        transportTask?.cancel()
        await transportTask?.value
        transportTask = nil
        modeTask?.cancel()
        await modeTask?.value
        modeTask = nil
        rejectionContinuation.finish()
        yieldContinuation.finish()
    }

    // MARK: - Transport frame handling

    private func ingestTransportFrame(
        _ frame: HookIngestFrame,
        on connectionID: HookTransportConnectionID,
        generation: UInt64
    ) async {
        guard isCurrent(generation) else { return }
        inFlightHandlers += 1
        defer {
            inFlightHandlers -= 1
            publishingSession = nil
        }
        let activation = await coordinator?.activation(for: frame.provider)
        if let activation, !activation.isValid || connectionID.acceptedAt < activation.beganAt {
            if frame.deliveryMode == .blocking { await routeRuntime.abandonConnection(on: connectionID) }
            return
        }
        // Sender-process calibration corpus (design/reduction.md "Sender process ancestor chain"):
        // one line per frame (provider / frameID / chain), where the chain is walked from the
        // kernel by the transport when the connection is established. The logging implementation is injected in Composition (the Application layer does not depend on logging facilities).
        if let ancestry = frame.emitterAncestry {
            ancestryLog?(frame.provider, String(frame.frameID.prefix(8)), ancestry)
        }
        guard let lane = lanes[frame.provider] else {
            rejectionContinuation.yield(
                HookAdapterRejection(
                    frameID: frame.frameID,
                    reason: "missing hook lane configuration for provider"
                )
            )
            if frame.deliveryMode == .blocking {
                await routeRuntime.abandonConnection(on: connectionID)
            }
            return
        }
        switch adapt(frame, adapter: lane.adapter) {
        case .success(let adapted):
            var observations = adapted
            let received = ContinuousClock.now
            var snapshot: AgentMonitorSnapshot?
            var yieldedEvent: HookLaneYieldEvent?
            if lane.policy.canYieldApprovals {
                snapshot = await coordinator?.latestSnapshot()
                let downgrade = filteringYieldedApprovals(
                    observations, snapshot: snapshot, policy: lane.policy
                )
                observations = downgrade.observations
                if let downgradedSession = downgrade.sessionID, !downgrade.requestKeys.isEmpty {
                    yieldedEvent = HookLaneYieldEvent(
                        sessionID: downgradedSession,
                        requestKeys: downgrade.requestKeys,
                        surface: downgrade.surface
                    )
                }
            }
            guard isCurrent(generation), activation?.isValid != false else {
                if frame.deliveryMode == .blocking { await routeRuntime.abandonConnection(on: connectionID) }
                return
            }
            if lane.pairingMechanisms.contains(.toolPermission) {
                observations = permissionBinders[frame.provider, default: HookToolPermissionBinder()].apply(observations)
            }
            if var pairer = elicitationPairers[frame.provider] {
                observations = pairer.apply(observations, frameID: frame.frameID)
                elicitationPairers[frame.provider] = pairer
            }
            // Add the executor (the direct parent of the relay in the ancestor chain = the agent process that invoked this frame);
            // placed after all transforms (yield filter / binding / pairing), and the products carry it one by one.
            // Frames without that record are skipped.
            if let executor = frame.emitterAncestry.flatMap(AncestryExecutor.resolve) {
                observations = observations.map { $0.withExecutor(executor) }
            }
            let writeBackIDs = observations.compactMap(\.requestedWriteBackID)
            if !writeBackIDs.isEmpty {
                publishingSession = writeBackIDs.first?.sessionID
                let registered = await routeRuntime.registerBatch(writeBackIDs, on: connectionID)
                guard registered else {
                    rejectionContinuation.yield(
                        HookAdapterRejection(
                            frameID: frame.frameID,
                            reason: "route conflict: writeBack request already bound to a live connection"
                        )
                    )
                    // The connection holding the route answers the request. This frame is a duplicate:
                    // releasing it prevents a second relay from waiting until the provider's hook timeout.
                    if frame.deliveryMode == .blocking {
                        await routeRuntime.abandonConnection(on: connectionID)
                    }
                    return
                }
            }
            guard isCurrent(generation),
                  await coordinator?.ingestHook(observations, routes: writeBackIDs, activation: activation) == true else {
                if frame.deliveryMode == .blocking { await routeRuntime.abandonConnection(on: connectionID) }
                return
            }
            publishingSession = nil
            if let id = writeBackIDs.first, id.kind == .approval,
               let surface = snapshot?.presences[id.sessionID]?.surface,
               case .manualFor(let duration) = lane.policy.approvalYield[surface] {
                // Each relay has its own connection. An old timer cannot release a later request in the same turn.
                Task { [weak self] in
                    try await Task.sleep(until: received.advanced(by: duration), clock: .continuous)
                    await self?.expireApproval(Set(writeBackIDs), on: connectionID, surface: surface, generation: generation)
                }
            }
            // Yielded approvals register no route; the blocking frame is released with
            // empty stdout. A blocking frame without any route gets the same release.
            if frame.deliveryMode == .blocking, writeBackIDs.isEmpty {
                await routeRuntime.abandonConnection(on: connectionID)
                if let yieldedEvent { yieldContinuation.yield(yieldedEvent) }
            }
            await releaseIneligibleHooks()
        case .failure(let rejection):
            rejectionContinuation.yield(rejection)
            if frame.deliveryMode == .blocking {
                await routeRuntime.abandonConnection(on: connectionID)
            }
        }
    }

    private func expireApproval(
        _ requests: Set<UserInputID>, on connection: HookTransportConnectionID, surface: SessionSurface, generation: UInt64
    ) async {
        guard isCurrent(generation) else { return }
        inFlightHandlers += 1
        defer { inFlightHandlers -= 1 }
        let removed = await routeRuntime.yieldHookApprovals(requests, on: connection)
        guard let session = removed.first?.sessionID else { return }
        yieldContinuation.yield(HookLaneYieldEvent(
            sessionID: session, requestKeys: removed.map(\.requestKey), surface: surface
        ))
        // The native prompt still needs an answer. Losing write-back does not imply a decision.
        await reportUnavailable(removed)
    }

    private func handleConnectionLost(
        _ connectionID: HookTransportConnectionID,
        generation: UInt64
    ) async {
        guard isCurrent(generation) else { return }
        inFlightHandlers += 1
        defer { inFlightHandlers -= 1 }
        await reportUnavailable(routeRuntime.removeRoutes(on: connectionID))
    }

    private func reportUnavailable(_ removed: [UserInputID]) async {
        // Reported whatever becomes of the lane: deactivate() waits for this handler and reports only the routes still registered when it
        // runs, so a handler that stopped here would leave the card with a request that can no longer be answered.
        let detectedAt = Date()
        for inputID in removed {
            await coordinator?.ingest(
                ResponseRouteUnavailable(
                    sessionID: inputID.sessionID,
                    inputID: inputID,
                    detectedAt: detectedAt
                )
            )
        }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        isActive && !isStopped && lifecycleGeneration == generation
    }

    private func currentGeneration() -> UInt64? {
        guard isActive, !isStopped else { return nil }
        return lifecycleGeneration
    }

    // MARK: - Adapter dispatch + Permission bind

    /// Decode first; yield filtering must precede Permission-to-Tool binding.
    private func adapt(
        _ frame: HookIngestFrame,
        adapter: any HookObservationAdapter.Type
    ) -> Result<[AgentObservation], HookAdapterRejection> {
        let adapted = adapter.observations(
            frameID: frame.frameID,
            payload: frame.payload,
            context: frame.context,
            deliveryMode: frame.deliveryMode,
            observedAt: frame.observedAt
        )
        return adapted
    }

    /// Filter before binding/publishing so a yielded approval cannot flash a hook card.
    /// Yield follows the lane policy: surface rules declared per provider; a missing
    /// presence counts as `.unknown` until registration. A frame can be the first news of its
    /// session's approval policy, so the policy it carries is applied before it is judged.
    private func filteringYieldedApprovals(
        _ observations: [AgentObservation],
        snapshot: AgentMonitorSnapshot?,
        policy: HookLanePolicy
    ) -> (observations: [AgentObservation], sessionID: SessionID?, requestKeys: [String], surface: SessionSurface) {
        var rewritten: [AgentObservation] = []
        rewritten.reserveCapacity(observations.count)
        var sessionID: SessionID?
        var surface = SessionSurface.unknown
        var requestKeys: [String] = []
        for observation in observations {
            let presence = Self.presence(of: observation.sessionID, in: snapshot, updatedBy: observations)
            guard
                case .activity(_, .userInput(let uiObs)) = observation.payload,
                case .requested(.approval) = uiObs.update,
                policy.yieldsApproval(for: presence, screenInputAvailable: screenInputAvailable)
            else {
                rewritten.append(observation)
                continue
            }
            if sessionID == nil {
                sessionID = observation.sessionID
                surface = presence?.surface ?? .unknown
            }
            requestKeys.append(uiObs.requestKey)
        }
        return (rewritten, sessionID, requestKeys, surface)
    }

    /// The session with the approval policy this frame reports; a session not yet published gets one to carry it.
    private static func presence(
        of sessionID: SessionID,
        in snapshot: AgentMonitorSnapshot?,
        updatedBy observations: [AgentObservation]
    ) -> AgentPresence? {
        var presence = snapshot?.presences[sessionID]
        for observation in observations where observation.sessionID == sessionID {
            guard case .session(.approvalPolicy(let mode, _, let reviewer)) = observation.payload else { continue }
            var updated = presence ?? AgentPresence(session: SessionDescriptor(id: sessionID))
            updated.approvalMode = mode
            updated.approvalsReviewer = reviewer
            presence = updated
        }
        return presence
    }

    private func releaseIneligibleHooks() async {
        guard let generation = currentGeneration(), let snapshot = await coordinator?.latestSnapshot() else { return }
        for candidate in snapshot.presences.values {
            guard let lane = lanes[candidate.id.product],
                  lane.policy.yieldsApproval(for: candidate, screenInputAvailable: screenInputAvailable)
            else { continue }
            // Closing another session's hook can suspend across a policy change or an entire new request.
            let requests = Set<UserInputID>(candidate.inputInbox.pendingApprovals.compactMap {
                $0.responseCapability == .writeBack ? $0.id : nil
            })
            guard !requests.isEmpty,
                  let presence = await coordinator?.latestSnapshot()?.presences[candidate.id],
                  isCurrent(generation), presence.id != publishingSession,
                  lane.policy.yieldsApproval(for: presence, screenInputAvailable: screenInputAvailable)
            else { continue }
            let removed = await routeRuntime.yieldHookApprovals(requests)
            guard !removed.isEmpty else { continue }
            yieldContinuation.yield(HookLaneYieldEvent(
                sessionID: presence.id, requestKeys: removed.map(\.requestKey), surface: presence.surface
            ))
            guard lane.policy.releaseClosesApproval(for: presence) else {
                await reportUnavailable(removed)
                continue
            }
            let now = Date()
            await coordinator?.ingest(removed.map { id in
                AgentObservation(
                    sessionID: id.sessionID, occurredAt: now, observedAt: now, evidence: .directEvent,
                    payload: .activity(turnKey: id.turnID.turnKey, observation: .userInput(
                        UserInputActivityObservation(requestKey: id.requestKey, kind: .approval,
                            update: .resolved(.resolvedAtSource))
                    ))
                )
            })
        }
    }
}
