import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain
import SlashVibeApplication
import SlashVibeInfrastructure
import Testing

/// Blocking approval hooks may answer only while their session policy and relay permit it.
@Suite struct HookLaneApprovalYieldTests {

    private let sessionID = SessionID(product: .codex, productSessionID: "conv-1")
    private let claudeSessionID = SessionID(product: .claudeCode, productSessionID: "claude-1")
    private let baseTime = Date(timeIntervalSince1970: 1_783_000_000)

    // MARK: - Yield hit

    /// The two sources of the auto-adjudication tier (autoAll / the auto_review exception tier) take the same yield path.
    enum AutoDecidedSource: Sendable, CaseIterable {
        case autoAll
        case autoReviewInExceptions

        var policy: SessionObservation {
            switch self {
            case .autoAll:
                return .approvalPolicy(
                    .autoAll,
                    raw: RawApprovalPolicy(approvalPolicy: "never", sandboxPolicy: "danger-full-access"),
                    reviewer: .unknown
                )
            case .autoReviewInExceptions:
                return .approvalPolicy(
                    .autoWithExceptions,
                    raw: RawApprovalPolicy(approvalPolicy: "on-request", sandboxPolicy: "workspace-write"),
                    reviewer: .autoReview
                )
            }
        }
    }

    @Test(arguments: AutoDecidedSource.allCases)
    func autoDecidedCliSessionYieldsBlockingApproval(source: AutoDecidedSource) async throws {
        let harness = await makeHarness()
        await seedCodexSession(in: harness.coordinator, policy: source.policy)

        let connection = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(), on: connection)

        try #require(await eventuallyHolds { await harness.probe.closed == [connection] })
        let snapshot = await harness.coordinator.latestSnapshot()
        #expect(snapshot?.presences[sessionID]?.approvalsAutoDecided == true)

        // Yield = close the connection without writing a response; the card on Screen is sourceOnly (no submit entry).
        try #require(await eventuallyHolds { await harness.probe.closed == [connection] })
        #expect(await harness.probe.responses.isEmpty)

        #expect(pendingApproval(in: snapshot) == nil)

        try #require(await eventuallyHolds { harness.yieldEvents.all.count == 1 })
        let event = try #require(harness.yieldEvents.all.first)
        #expect(event.sessionID == sessionID)
        #expect(event.requestKeys == ["unbound:codex-perm-1"])
        // Auto-decision yield (CLI session): surface records the attribution faithfully.
        #expect(event.surface == .cli)
    }

    // MARK: - Zero-regression guards

    /// Terminal ownership wins even if a hook frame carries a GUI bundle.
    enum KeepsWriteBackCard: Sendable, CaseIterable {
        case humanReview
        case cliWithDesktopBundleContext

        var policy: SessionObservation? {
            switch self {
            case .humanReview, .cliWithDesktopBundleContext:
                return .approvalPolicy(
                    .askAlways,
                    raw: RawApprovalPolicy(approvalPolicy: "untrusted", sandboxPolicy: "read-only"),
                    reviewer: .user
                )
            }
        }

        var desktopContext: Bool {
            if case .cliWithDesktopBundleContext = self { return true }
            return false
        }
    }

    @Test(arguments: KeepsWriteBackCard.allCases)
    func cliSessionKeepsWriteBackCard(row: KeepsWriteBackCard) async throws {
        let harness = await makeHarness()
        await seedCodexSession(in: harness.coordinator, policy: row.policy)

        let connection = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(desktop: row.desktopContext), on: connection)

        // Today's behavior: writeBack route registered, connection kept alive, no yield event.
        let snapshot = try await pollSnapshot(of: harness.coordinator) { snapshot in
            self.pendingApproval(in: snapshot)?.responseCapability == .writeBack
        }
        #expect(await harness.probe.closed.isEmpty)
        #expect(harness.yieldEvents.all.isEmpty)

        if case .humanReview = row {
            let approval = try #require(pendingApproval(in: snapshot))
            try await harness.coordinator.submit(
                ApprovalSubmission(request: approval, decision: .approve)
            )
            #expect(await harness.probe.responses.count == 1)
            #expect(pendingApproval(in: await harness.coordinator.latestSnapshot()) == nil,
                    "a hook's answer is the decision: delivery closes the request")
            #expect(harness.yieldEvents.all.isEmpty)
        }
    }

    @Test(.bug(id: "approval-missed-turn", "A relay waited for a request with no turn to display it"))
    func aBlockingRequestWithoutItsTurnImmediatelyReturnsToClaude() async throws {
        let harness = await makeHarness()
        let connection = HookTransportConnectionID()
        harness.probe.emit(claudePermissionFrame(mode: "default"), on: connection)
        try #require(await eventuallyHolds { await harness.probe.closed.contains(connection) })
        #expect(await harness.probe.responses.isEmpty)
        #expect(pendingApproval(in: await harness.coordinator.latestSnapshot(), sessionID: claudeSessionID) == nil)
    }

    @Test(.bug(id: "hook-disconnect-order", "An immediate disconnect left the new approval actionable"))
    func disconnectedRelayLeavesOnlyTheNativeApproval() async throws {
        let harness = await makeHarness()
        await seedClaudeSession(in: harness.coordinator, mode: "default")
        let connection = HookTransportConnectionID()
        harness.probe.emit(claudePermissionFrame(mode: "default"), on: connection)
        harness.probe.disconnect(connection)
        _ = try await pollSnapshot(of: harness.coordinator) { snapshot in
            self.pendingApproval(in: snapshot, sessionID: self.claudeSessionID)?.responseCapability == .sourceOnly
        }
    }

    @Test(arguments: [SessionSurface.gui, .cli, .daemonCLI, .unknown])
    func aBypassPermissionsClaudeApprovalGoesStraightBackToClaude(surface: SessionSurface) async throws {
        let harness = await makeHarness()
        await seedClaudeSession(in: harness.coordinator, mode: "bypassPermissions", surface: surface)

        let connection = HookTransportConnectionID()
        harness.probe.emit(claudePermissionFrame(mode: "bypassPermissions"), on: connection)

        try #require(await eventuallyHolds { await harness.probe.closed == [connection] })
        #expect(await harness.probe.responses.isEmpty, "released without a decision")
        let snapshot = await harness.coordinator.latestSnapshot()
        #expect(userInput(in: snapshot, sessionID: claudeSessionID) == nil)
        #expect(snapshot?.presences[claudeSessionID]?.status == .working)
        try #require(await eventuallyHolds { harness.yieldEvents.all.count == 1 })
        #expect(harness.yieldEvents.all.first?.surface == surface)
    }

    @Test(arguments: ["default", "acceptEdits", "auto", "plan", "dontAsk"], [true, false])
    func aClaudeApprovalThatMayNeedAPersonStaysAnswerable(mode: String, screenInput: Bool) async throws {
        let harness = await makeHarness()
        await harness.ingress.setScreenInputAvailable(screenInput)
        await seedClaudeSession(in: harness.coordinator, mode: mode)

        let connection = HookTransportConnectionID()
        harness.probe.emit(claudePermissionFrame(mode: mode), on: connection)

        let snapshot = try await pollSnapshot(of: harness.coordinator) { snapshot in
            self.pendingApproval(in: snapshot, sessionID: self.claudeSessionID)?.responseCapability == .writeBack
        }
        #expect(await harness.probe.closed.isEmpty)
        #expect(harness.yieldEvents.all.isEmpty)
        let approval = try #require(pendingApproval(in: snapshot, sessionID: claudeSessionID))
        try await harness.coordinator.submit(ApprovalSubmission(request: approval, decision: .approve))
        #expect(await harness.probe.responses.count == 1)
    }

    /// The mode can change between two events, so the request itself can be the first to report it.
    @Test func aClaudeRequestThatIsTheFirstNewsOfBypassNeverShowsACard() async throws {
        let harness = await makeHarness()
        await seedClaudeSession(in: harness.coordinator, mode: "default")

        let connection = HookTransportConnectionID()
        harness.probe.emit(claudePermissionFrame(mode: "bypassPermissions"), on: connection)

        try #require(await eventuallyHolds { await harness.probe.closed == [connection] })
        let snapshot = await harness.coordinator.latestSnapshot()
        #expect(userInput(in: snapshot, sessionID: claudeSessionID) == nil)
        #expect(snapshot?.presences[claudeSessionID]?.approvalMode == .autoAll)
    }

    @Test func aClaudeRequestThatIsTheFirstNewsOfLeavingBypassStaysAnswerable() async throws {
        let harness = await makeHarness()
        await seedClaudeSession(in: harness.coordinator, mode: "bypassPermissions")

        let connection = HookTransportConnectionID()
        harness.probe.emit(claudePermissionFrame(mode: "default"), on: connection)

        _ = try await pollSnapshot(of: harness.coordinator) { snapshot in
            self.pendingApproval(in: snapshot, sessionID: self.claudeSessionID)?.responseCapability == .writeBack
        }
        #expect(await harness.probe.closed.isEmpty)
        #expect(harness.yieldEvents.all.isEmpty)
    }

    /// Other sessions publish while the request arrives, so a sweep can run on a snapshot that still says bypass.
    @Test func leavingBypassKeepsTheFirstRequestAnswerableWhileOtherSessionsAreBusy() async throws {
        for _ in 0..<30 {
            let harness = await makeHarness()
            await seedClaudeSession(in: harness.coordinator, mode: "bypassPermissions")
            let busy = Task { [baseTime] in
                var count = 0
                while !Task.isCancelled {
                    count += 1
                    await harness.coordinator.ingest([AgentObservation(
                        sessionID: SessionID(product: .claudeCode, productSessionID: "claude-busy-\(count % 8)"),
                        occurredAt: baseTime.addingTimeInterval(Double(count)),
                        observedAt: baseTime.addingTimeInterval(Double(count)),
                        evidence: .directEvent, payload: .session(.started)
                    )])
                    await Task.yield()
                }
            }
            harness.probe.emit(claudePermissionFrame(mode: "default"), on: HookTransportConnectionID())
            _ = try? await pollSnapshot(of: harness.coordinator) { snapshot in
                self.pendingApproval(in: snapshot, sessionID: self.claudeSessionID) != nil
            }
            busy.cancel()
            await busy.value

            let snapshot = await harness.coordinator.latestSnapshot()
            try #require(harness.yieldEvents.all.isEmpty)
            try #require(await harness.probe.closed.isEmpty)
            try #require(pendingApproval(in: snapshot, sessionID: claudeSessionID)?.responseCapability == .writeBack)
        }
    }

    /// The next request can be published before a sweep for an older snapshot finishes closing another connection.
    @Test(.bug(id: "claude-manual-approval-lost-to-older-bypass-sweep"))
    func anOldSweepCannotGiveBackANewerManualApprovalInAnotherSession() async throws {
        let harness = await makeHarness()
        defer {
            Task {
                await harness.probe.resumeHeldClose()
                await harness.ingress.shutdown()
                await harness.coordinator.shutdown()
            }
        }
        let ids = (1...3).map { SessionID(product: .claudeCode, productSessionID: "sweep-\($0)") }
        let connections = ids.map { _ in HookTransportConnectionID() }
        for (index, id) in ids.enumerated() {
            await seedClaudeSession(in: harness.coordinator, mode: "default", target: id)
            harness.probe.emit(
                claudePermissionFrame(mode: "default", session: id.productSessionID, key: "old-\(index)"),
                on: connections[index])
        }
        _ = try await pollSnapshot(of: harness.coordinator) { snapshot in
            ids.allSatisfy { id in
                snapshot.presences[id]?.inputInbox.pendingApprovals.first?.responseCapability == .writeBack
            }
        }
        // The serial transport consumer rejects a duplicate route only after all earlier frames are fully processed.
        func flushTransport() async throws {
            let barrier = HookTransportConnectionID()
            harness.probe.emit(
                claudePermissionFrame(mode: "default", session: ids[2].productSessionID, key: "old-2"),
                on: barrier)
            try #require(await eventuallyHolds { await harness.probe.closed.contains(barrier) })
        }
        func bypass(_ id: SessionID) -> AgentObservation {
            AgentObservation(
                sessionID: id, occurredAt: baseTime.addingTimeInterval(20), observedAt: baseTime.addingTimeInterval(20),
                evidence: .directEvent, payload: .session(.approvalPolicy(
                    .autoAll, raw: RawApprovalPolicy(approvalPolicy: "bypassPermissions"), reviewer: .unknown)))
        }
        try await flushTransport()
        await harness.probe.holdNextClose()
        await harness.coordinator.ingest([bypass(ids[0]), bypass(ids[1])])
        try #require(await eventuallyHolds { await harness.probe.heldClose != nil })
        let first = await harness.probe.heldClose
        try #require(first == connections[0] || first == connections[1])
        let otherIndex = first == connections[0] ? 1 : 0
        let other = ids[otherIndex]
        let manual = HookTransportConnectionID()
        let freshKey = HookToolPermissionBinder.unboundRequestKey(frameID: "fresh")
        harness.probe.emit(claudePermissionFrame(
            mode: "default", session: other.productSessionID, key: "fresh", seconds: 30), on: manual)
        try await flushTransport()
        let before = await harness.coordinator.latestSnapshot()?.presences[other]
        try #require(before?.approvalMode == .askAlways)
        let fresh = before?.inputInbox.pendingApprovals.first { $0.id.requestKey == freshKey }
        try #require(fresh?.responseCapability == .writeBack)
        let previouslyClosed = await harness.probe.closed
        try #require(!previouslyClosed.contains(manual))

        await harness.probe.resumeHeldClose()
        // Only the next snapshot sweep can see the third session change. It must follow the paused one.
        await harness.coordinator.ingest([bypass(ids[2])])
        try #require(await eventuallyHolds { await harness.probe.closed.contains(connections[2]) })
        let after = await harness.coordinator.latestSnapshot()?.presences[other]
        let latest = after?.inputInbox.pendingApprovals.first { $0.id.requestKey == freshKey }
        let closed = await harness.probe.closed
        #expect(after?.approvalMode == .askAlways)
        #expect(!closed.contains(connections[otherIndex]), "the older approval is manual again too")
        #expect(!closed.contains(manual))
        #expect(latest?.responseCapability == .writeBack)
    }

    @Test func switchingAClaudeSessionIntoBypassLeavesItsPendingApprovalOnTheCardReadOnly() async throws {
        let harness = await makeHarness()
        await seedClaudeSession(in: harness.coordinator, mode: "default")
        let connection = HookTransportConnectionID()
        harness.probe.emit(claudePermissionFrame(mode: "default"), on: connection)
        _ = try await pollSnapshot(of: harness.coordinator) { snapshot in
            self.pendingApproval(in: snapshot, sessionID: self.claudeSessionID) != nil
        }

        await harness.coordinator.ingest([AgentObservation(
            sessionID: claudeSessionID,
            occurredAt: baseTime.addingTimeInterval(20), observedAt: baseTime.addingTimeInterval(20),
            evidence: .directEvent,
            payload: .session(.approvalPolicy(
                .autoAll, raw: RawApprovalPolicy(approvalPolicy: "bypassPermissions"), reviewer: .unknown
            ))
        )])

        try #require(await eventuallyHolds { await harness.probe.closed == [connection] })
        _ = try await pollSnapshot(of: harness.coordinator) { snapshot in
            self.pendingApproval(in: snapshot, sessionID: self.claudeSessionID)?.responseCapability == .sourceOnly
        }
        #expect(await harness.probe.responses.isEmpty)
    }

    /// Only approvals are decided by the permission mode; a question or a plan still waits for the person.
    @Test(arguments: ["AskUserQuestion", "ExitPlanMode"])
    func aBypassPermissionsClaudeQuestionOrPlanStaysAnswerable(tool: String) async throws {
        let harness = await makeHarness()
        await seedClaudeSession(in: harness.coordinator, mode: "bypassPermissions")

        let connection = HookTransportConnectionID()
        let input = tool == "AskUserQuestion"
            ? #"{"questions": [{"question": "Which one?", "options": [{"label": "A"}, {"label": "B"}]}]}"#
            : "{}"
        harness.probe.emit(
            claudePermissionFrame(mode: "bypassPermissions", tool: tool, input: input), on: connection
        )

        _ = try await pollSnapshot(of: harness.coordinator) { snapshot in
            switch self.pendingUserInput(in: snapshot, sessionID: self.claudeSessionID)?.request {
            case .question(let request)?: request.responseCapability == .writeBack
            case .planApproval(let request)?: request.responseCapability == .writeBack
            case .approval?, .userAction?, nil: false
            }
        }
        #expect(await harness.probe.closed.isEmpty)
        #expect(harness.yieldEvents.all.isEmpty)
    }

    @Test func fireAndForgetApprovalDoesNotCloseConnection() async throws {
        // A non-blocking frame is sourceOnly by nature (no write-back expectation), no connection to yield, and close is not triggered.
        let harness = await makeHarness()
        await seedCodexSession(
            in: harness.coordinator,
            policy: .approvalPolicy(
                .autoAll,
                raw: RawApprovalPolicy(approvalPolicy: "never", sandboxPolicy: "danger-full-access"),
                reviewer: .unknown
            )
        )

        let connection = HookTransportConnectionID()
        harness.probe.emit(
            codexPermissionFrame(frameID: "codex-perm-ff", deliveryMode: .fireAndForget),
            on: connection
        )

        try await Task.sleep(for: .milliseconds(150))
        #expect(pendingApproval(in: await harness.coordinator.latestSnapshot()) == nil)
        #expect(await harness.probe.closed.isEmpty)
        #expect(harness.yieldEvents.all.isEmpty)
    }

    /// A duplicate blocking frame whose write-back request is already bound to another live connection
    /// must release its own relay: the connection holding the route answers; the duplicate is not left
    /// waiting until the provider's hook timeout.
    @Test func routeConflictReleasesTheDuplicateBlockingConnection() async throws {
        let harness = await makeHarness()
        await seedCodexSession(in: harness.coordinator, policy: .approvalPolicy(.askAlways, raw: nil, reviewer: .user))

        let first = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(), on: first)
        _ = try await pollSnapshot(of: harness.coordinator) {
            self.pendingApproval(in: $0)?.responseCapability == .writeBack
        }
        #expect(await harness.probe.closed.isEmpty)

        let duplicate = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(), on: duplicate)
        try #require(await eventuallyHolds { await harness.probe.closed == [duplicate] })
        #expect(await harness.probe.closed == [duplicate])

        // The route still belongs to the first connection: submitting reaches the transport once.
        let snapshot = await harness.coordinator.latestSnapshot()
        let approval = try #require(pendingApproval(in: snapshot))
        try await harness.coordinator.submit(
            ApprovalSubmission(request: approval, decision: .approve)
        )
        #expect(await harness.probe.responses.count == 1)
        #expect(await harness.probe.closed.contains(duplicate))
        #expect(harness.yieldEvents.all.isEmpty)
    }

    /// Nothing reports the end of an interrupted subagent, so a card waiting for its request could wait forever.
    @Test func aCodexSubagentPermissionRequestLeavesTheCardWorking() async throws {
        let harness = await makeHarness()
        await seedCodexSession(in: harness.coordinator, policy: .approvalPolicy(.askAlways, raw: nil, reviewer: .user))
        await harness.coordinator.ingest([AgentObservation(
            sessionID: sessionID, occurredAt: baseTime.addingTimeInterval(5), observedAt: baseTime.addingTimeInterval(5),
            evidence: .directEvent,
            payload: .turn(turnKey: "agent-1", parentTurnKey: "turn-1", observation: .started(TurnStartObservation()))
        )])

        let connection = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(agentID: "agent-1"), on: connection)

        try #require(await eventuallyHolds { await harness.probe.closed == [connection] })
        #expect(await harness.probe.responses.isEmpty, "released without a decision")
        let snapshot = await harness.coordinator.latestSnapshot()
        #expect(snapshot?.presences[sessionID]?.status == .working)
    }

    /// A terminal shows no dialog while a background subagent's hook blocks, so a request no card takes must not hold it.
    @Test(.bug(id: "unshown-approval-hook-stays-blocked", "A request refused by an ended turn left Claude waiting unseen"))
    func aTerminalSubagentsApprovalAfterItsParentCompletedIsReleasedWithoutADecision() async throws {
        let harness = await makeHarness()
        await seedClaudeSession(in: harness.coordinator, mode: "default")
        await harness.coordinator.ingest([
            AgentObservation(
                sessionID: claudeSessionID,
                occurredAt: baseTime.addingTimeInterval(4), observedAt: baseTime.addingTimeInterval(4),
                evidence: .directEvent,
                payload: .turn(turnKey: "agent-1", parentTurnKey: "turn-1", observation: .started(TurnStartObservation()))
            ),
            AgentObservation(
                sessionID: claudeSessionID,
                occurredAt: baseTime.addingTimeInterval(5), observedAt: baseTime.addingTimeInterval(5),
                evidence: .directEvent,
                payload: .turn(turnKey: "turn-1", parentTurnKey: nil,
                    observation: .completed(TurnCompletionObservation(text: "done")))
            ),
        ])

        let connection = HookTransportConnectionID()
        harness.probe.emit(claudePermissionFrame(mode: "default", agentID: "agent-1"), on: connection)

        try #require(await eventuallyHolds { await harness.probe.closed == [connection] })
        #expect(await harness.probe.responses.isEmpty, "released without a decision")
        let snapshot = await harness.coordinator.latestSnapshot()
        #expect(snapshot?.presences[claudeSessionID]?.status == .completed)
    }

    @Test func yieldedApprovalNeverCreatesCardAtTurnCompletion() async throws {
        // A yielded card must not become a ghost card: after codex's own flow decides, the rollout turn terminal state closes the loop as usual.
        let harness = await makeHarness()
        await seedCodexSession(
            in: harness.coordinator,
            policy: .approvalPolicy(
                .autoAll,
                raw: RawApprovalPolicy(approvalPolicy: "never", sandboxPolicy: "danger-full-access"),
                reviewer: .unknown
            )
        )

        let connection = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(), on: connection)
        try #require(await eventuallyHolds { await harness.probe.closed == [connection] })

        await harness.coordinator.ingest([
            AgentObservation(
                sessionID: sessionID,
                occurredAt: baseTime.addingTimeInterval(50),
                observedAt: baseTime.addingTimeInterval(50),
                evidence: .persistedRecord,
                payload: .turn(
                    turnKey: "turn-1",
                    parentTurnKey: nil,
                    observation: .completed(TurnCompletionObservation(text: "done"))
                )
            )
        ])

        #expect(userInput(in: await harness.coordinator.latestSnapshot(), sessionID: sessionID) == nil)
    }

    @Test(.bug(id: "docs/pitfalls/codex-screen-offline.md", "an absent Screen must not delay native approval"),
          arguments: [SessionSurface.gui, .cli])
    func offlineScreenLeavesManualApprovalWithCodex(surface: SessionSurface) async throws {
        let harness = await makeHarness()
        await harness.ingress.setScreenInputAvailable(false)
        await seedCodexSession(in: harness.coordinator,
            policy: .approvalPolicy(.askAlways, raw: nil, reviewer: .user), surface: surface)
        let connection = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(), on: connection)
        try #require(await eventuallyHolds { await harness.probe.closed == [connection] })
        #expect(await harness.probe.responses.isEmpty)
        #expect(pendingApproval(in: await harness.coordinator.latestSnapshot()) == nil)
    }

    @Test(arguments: [SessionSurface.gui, .cli], [true, false])
    func disconnectOrTimeoutReturnsApprovalToCodexAndRejectsStaleClicks(
        surface: SessionSurface, disconnect: Bool
    ) async throws {
        let harness = await makeHarness(window: disconnect ? .seconds(60) : .milliseconds(500))
        await seedCodexSession(in: harness.coordinator,
            policy: .approvalPolicy(.autoWithExceptions, raw: nil, reviewer: .user), surface: surface)
        let connection = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(), on: connection)
        let initial = try await pollSnapshot(of: harness.coordinator) {
            pendingApproval(in: $0)?.responseCapability == .writeBack
        }
        let stale = try #require(pendingApproval(in: initial))
        if disconnect { await harness.ingress.setScreenInputAvailable(false) }
        try #require(await eventuallyHolds { await harness.probe.closed == [connection] })
        _ = try await pollSnapshot(of: harness.coordinator) {
            pendingApproval(in: $0)?.responseCapability == .sourceOnly
        }
        await #expect(throws: UserInputWritebackError.routeUnavailable) {
            try await harness.coordinator.submit(ApprovalSubmission(request: stale, decision: .approve))
        }
        #expect(await harness.probe.responses.isEmpty)
    }

    @Test(.bug(id: "claude-manual-approval-lost-to-older-bypass-sweep"), arguments: [true, false])
    func releasingOneRelayKeepsTheOtherApprovalInTheSameTurnAnswerable(byTimeout: Bool) async throws {
        let probe = HookTransportProbe()
        let runtime = AgentWritebackCoordinator(transport: probe)
        let turn = TurnID(sessionID: sessionID, turnKey: "turn")
        let first = UserInputID(turnID: turn, kind: .approval, requestKey: "first")
        let second = UserInputID(turnID: turn, kind: .approval, requestKey: "second")
        let expiring = HookTransportConnectionID()
        #expect(await runtime.registerBatch([first], on: expiring))
        #expect(await runtime.registerBatch([second], on: HookTransportConnectionID()))
        let released = await runtime.yieldHookApprovals(byTimeout ? [first, second] : [first], on: byTimeout ? expiring : nil)
        #expect(released == [first])
        let request = ApprovalRequest(id: second, requestedAt: baseTime, toolActivityKey: "second",
            responseCapability: .writeBack, prompt: ApprovalPrompt(operation: .shell(command: "echo hi")))
        try await runtime.submit(ApprovalSubmission(request: request, decision: .approve))
        #expect(await probe.responses.count == 1)
        #expect(await probe.closed == [expiring])
    }

    enum IneligibleSession: Sendable, CaseIterable {
        case cliUnknownPolicy
        case guiUnknownPolicy
        case guiAutoReviewReviewer
        case guiUnknownReviewer
        case unknownSurface

        var policy: SessionObservation {
            switch self {
            case .guiUnknownPolicy, .cliUnknownPolicy:
                return .approvalPolicy(.unknown, raw: nil, reviewer: .user)
            case .guiAutoReviewReviewer:
                return .approvalPolicy(.autoWithExceptions, raw: nil, reviewer: .autoReview)
            case .guiUnknownReviewer:
                return .approvalPolicy(.autoWithExceptions, raw: nil, reviewer: .unknown)
            case .unknownSurface:
                return .approvalPolicy(.askAlways, raw: nil, reviewer: .user)
            }
        }

        var surface: SessionSurface {
            if case .cliUnknownPolicy = self { return .cli }
            if case .unknownSurface = self { return .unknown }
            return .gui
        }
    }

    @Test(arguments: IneligibleSession.allCases)
    func ineligibleSessionYieldsWithoutCard(row: IneligibleSession) async throws {
        let harness = await makeHarness()
        await seedCodexSession(
            in: harness.coordinator,
            policy: row.policy,
            surface: row.surface
        )
        let connection = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(), on: connection)
        try #require(await eventuallyHolds { await harness.probe.closed == [connection] })
        #expect(pendingApproval(in: await harness.coordinator.latestSnapshot()) == nil)
        #expect(await harness.probe.responses.isEmpty)
        try #require(await eventuallyHolds { harness.yieldEvents.all.count == 1 })
        #expect(harness.yieldEvents.all.first?.surface == row.surface)
    }

    @Test func switchingToAutoReleasesPendingHookAndBackToManualOnlyAffectsNewRequests() async throws {
        let harness = await makeHarness()
        await seedCodexSession(in: harness.coordinator, policy: .approvalPolicy(.askAlways, raw: nil, reviewer: .user))
        let first = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(), on: first)
        _ = try await pollSnapshot(of: harness.coordinator) { pendingApproval(in: $0) != nil }
        await harness.coordinator.ingest([AgentObservation(
            sessionID: sessionID, occurredAt: baseTime.addingTimeInterval(20), observedAt: baseTime.addingTimeInterval(20),
            evidence: .persistedRecord,
            payload: .session(.approvalPolicy(.autoWithExceptions, raw: nil, reviewer: .autoReview)),
            orderingStream: .approvalPolicy
        )])
        try #require(await eventuallyHolds { await harness.probe.closed == [first] })
        _ = try await pollSnapshot(of: harness.coordinator) { pendingApproval(in: $0) == nil }
        #expect(await harness.probe.responses.isEmpty)
        await harness.coordinator.ingest([AgentObservation(
            sessionID: sessionID, occurredAt: baseTime.addingTimeInterval(30), observedAt: baseTime.addingTimeInterval(30),
            evidence: .persistedRecord,
            payload: .session(.approvalPolicy(.autoWithExceptions, raw: nil, reviewer: .user)),
            orderingStream: .approvalPolicy
        )])
        let second = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(frameID: "new-manual"), on: second)
        let snapshot = try await pollSnapshot(of: harness.coordinator) { pendingApproval(in: $0)?.id.requestKey == "unbound:new-manual" }
        #expect(pendingApproval(in: snapshot)?.responseCapability == .writeBack)
        #expect(await harness.probe.closed == [first])
    }

    @Test func onlyAConnectionAcceptedDuringTheCurrentConsentCanOfferAnApproval() async throws {
        let harness = await makeHarness()
        let first = AgentMonitoringActivation()
        await harness.coordinator.beginMonitoring(.codex, activation: first)
        await seedCodexSession(in: harness.coordinator, policy: KeepsWriteBackCard.humanReview.policy)
        let queued = HookTransportConnectionID()
        first.invalidate()
        let denied = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(frameID: "disabled"), on: denied)
        try #require(await eventuallyHolds { await harness.probe.closed == [denied] })

        await harness.coordinator.beginMonitoring(.codex, activation: AgentMonitoringActivation())
        harness.probe.emit(codexPermissionFrame(frameID: "queued"), on: queued)
        try #require(await eventuallyHolds { await harness.probe.closed == [denied, queued] })
        #expect(pendingApproval(in: await harness.coordinator.latestSnapshot()) == nil)
        #expect(await harness.probe.responses.isEmpty)

        harness.probe.emit(codexPermissionFrame(frameID: "fresh"), on: HookTransportConnectionID())
        _ = try await pollSnapshot(of: harness.coordinator) {
            pendingApproval(in: $0)?.id.requestKey == "unbound:fresh"
        }
        await harness.ingress.shutdown()
        await harness.coordinator.shutdown()
    }

    @Test func aLateReplyCannotResolveARequestAfterMonitoringResumes() async throws {
        let harness = await makeHarness()
        let first = AgentMonitoringActivation()
        await harness.coordinator.beginMonitoring(.codex, activation: first)
        await seedCodexSession(in: harness.coordinator, policy: KeepsWriteBackCard.humanReview.policy)
        let connection = HookTransportConnectionID()
        harness.probe.emit(codexPermissionFrame(), on: connection)
        let snapshot = try await pollSnapshot(of: harness.coordinator) {
            pendingApproval(in: $0)?.responseCapability == .writeBack
        }
        let request = try #require(pendingApproval(in: snapshot))
        let submission = try ApprovalSubmission(request: request, decision: .approve)
        await harness.probe.holdResponses()
        let sending = Task { try await harness.coordinator.submit(submission) }
        try #require(await eventuallyHolds { await harness.probe.responses.count == 1 })
        first.invalidate()
        let released = await harness.ingress.deactivate()
        await harness.coordinator.invalidateRoutes(released)
        await harness.coordinator.beginMonitoring(.codex, activation: AgentMonitoringActivation())
        await harness.ingress.attach(harness.probe)
        await harness.probe.releaseResponse()
        await #expect(throws: UserInputWritebackError.routeUnavailable) { try await sending.value }
        let resumed = await harness.coordinator.latestSnapshot()
        #expect(pendingApproval(in: resumed)?.responseCapability == .sourceOnly)
        #expect(await harness.probe.closed == [connection])
        #expect(await harness.probe.responses.count == 1)
        await harness.ingress.shutdown()
        await harness.coordinator.shutdown()
    }

    @Test func anOldSubmissionCannotWriteToAFreshRelayWithTheSameRequestID() async throws {
        let probe = HookTransportProbe()
        let runtime = AgentWritebackCoordinator(transport: probe)
        let id = UserInputID(turnID: TurnID(sessionID: sessionID, turnKey: "turn-1"), kind: .approval, requestKey: "tool")
        let request = ApprovalRequest(
            id: id, requestedAt: baseTime, toolActivityKey: "tool", responseCapability: .writeBack,
            prompt: ApprovalPrompt(operation: .shell(command: "echo hi")))
        let submission = try ApprovalSubmission(request: request, decision: .approve)
        let expired = AgentMonitoringActivation()
        expired.invalidate()
        #expect(await runtime.registerBatch([id], on: HookTransportConnectionID()))
        await #expect(throws: UserInputWritebackError.routeUnavailable) {
            try await runtime.submit(submission, activation: expired)
        }
        #expect(await probe.responses.isEmpty)
        try await runtime.submit(submission, activation: AgentMonitoringActivation())
        #expect(await probe.responses.count == 1)
        await runtime.drain(requestIDs: [id])
    }

    /// Every agent whose lane can yield: Codex and Claude.
    @Test(arguments: [AgentProduct.codex, .claudeCode])
    func submissionAlreadyInFlightWinsOverModeChangeAndDuplicateClick(product: AgentProduct) async throws {
        let sessionID = SessionID(product: product, productSessionID: "in-flight")
        let probe = HookTransportProbe()
        await probe.holdResponses()
        let runtime = AgentWritebackCoordinator(transport: probe)
        let id = UserInputID(turnID: TurnID(sessionID: sessionID, turnKey: "turn-1"), kind: .approval, requestKey: "tool")
        let request = ApprovalRequest(id: id, requestedAt: baseTime, toolActivityKey: "tool", responseCapability: .writeBack, prompt: ApprovalPrompt(operation: .shell(command: "echo hi")))
        let submission = try ApprovalSubmission(request: request, decision: .approve)
        let connection = HookTransportConnectionID()
        #expect(await runtime.registerBatch([id], on: connection))
        let send = Task { try await runtime.submit(submission) }
        try #require(await eventuallyHolds { await probe.responses.count == 1 })
        #expect(await runtime.yieldHookApprovals([id]).isEmpty)
        await #expect(throws: UserInputWritebackError.routeUnavailable) { try await runtime.submit(submission) }
        #expect(await probe.closed.isEmpty)
        await probe.releaseResponse()
        try await send.value
        #expect(await runtime.yieldHookApprovals([id]).isEmpty)
        await runtime.drain(requestIDs: [id])
        #expect(await probe.closed == [connection])
        #expect(await probe.responses.count == 1)
    }

    // MARK: - Harness

    private struct Harness {
        let coordinator: AgentMonitorCoordinator
        let probe: HookTransportProbe
        let ingress: AgentMonitorBridgeIngress
        let yieldEvents: HookLaneYieldEventBox
    }

    private func makeHarness(window: Duration = .seconds(60)) async -> Harness {
        let probe = HookTransportProbe()
        let runtime = AgentWritebackCoordinator(
            transport: probe
        )
        let coordinator = AgentMonitorCoordinator(
            drainPort: runtime,
            completionPort: CompletionJumpPortSpy(),
            writebackPort: runtime,
            jumpPort: CompletionJumpPortSpy()
        )
        let ingress = AgentMonitorBridgeIngress(
            routeRuntime: runtime,
            lanes: [
                .codex: HookLaneConfiguration(
                    adapter: CodexObservationAdapter.self,
                    policy: .codex(window: window),
                    pairingMechanisms: [.toolPermission]
                ),
                .claudeCode: HookLaneConfiguration(
                    adapter: ClaudeObservationAdapter.self,
                    policy: .claudeCode(),
                    pairingMechanisms: [.toolPermission]
                ),
            ]
        )
        await ingress.setScreenInputAvailable(true)
        await ingress.attach(coordinator)
        await ingress.attach(probe)

        let yieldEvents = HookLaneYieldEventBox()
        let collector = Task { [ingress] in
            let stream = await ingress.yieldEvents
            for await event in stream {
                yieldEvents.append(event)
            }
        }
        _ = collector

        return Harness(coordinator: coordinator, probe: probe, ingress: ingress, yieldEvents: yieldEvents)
    }

    /// Session seed isomorphic to rollout lane products: started + turn + policy snapshot + attribution + alive.
    /// `policy` nil means no policy is cast (tier unknown); `surface` defaults to `.cli` (the terminal-bound
    /// session baseline, the hook card stays as before), `.unknown` means no attribution is cast (pre-registration race window).
    private func seedCodexSession(
        in coordinator: AgentMonitorCoordinator,
        policy: SessionObservation?,
        surface: SessionSurface = .cli
    ) async {
        var observations = [
            AgentObservation(
                sessionID: sessionID, occurredAt: baseTime, observedAt: baseTime,
                evidence: .persistedRecord, payload: .session(.started)
            ),
            AgentObservation(
                sessionID: sessionID,
                occurredAt: baseTime.addingTimeInterval(1),
                observedAt: baseTime.addingTimeInterval(1),
                evidence: .persistedRecord,
                payload: .turn(
                    turnKey: "turn-1", parentTurnKey: nil,
                    observation: .started(TurnStartObservation())
                )
            ),
        ]
        if let policy {
            observations.append(
                AgentObservation(
                    sessionID: sessionID,
                    occurredAt: baseTime.addingTimeInterval(2),
                    observedAt: baseTime.addingTimeInterval(2),
                    evidence: .persistedRecord,
                    payload: .session(policy),
                    orderingStream: .approvalPolicy
                )
            )
        }
        if surface != .unknown {
            observations.append(
                AgentObservation(
                    sessionID: sessionID,
                    occurredAt: baseTime.addingTimeInterval(2.5),
                    observedAt: baseTime.addingTimeInterval(2.5),
                    evidence: .persistedRecord,
                    payload: .session(.surface(surface))
                )
            )
        }
        await coordinator.ingest(observations)
        await coordinator.ingest(SessionLivenessBatch(
            facts: [SessionLivenessEvidence(
                sessionID: sessionID,
                liveness: .alive(AgentProcessIdentity(pid: 7001, launchTime: nil, kind: .guiApp),
                                 reliability: .authoritative))],
            checkedAt: baseTime.addingTimeInterval(3), activation: AgentMonitoringActivation()))
    }

    /// claude session seed in one permission mode; `surface` `.unknown` casts no attribution, as for a terminal session.
    private func seedClaudeSession(
        in coordinator: AgentMonitorCoordinator,
        mode: String,
        surface: SessionSurface = .unknown,
        target: SessionID? = nil
    ) async {
        let claudeSessionID = target ?? self.claudeSessionID
        var observations = [
            AgentObservation(
                sessionID: claudeSessionID, occurredAt: baseTime, observedAt: baseTime,
                evidence: .directEvent, payload: .session(.started)
            ),
            AgentObservation(
                sessionID: claudeSessionID,
                occurredAt: baseTime.addingTimeInterval(1),
                observedAt: baseTime.addingTimeInterval(1),
                evidence: .directEvent,
                payload: .session(.approvalPolicy(
                    ClaudeObservationAdapter.approvalMode(permissionMode: mode),
                    raw: RawApprovalPolicy(approvalPolicy: mode),
                    reviewer: .unknown
                ))
            ),
            AgentObservation(
                sessionID: claudeSessionID,
                occurredAt: baseTime.addingTimeInterval(2),
                observedAt: baseTime.addingTimeInterval(2),
                evidence: .directEvent,
                payload: .turn(
                    turnKey: "turn-1", parentTurnKey: nil,
                    observation: .started(TurnStartObservation())
                )
            ),
        ]
        if surface != .unknown {
            observations.append(AgentObservation(
                sessionID: claudeSessionID,
                occurredAt: baseTime.addingTimeInterval(2.5),
                observedAt: baseTime.addingTimeInterval(2.5),
                evidence: .persistedRecord,
                payload: .session(.surface(surface))
            ))
        }
        await coordinator.ingest(observations)
        await coordinator.ingest(SessionLivenessBatch(
            facts: [SessionLivenessEvidence(
                sessionID: claudeSessionID,
                liveness: .alive(AgentProcessIdentity(pid: 7001, launchTime: nil, kind: .guiApp),
                                 reliability: .authoritative))],
            checkedAt: baseTime.addingTimeInterval(3), activation: AgentMonitoringActivation()))
    }

    // MARK: - Frame builders

    private func codexPermissionFrame(
        frameID: String = "codex-perm-1",
        deliveryMode: DeliveryMode = .blocking,
        desktop: Bool = false,
        agentID: String? = nil
    ) -> HookIngestFrame {
        let subagent = agentID.map { #""agent_id": "\#($0)","# } ?? ""
        let payload = """
        {
          "hook_event_name": "PermissionRequest",
          \(subagent)
          "session_id": "conv-1",
          "transcript_path": "/tmp/rollout-conv-1.jsonl",
          "turn_id": "turn-1",
          "tool_name": "Bash",
          "tool_input": {"command": "echo hi", "description": "run echo"}
        }
        """
        return HookIngestFrame(
            provider: .codex,
            frameID: frameID,
            payload: Data(payload.utf8),
            context: desktop ? HookInvocationContext(
                bundleIdentifier: "com.openai.codex", capturedAt: baseTime.addingTimeInterval(10),
                cwd: "/tmp", parentPid: nil, termProgram: nil, termSessionId: nil, tmuxPane: nil, tty: nil
            ) : context(at: baseTime.addingTimeInterval(10)),
            deliveryMode: deliveryMode,
            observedAt: baseTime.addingTimeInterval(10)
        )
    }

    private func claudePermissionFrame(
        mode: String,
        session: String = "claude-1",
        key: String = "claude-perm-1",
        seconds: TimeInterval = 10,
        agentID: String? = nil,
        tool: String = "Bash",
        input: String = #"{"command": "echo claude", "description": "run echo"}"#
    ) -> HookIngestFrame {
        let subagent = agentID.map { #""agent_id": "\#($0)","# } ?? ""
        let payload = """
        {
          "hook_event_name": "PermissionRequest",
          \(subagent)
          "session_id": "\(session)",
          "transcript_path": "/tmp/claude-1.jsonl",
          "prompt_id": "turn-1",
          "permission_mode": "\(mode)",
          "tool_name": "\(tool)",
          "tool_input": \(input)
        }
        """
        return HookIngestFrame(
            provider: .claudeCode,
            frameID: key,
            payload: Data(payload.utf8),
            context: context(at: baseTime.addingTimeInterval(seconds)),
            deliveryMode: .blocking,
            observedAt: baseTime.addingTimeInterval(seconds)
        )
    }

    private func context(at capturedAt: Date) -> HookInvocationContext {
        HookInvocationContext(
            bundleIdentifier: nil,
            capturedAt: capturedAt,
            cwd: "/tmp",
            parentPid: nil,
            termProgram: nil,
            termSessionId: nil,
            tmuxPane: nil,
            tty: nil
        )
    }

    // MARK: - Snapshot walking

    private func pendingApproval(
        in snapshot: AgentMonitorSnapshot?,
        sessionID: SessionID? = nil
    ) -> ApprovalRequest? {
        if case .approval(let request)? = pendingUserInput(in: snapshot, sessionID: sessionID ?? self.sessionID)?.request {
            return request
        }
        return nil
    }

    private func userInput(
        in snapshot: AgentMonitorSnapshot?,
        sessionID: SessionID
    ) -> UserInputActivity? {
        guard let presence = snapshot?.presences[sessionID] else { return nil }
        for (_, turn) in presence.turns {
            for activity in turn.activityLog.activities {
                guard case .userInput(let input) = activity else { continue }
                return input
            }
        }
        return nil
    }

    private func pendingUserInput(
        in snapshot: AgentMonitorSnapshot?,
        sessionID: SessionID
    ) -> UserInputActivity? {
        guard let presence = snapshot?.presences[sessionID] else { return nil }
        for (_, turn) in presence.turns {
            for activity in turn.activityLog.activities {
                guard case .userInput(let input) = activity, input.isPending else { continue }
                return input
            }
        }
        return nil
    }

    private func latestSnapshot(
        of coordinator: AgentMonitorCoordinator
    ) async -> AgentMonitorSnapshot? {
        let stream = await coordinator.makeSnapshotStream()
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }

    /// The coordinator's latest snapshot, once it satisfies `predicate`; throws when none does within the wait.
    /// Each subscription replays the latest snapshot, so what is returned is read once more after the wait.
    private func pollSnapshot(
        of coordinator: AgentMonitorCoordinator,
        until predicate: @escaping @Sendable (AgentMonitorSnapshot) -> Bool
    ) async throws -> AgentMonitorSnapshot {
        try #require(await eventuallyHolds {
            await self.latestSnapshot(of: coordinator).map(predicate) ?? false
        })
        return try #require(await latestSnapshot(of: coordinator))
    }
}
