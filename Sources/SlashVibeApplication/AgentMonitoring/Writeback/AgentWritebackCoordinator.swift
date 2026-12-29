import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// Writeback coordinator — the coordinate→channel mapping + writeback + drain of the outbound write-back chain.
///
/// Serializes all access to the route registry in actor form: bridge ingress route registration, coordinator write-back/drain,
/// and transport-disconnect route removal all go through this actor serially, avoiding races among register→writeback→disconnect.
///
/// The two response channels share one coordinate (`UserInputID`, 1:1 lossless):
/// - **hook lane**: the handle is the `HookTransportConnectionID` of `HookTransport` — writeback writes back through
///   `transport.sendResponse(_:on:)`, and drain releases through `transport.closeConnection(_:)`.
/// - **Codex daemon**: the shared terminal owns pending approvals and the active turn for async replies.
///
/// The registry is not persisted (invariant 9); live routes are not restored after an app restart.
public actor AgentWritebackCoordinator: UserInputWritebackPort, UserInputRouteDrain {

    private enum Route: Equatable {
        case hook(HookTransportConnectionID)
        case codexSteer(CodexIPCSteerRoute)
        case codexApproval(CodexIPCApprovalRoute)
    }

    private let transport: any HookFrameSource
    private let daemon: (any CodexDaemonReplyPort)?
    private let codexApprovals: (any CodexIPCApprovalPort)?
    private var submitting: Set<UserInputID> = []
    private var submittedApprovals: Set<UserInputID> = []
    private var routeByInput: [UserInputID: Route] = [:]
    private var inputsByConnection: [HookTransportConnectionID: Set<UserInputID>] = [:]

    public init(
        transport: any HookFrameSource,
        daemon: (any CodexDaemonReplyPort)? = nil,
        codexApprovals: (any CodexIPCApprovalPort)? = nil
    ) {
        self.transport = transport
        self.daemon = daemon
        self.codexApprovals = codexApprovals
    }

    // MARK: - Route registration (bridge ingress on .writeBack observation; daemon ingress)

    /// Atomically register a batch of routes (on the same connection). Re-registering the same channel is idempotent success; if any inputID is already
    /// held by a different live channel → the whole batch fails and nothing is written (the bridge ingress rejects the whole frame on this basis).
    @discardableResult
    public func registerBatch(
        _ inputIDs: [UserInputID],
        on connectionID: HookTransportConnectionID
    ) -> Bool {
        for inputID in inputIDs {
            if let existing = routeByInput[inputID], existing != .hook(connectionID) {
                return false
            }
        }
        for inputID in inputIDs {
            routeByInput[inputID] = .hook(connectionID)
            inputsByConnection[connectionID, default: []].insert(inputID)
        }
        return true
    }

    /// Re-registering the same route is idempotent success; if the inputID is already held by a different live channel → rejected.
    @discardableResult
    public func registerSteerRoute(
        for inputID: UserInputID,
        route: CodexIPCSteerRoute
    ) -> Bool {
        guard daemon != nil else { return false }
        if let existing = routeByInput[inputID], existing != .codexSteer(route) {
            return false
        }
        routeByInput[inputID] = .codexSteer(route)
        return true
    }

    /// Remove all routes on a connection, returning the removed inputIDs (for bridge ingress to produce a route-unavailable for each).
    /// Triggered by the transport's connectionLost when a connection disappears.
    public func removeRoutes(on connectionID: HookTransportConnectionID) -> [UserInputID] {
        guard let inputIDs = inputsByConnection.removeValue(forKey: connectionID) else { return [] }
        for inputID in inputIDs {
            routeByInput.removeValue(forKey: inputID)
        }
        return Array(inputIDs)
    }

    @discardableResult
    public func registerApprovalRoute(for inputID: UserInputID, route: CodexIPCApprovalRoute) -> Bool {
        guard codexApprovals != nil, !submittedApprovals.contains(inputID), !submitting.contains(inputID) else { return false }
        if let existing = routeByInput[inputID] {
            guard case .codexApproval(let old) = existing,
                  old.conversationID == route.conversationID, old.requestID == route.requestID,
                  old.method == route.method else { return false }
        }
        routeByInput[inputID] = .codexApproval(route)
        return true
    }

    public func removeApprovalRoutes(conversationID: String) -> [UserInputID] {
        let ids = routeByInput.compactMap { id, route -> UserInputID? in
            guard case .codexApproval(let native) = route, native.conversationID == conversationID else { return nil }
            return id
        }
        for id in ids { routeByInput.removeValue(forKey: id) }
        return ids
    }

    /// Submission wins once started; yielding only releases unsubmitted hook connections.
    public func yieldHookApprovals(
        sessionID: SessionID, on target: HookTransportConnectionID? = nil
    ) async -> [UserInputID] {
        let connections = inputsByConnection.compactMap { connection, ids -> HookTransportConnectionID? in
            guard target == nil || target == connection else { return nil }
            guard !ids.isEmpty, ids.allSatisfy({
                $0.sessionID == sessionID && $0.kind == .approval && !submitting.contains($0)
                    && !submittedApprovals.contains($0)
            }) else { return nil }
            return connection
        }
        var removed: [UserInputID] = []
        for connection in connections {
            // Remove all routes before the first suspension, excluding competing submits.
            removed.append(contentsOf: removeRoutes(on: connection))
        }
        for connection in connections { await transport.closeConnection(connection) }
        return removed
    }

    /// When the gate is disabled, revoke all stashed routes, so that after the underlying connection closes, reactivation does not still hold old handles.
    /// Returns the revoked inputIDs, and the upper layer downgrades the capability of pending requests back to sourceOnly;
    /// this operation does not end the port itself, and the next activation can register routes again.
    public func deactivate() async -> [UserInputID] {
        let removedInputIDs = Array(routeByInput.keys)
        let connections = Set(inputsByConnection.keys)
        routeByInput.removeAll()
        inputsByConnection.removeAll()
        for connectionID in connections {
            await transport.closeConnection(connectionID)
        }
        return removedInputIDs
    }

    /// Yield: write no response, and close the connection directly.
    /// The relay exits with empty stdout after reading EOF = no decision on the provider side, falling back to its own approval flow
    /// (Hooks > Guardian > native UI). Defensively clears the route once; idempotent, nonexistent = no-op.
    public func abandonConnection(on connectionID: HookTransportConnectionID) async {
        _ = removeRoutes(on: connectionID)
        await transport.closeConnection(connectionID)
    }

    // MARK: - Writeback (UserInputWritebackPort)

    public func submit(
        _ submission: ApprovalSubmission, activation: AgentMonitoringActivation? = nil
    ) async throws(UserInputWritebackError) {
        guard activation?.isValid != false else { throw .routeUnavailable }
        let id = submission.requestID
        if id.sessionID.product != .codex {
            let connectionID = try resolveHookConnection(for: id)
            guard await transport.sendResponse(WritebackSerializer.serialize(submission), on: connectionID) else {
                throw .transportFailed
            }
            return
        }
        guard !submitting.contains(id), !submittedApprovals.contains(id) else { throw .routeUnavailable }
        guard let route = routeByInput[id] else { throw .routeUnavailable }
        submitting.insert(id)
        defer { submitting.remove(id) }
        switch route {
        case .hook(let connectionID):
            let bytes = WritebackSerializer.serialize(submission)
            guard await transport.sendResponse(bytes, on: connectionID) else { throw .transportFailed }
            // A closed connection may finish its write after the same input has acquired a fresh route.
            if routeByInput[id] == route { submittedApprovals.insert(id) }
        case .codexApproval(let native):
            guard let codexApprovals else { throw .routeUnavailable }
            submittedApprovals.insert(id)
            do {
                try await codexApprovals.submitApproval(route: native, decision: submission.decision)
            } catch {
                // Even an ambiguous timeout must never enable a second native submission.
                // The original Codex surface remains available to the user.
                throw .routeUnavailable
            }
        case .codexSteer:
            throw .routeUnavailable
        }
    }

    public func submit(
        _ submission: QuestionSubmission, activation: AgentMonitoringActivation? = nil
    ) async throws(UserInputWritebackError) -> [QuestionAnswersObservation.Answer] {
        guard activation?.isValid != false else { throw .routeUnavailable }
        switch routeByInput[submission.requestID] {
        case .hook(let connectionID):
            let bytes = WritebackSerializer.serialize(submission)
            guard await transport.sendResponse(bytes, on: connectionID) else {
                throw .transportFailed
            }
            return []
        case .codexSteer(let route):
            guard let daemon, let envelope = CodexIPCSteerSerializer.envelopeText(submission, route: route) else {
                throw .routeUnavailable
            }
            let turn = submission.requestID.turnID
            do {
                try await daemon.steer(
                    threadID: turn.sessionID.productSessionID, turnID: turn.turnKey, messageText: envelope
                )
            } catch CodexIPCReplyError.submitFailed {
                throw .transportFailed
            } catch {
                throw .routeUnavailable
            }
            return CodexIPCSteerSerializer.answeredQuestions(submission)
        case .codexApproval, nil:
            throw .routeUnavailable
        }
    }

    public func submit(
        _ submission: PlanApprovalSubmission, activation: AgentMonitoringActivation? = nil
    ) async throws(UserInputWritebackError) {
        guard activation?.isValid != false else { throw .routeUnavailable }
        let connectionID = try resolveHookConnection(for: submission.requestID)
        let bytes = WritebackSerializer.serialize(submission)
        guard await transport.sendResponse(bytes, on: connectionID) else {
            throw .transportFailed
        }
    }

    public func submit(
        _ dismissal: UserActionDismissal, activation: AgentMonitoringActivation? = nil
    ) async throws(UserInputWritebackError) {
        throw .routeUnavailable
    }

    private func resolveHookConnection(
        for inputID: UserInputID
    ) throws(UserInputWritebackError) -> HookTransportConnectionID {
        switch routeByInput[inputID] {
        case .hook(let connectionID):
            return connectionID
        default:
            throw .routeUnavailable
        }
    }

    // MARK: - Drain (UserInputRouteDrain)

    public func drain(requestIDs: Set<UserInputID>) async {
        var connectionsToCheck: Set<HookTransportConnectionID> = []
        for inputID in requestIDs {
            submittedApprovals.remove(inputID)
            guard let route = routeByInput.removeValue(forKey: inputID) else { continue }
            switch route {
            case .hook(let connectionID):
                if var set = inputsByConnection[connectionID] {
                    set.remove(inputID)
                    if set.isEmpty {
                        inputsByConnection.removeValue(forKey: connectionID)
                        connectionsToCheck.insert(connectionID)
                    } else {
                        inputsByConnection[connectionID] = set
                    }
                }
            case .codexSteer, .codexApproval:
                break
            }
        }
        for connectionID in connectionsToCheck where inputsByConnection[connectionID] == nil {
            await transport.closeConnection(connectionID)
        }
    }
}
