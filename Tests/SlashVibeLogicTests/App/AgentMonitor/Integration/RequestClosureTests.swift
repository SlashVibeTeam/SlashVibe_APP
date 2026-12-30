import Foundation
import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
@testable import SlashVibeInfrastructure
import Testing

/// A request that is over stops the card waiting, and only that one (design/reduction.md "Requests" and "Session").
/// Waiting comes from the pending requests of the current main turn and of the subagent turns still running, so a request
/// that outlives its tool, its dialog, its turn or its session keeps the card waiting for nobody, and one dropped with
/// another turn leaves the Agent waiting unseen.
///
/// Entry: each agent's own records — Claude transcript lines, hook frames and registry entries, Codex rollout lines,
/// OpenCode events — through its parser, adapter or ingress. Exit: the status or card the reduced session gives the
/// device.
@Suite struct RequestClosureTests {

    private static let now = Date(timeIntervalSince1970: 1_783_000_000)
    private static let turnKey = "p1"
    private static let claude = SessionID(product: .claudeCode, productSessionID: "claude-session")

    // MARK: - Claude

    @Test(.bug(id: "declined-claude-question-stays-waiting", "A declined question kept the card waiting until the turn ended"))
    func aDeclinedClaudeQuestionStopsWaitingWhileTheTurnGoesOn() throws {
        var session = Session(id: Self.claude)
        session.read(transcript: Self.prompt(at: 0))
        session.read(transcript: Self.toolUse(
            "toolu_ask", "AskUserQuestion",
            Self.questionInput,
            at: 1))
        #expect(try session.card().boardState == .input)

        session.read(transcript: Self.toolError("toolu_ask", at: 2))
        session.read(transcript: Self.toolUse("toolu_read", "Read", #"{"file_path":"/tmp/proj/a.txt"}"#, at: 3))

        let card = try session.card()
        #expect(card.boardState == .run)
        #expect(card.interaction?.options.isEmpty != false, "the declined question is no longer offered")
    }

    @Test(.bug(id: "rejected-claude-plan-stays-waiting", "A plan rejected with feedback kept waiting and hid the next plan"))
    func aRejectedClaudePlanGivesWayToTheNextOne() throws {
        var session = Session(id: Self.claude)
        session.read(transcript: Self.prompt(at: 0))
        try session.requestPlan("toolu_first", at: 1)
        #expect(session.status == .needsApproval)

        session.read(transcript: Self.toolError("toolu_first", at: 2))
        #expect(session.status == .working)

        try session.requestPlan("toolu_second", at: 3)
        #expect(session.pendingRequestKeys == ["toolu_second"], "the card shows the plan that is open now")

        try session.receive(Self.hookFrame("PostToolUse", tool: "ExitPlanMode", id: "toolu_second"), at: 4)
        session.read(transcript: Self.endTurn(at: 5))
        #expect(session.status == .completed)
    }

    /// The Stop can be read before the tool result, and a completed turn keeps its plan approvals.
    @Test
    func aPlanRejectedAsTheTurnCompletesStopsWaitingOnceTheResultIsRead() throws {
        var session = Session(id: Self.claude)
        session.read(transcript: Self.prompt(at: 0))
        try session.requestPlan("toolu_first", at: 1)
        session.read(transcript: Self.endTurn(at: 3))
        #expect(session.status == .needsApproval)

        session.read(transcript: Self.toolError("toolu_first", at: 2))

        #expect(session.status == .completed)
    }

    @Test
    func anApprovalKeepsWaitingWhenAParallelToolEnds() throws {
        var session = Session(id: Self.claude)
        session.read(transcript: Self.prompt(at: 0))
        try session.requestCommand("first", id: "toolu_first", at: 1)
        try session.requestCommand("second", id: "toolu_second", at: 2)
        // The transcript records the second call again, after its hook did; a repeated start ends nothing.
        session.read(transcript: Self.toolUse("toolu_second", "Bash", #"{"command":"second"}"#, at: 2))

        try session.receive(Self.hookFrame("PostToolUse", tool: "Bash", id: "toolu_first",
                                           input: #"{"command":"first"}"#), at: 3)

        #expect(session.status == .needsApproval)
        #expect(session.pendingRequestKeys == ["toolu_second"])
    }

    @Test(.bug(id: "approved-claude-command-stays-waiting", "A command approved on the Mac kept waiting until it finished"))
    func anApprovalAnsweredOnTheMacStopsWaitingWhileTheCommandRuns() async throws {
        let world = try await ClaudeReadLayerWorld.make(registryLivePIDs: { [6001] }, clock: { Self.now }) { dirs in
            _ = try ClaudeReadLayerWorld.writeTranscript(
                dirs: dirs, name: Self.claude.productSessionID, lines: [Self.prompt(at: 0)], modifiedAt: Self.now)
            try Self.writeRegistry(dirs, status: "busy", at: 0)
        }
        defer { Task { await world.teardown() } }
        var session = Session(id: Self.claude)
        session.apply(await world.flatBatches())
        world.tickTails()
        session.apply(await world.flatBatches())
        try session.requestCommand("make", id: "toolu_make", at: 2)

        // The process writes `waiting` as the dialog opens, just before it runs the hook.
        try Self.writeRegistry(world.dirs, status: "waiting", at: 1.9)
        await world.registrySource.reconcile()
        session.apply(await world.flatBatches())
        #expect(session.status == .needsApproval)

        try Self.writeRegistry(world.dirs, status: "busy", at: 3)
        try #require(await eventuallyHolds {
            await world.registrySource.reconcile()
            return await world.recorder.all().joined().contains(where: Self.saysDialogsClosed)
        })
        session.apply(await world.flatBatches())

        #expect(try session.card().boardState == .run)
        #expect(session.drainedRequestKeys == ["toolu_make"])
        await world.registrySource.reconcile()
        #expect(await world.flatBatches().contains(where: Self.saysDialogsClosed) == false,
                "a re-delivered entry says nothing new")
    }

    @Test(.bug(id: "claude-registry-status-in-public-log", "A new registry status appeared verbatim in a public warning"))
    func unknownRegistryStatusesKeepTheirTextOutOfWarningsAndLeaveTheApprovalWaiting() async throws {
        let logs = LogCapture()
        let world = try await ClaudeReadLayerWorld.make(
            registryLivePIDs: { [6001] }, registryStatusLog: logs.handler, clock: { Self.now }
        ) { dirs in
            _ = try ClaudeReadLayerWorld.writeTranscript(
                dirs: dirs, name: Self.claude.productSessionID, lines: [Self.prompt(at: 0)], modifiedAt: Self.now)
            try Self.writeRegistry(dirs, status: "waiting", at: 1)
        }
        defer { Task { await world.teardown() } }
        var session = Session(id: Self.claude)
        session.apply(await world.flatBatches())
        world.tickTails()
        session.apply(await world.flatBatches())
        try session.requestCommand("make", id: "toolu_make", at: 2)
        try #require(session.status == .needsApproval)

        let statuses = ["PRIVATE-STATUS-ONE", "PRIVATE-STATUS-TWO"]
        for (index, status) in statuses.enumerated() {
            try Self.writeRegistry(world.dirs, status: status, at: 3 + Double(index))
            try #require(await eventuallyHolds("the registry reads the new status") {
                await world.registrySource.reconcile()
                return await world.registrySource.rawSnapshot().value?.first?.status == status
            })
            session.apply(await world.flatBatches())
        }

        let warnings = logs.all().filter { $0.level == .warning }.map(\.message)
        #expect(warnings.count == 1)
        #expect(warnings.first?.contains("unknown status") == true)
        #expect(logs.messages().allSatisfy { !$0.contains("PRIVATE-STATUS") })
        #expect(try session.card().boardState == .approve)
        #expect(session.pendingRequestKeys == ["toolu_make"])
    }

    /// A question or plan can be recorded before its own dialog opens, and an approval asked after the status changed
    /// still has its dialog open.
    @Test
    func aClosedDialogLeavesQuestionsPlansAndLaterApprovalsWaiting() throws {
        var session = Session(id: Self.claude)
        session.read(transcript: Self.prompt(at: 0))
        session.read(transcript: Self.toolUse(
            "toolu_ask", "AskUserQuestion",
            Self.questionInput,
            at: 1))
        try session.requestPlan("toolu_plan", at: 2)
        try session.requestCommand("make", id: "toolu_make", at: 10)

        session.persisted(.approvalDialogsClosed, at: 5)

        #expect(session.pendingRequestKeys == ["toolu_ask", "toolu_plan", "toolu_make"])
    }

    private static func writeRegistry(
        _ dirs: ClaudeReadLayerFixtureDirs, status: String, at offset: TimeInterval
    ) throws {
        try ClaudeReadLayerWorld.writeRegistryEntry(
            dirs: dirs, pid: 6001, sessionID: claude.productSessionID, entrypoint: "claude-desktop",
            startedAt: now.addingTimeInterval(-60), status: status, statusUpdatedAt: now.addingTimeInterval(offset))
    }

    private static func saysDialogsClosed(_ observation: AgentObservation) -> Bool {
        if case .session(.approvalDialogsClosed) = observation.payload { return true }
        return false
    }

    // MARK: - Claude subagents

    private static let subagent = "agent-1"
    private static let nextPrompt = "p2"

    /// The `Agent` tool returns at once, so the parent's turn usually completes before its subagent asks.
    @Test(.bug(id: "claude-subagent-approval-hidden", "A subagent waited for an approval while the card showed the turn done"),
          arguments: [true, false])
    func aDesktopSubagentsApprovalIsOfferedOnceTheParentTurnHasCompleted(askedBeforeCompletion: Bool) throws {
        var session = try Session.withSubagent()
        if askedBeforeCompletion {
            try session.requestCommand("make", id: "toolu_make", at: 2, agent: Self.subagent)
        }
        try session.receive(Self.eventFrame("Stop"), at: 3)
        if !askedBeforeCompletion {
            try session.requestCommand("make", id: "toolu_make", at: 4, agent: Self.subagent)
        }

        let card = try session.card()
        #expect(card.boardState == .approve)
        #expect(card.interaction?.options.map(\.label) == ["Allow", "Deny"])
    }

    /// A subagent's frames carry the session's current prompt, not the one that spawned it.
    @Test(.bug(id: "claude-subagent-approval-lost-to-new-prompt", "A new prompt dismissed what a subagent still asked"))
    func aDesktopSubagentsApprovalKeepsWaitingThroughTheNextPromptUntilItsToolEnds() throws {
        var session = try Session.withSubagent()
        try session.requestCommand("make", id: "toolu_make", at: 2, agent: Self.subagent)
        try session.receive(Self.eventFrame("Stop"), at: 3)
        try session.receive(Self.eventFrame("UserPromptSubmit", prompt: Self.nextPrompt), at: 4)
        #expect(session.status == .needsApproval)

        try session.receive(Self.hookFrame("PostToolUse", tool: "Bash", id: "toolu_make", input: #"{"command":"make"}"#,
                                           agent: Self.subagent, prompt: Self.nextPrompt), at: 5)

        #expect(session.status == .working)
        #expect(session.pendingRequestKeys.isEmpty)
    }

    /// The app can start while a subagent runs: the transcript gives it the parent's turn, and `SubagentStart` is not resent.
    @Test
    func aDesktopSubagentsApprovalIsOfferedThoughItsStartWasNeverReceived() throws {
        var session = Session(id: Self.claude, surface: .desktopApp)
        session.read(transcript: Self.prompt(at: 0))
        session.read(transcript: Self.endTurn(at: 1))

        try session.requestCommand("make", id: "toolu_make", at: 2, agent: Self.subagent)

        let card = try session.card()
        #expect(card.boardState == .approve)
        #expect(card.interaction?.options.map(\.label) == ["Allow", "Deny"])
    }

    /// A shell in the desktop app's terminal panel inherits the app's bundle identifier; a `claude` typed there is a
    /// terminal one.
    @Test
    func aSubagentInTheDesktopTerminalPanelLeavesNoApprovalOnTheCardOnceTheParentTurnHasCompleted() throws {
        var session = try Session.withSubagent(surface: .desktopTerminalPanel)
        try session.receive(Self.eventFrame("Stop"), at: 2)

        try session.requestCommand("make", id: "toolu_make", at: 3, agent: Self.subagent)

        #expect(try session.card().boardState == .check)
        #expect(session.pendingRequestKeys.isEmpty, "the ended turn takes no request")
    }

    enum SubagentEnding: CaseIterable, Sendable {
        case completed
        case failed
        case interrupted
    }

    @Test(.bug(id: "claude-subagent-approval-hidden"), arguments: SubagentEnding.allCases)
    func nothingIsLeftToApproveOnceADesktopSubagentHasEnded(_ ending: SubagentEnding) throws {
        var session = try Session.withSubagent()
        try session.receive(Self.eventFrame("Stop"), at: 2)
        try session.requestCommand("make", id: "toolu_make", at: 3, agent: Self.subagent)
        #expect(session.status == .needsApproval)

        switch ending {
        case .completed: try session.receive(Self.eventFrame("SubagentStop", agent: Self.subagent), at: 4)
        case .failed: try session.receive(Self.eventFrame("StopFailure", agent: Self.subagent), at: 4)
        // An interrupted subagent sends no frame: only its closed dialog shows that the request is over.
        case .interrupted: session.persisted(.approvalDialogsClosed, at: 4)
        }

        #expect(try session.card().boardState == .check)
        #expect(session.drainedRequestKeys == ["toolu_make"], "the reply route of the approval is released")
    }

    @Test(.bug(id: "resumed-claude-subagent-approval-hidden", "A resumed subagent's approval was never offered"))
    func aResumedDesktopSubagentsApprovalIsOffered() throws {
        var session = try Session.withSubagent()
        try session.receive(Self.eventFrame("SubagentStop", agent: Self.subagent), at: 2)
        try session.receive(Self.eventFrame("Stop"), at: 3)
        try session.receive(Self.eventFrame("UserPromptSubmit", prompt: Self.nextPrompt), at: 4)

        try session.receive(Self.eventFrame("SubagentStart", agent: Self.subagent, prompt: Self.nextPrompt), at: 5)
        try session.requestCommand("make", id: "toolu_make", at: 6, agent: Self.subagent, prompt: Self.nextPrompt)

        #expect(try session.card().boardState == .approve)
    }

    @Test(.bug(id: "claude-subagent-failure-fails-parent", "A subagent's failed call showed the whole turn failed"))
    func aSubagentsFailedCallLeavesTheParentWorking() throws {
        var session = try Session.withSubagent()

        try session.receive(Self.eventFrame("StopFailure", agent: Self.subagent), at: 2)

        #expect(session.status == .working)
    }

    // MARK: - OpenCode

    @Test
    func anOpenCodeToolThatFinishedStopsWaitingWithoutAReply() throws {
        let frames = try OpenCodePluginSimulator.frames(scenario: "shell-approve")
            .filter { !["permission.replied", "session.execution.succeeded"].contains($0.type) }
        var session = try Session(openCode: frames)
        let finished = try #require(frames.firstIndex { $0.type == "session.tool.success" })

        try session.receive(openCode: frames[..<finished])
        #expect(session.status == .needsApproval)
        try session.receive(openCode: frames[finished...])

        #expect(session.status == .working)
    }

    /// OpenCode names the tool that raised a form, and that tool waits for the answer.
    @Test(.bug(id: "opencode-question-outlives-tool", "A question whose form event was lost kept the card waiting"),
          arguments: ["question-answer", "question-cancel"])
    func anOpenCodeQuestionStopsWaitingOnceItsToolHasFinished(_ scenario: String) throws {
        let recorded = try OpenCodePluginSimulator.frames(scenario: scenario)
        let formEnd = try #require(recorded.firstIndex { ["form.replied", "form.cancelled"].contains($0.type) })
        let toolEnd = try #require(recorded.firstIndex { ["session.tool.success", "session.tool.failed"].contains($0.type) })
        var session = try Session(openCode: recorded)

        try session.receive(openCode: recorded[..<formEnd])
        #expect(session.status == .needsAnswer)
        try session.receive(openCode: recorded[toolEnd...toolEnd])

        #expect(session.status == .working)
        #expect(session.pendingRequestKeys.isEmpty)

        // The form event can also follow the end of its tool.
        try session.receive(openCode: recorded[formEnd...formEnd])
        #expect(session.status == .working)
    }

    @Test
    func anOpenCodeFormNoToolRaisedWaitsForItsOwnReply() throws {
        var service = FramedOpenCodeService()
        let asked = service.frames([
            ("session.created", ["sessionID": "ses_parent", "location": ["directory": "/tmp/proj"]]),
            ("session.execution.started", ["sessionID": "ses_parent"]),
            ("form.created", ["form": [
                "id": "frm_1", "sessionID": "ses_parent",
                "fields": [["key": "q0", "description": "Which one?", "type": "string"]],
            ]]),
            ("session.tool.input.started", ["sessionID": "ses_parent", "id": "call_1", "name": "shell"]),
            ("session.tool.called", ["sessionID": "ses_parent", "id": "call_1", "input": ["command": "make"]]),
            ("session.tool.success", ["sessionID": "ses_parent", "id": "call_1"]),
        ])
        let replied = service.frames([("form.replied", ["sessionID": "ses_parent", "id": "frm_1"])])
        var session = try Session(openCode: asked)

        try session.receive(openCode: asked[...])
        #expect(session.status == .needsAnswer)
        try session.receive(openCode: replied[...])

        #expect(session.status == .working)
    }

    /// The `subagent` tool returns at once, so the parent's turn usually completes before its subagent asks.
    @Test(.bug(id: "opencode-subagent-approval-hidden", "A subagent waited for an approval while the card showed the turn done"),
          arguments: [true, false])
    func aSubagentsApprovalIsOfferedOnceTheParentTurnHasCompleted(askedBeforeCompletion: Bool) throws {
        var service = FramedOpenCodeService()
        let frames = service.frames(Self.subagentSpawned + (askedBeforeCompletion
            ? Self.subagentAsks + Self.parentCompletes
            : Self.parentCompletes + Self.subagentAsks))
        var session = try Session(openCode: frames)

        try session.receive(openCode: frames[...])

        let card = try session.card()
        #expect(card.boardState == .approve)
        #expect(card.interaction?.options.map(\.label) == ["Allow", "Deny"])
    }

    @Test(.bug(id: "opencode-subagent-approval-lost-to-new-prompt", "A new prompt dismissed what a subagent still asked"))
    func aSubagentsApprovalKeepsWaitingThroughTheNextPromptUntilAnswered() throws {
        var service = FramedOpenCodeService()
        let waiting = service.frames(
            Self.subagentSpawned + Self.subagentAsks + Self.parentCompletes + Self.parentStarts)
        let answered = service.frames(Self.subagentAnswered)
        var session = try Session(openCode: waiting)

        try session.receive(openCode: waiting[...])
        #expect(session.status == .needsApproval)
        try session.receive(openCode: answered[...])

        #expect(session.status == .working)
        #expect(session.pendingRequestKeys.isEmpty)
    }

    enum SubagentRequestEnding: CaseIterable, Sendable {
        case stoppedWhileTheParentWorks
        case stoppedAfterTheParentCompleted
        case answeredAfterTheParentCompleted
    }

    /// OpenCode fails the unsettled tools of an interrupted session, and sends no reply for their permission requests. A
    /// subagent stopped on its own leaves the parent's turn as it was.
    @Test(.bug(id: "opencode-subagent-approval-hidden"), arguments: SubagentRequestEnding.allCases)
    func nothingIsLeftToApproveOnceASubagentsRequestIsOver(_ ending: SubagentRequestEnding) throws {
        var service = FramedOpenCodeService()
        let parent = ending == .stoppedWhileTheParentWorks ? [] : Self.parentCompletes
        let asked = service.frames(Self.subagentSpawned + parent + Self.subagentAsks)
        let over = service.frames(
            ending == .answeredAfterTheParentCompleted ? Self.subagentAnswered : Self.subagentStopped)
        var session = try Session(openCode: asked)

        try session.receive(openCode: asked[...])
        #expect(session.status == .needsApproval)
        try session.receive(openCode: over[...])

        let settled: PresenceStatus = ending == .stoppedWhileTheParentWorks ? .working : .completed
        #expect(session.status == settled)
    }

    /// The child's tool or execution end may be absent when the last frame is the child's session end.
    @Test(.bug(id: "opencode-subagent-session-end-leaves-approval"),
          arguments: ["session.deleted", "session.archived", "session.execution.interrupted"])
    func aClosedChildSessionLeavesItsParentWithNothingToApprove(_ end: String) throws {
        var service = FramedOpenCodeService()
        let waiting = service.frames(Self.subagentSpawned + Self.subagentAsks + Self.parentCompletes)
        let ended = service.frames([(end, ["sessionID": "ses_child"])])
        let next = service.frames(Self.parentStarts)
        var session = try Session(openCode: waiting)
        try session.receive(openCode: waiting[...], from: 6101)
        try #require(session.status == .needsApproval)
        try #require(session.pendingRequestKeys == ["per_1"])

        try session.receive(openCode: ended[...], from: 6101)

        #expect(session.status == .completed)
        #expect(session.pendingRequestKeys.isEmpty)
        #expect(session.drainedRequestKeys == ["per_1"])
        try session.receive(openCode: next[...], from: 6101)
        #expect(session.status == .working)
    }

    @Test(.bug(id: "opencode-subagent-session-end-leaves-approval"))
    func deletingOneChildLeavesItsSiblingWaitingAndItsParentWorking() throws {
        var service = FramedOpenCodeService()
        let waiting = service.frames(Self.subagentSpawned + Self.subagentAsks + [
            ("session.created", ["sessionID": "ses_sibling", "parentID": "ses_parent"]),
            ("session.execution.started", ["sessionID": "ses_sibling"]),
            ("permission.asked", ["sessionID": "ses_sibling", "id": "per_2", "action": "read"]),
        ])
        let ended = service.frames([("session.deleted", ["sessionID": "ses_child"])])
        let answered = service.frames([
            ("permission.replied", ["sessionID": "ses_sibling", "requestID": "per_2", "reply": "once"]),
        ])
        var session = try Session(openCode: waiting)
        try session.receive(openCode: waiting[...], from: 6101)
        try #require(Set(session.pendingRequestKeys) == ["per_1", "per_2"])

        try session.receive(openCode: ended[...], from: 6101)
        #expect(session.pendingRequestKeys == ["per_2"])
        #expect(session.drainedRequestKeys == ["per_1"])
        try session.receive(openCode: answered[...], from: 6101)
        #expect(session.status == .working)
    }

    @Test(.bug(id: "dead-opencode-service-subagent-stays-waiting", "A restarted service left the card asking for a lost approval"),
          arguments: [1, AgentMonitorConstants.recentSessionWindow + 3_600] as [TimeInterval])
    func aDeadOpenCodeServiceLeavesNoSubagentApprovalWaiting(foundAfter: TimeInterval) throws {
        var service = FramedOpenCodeService()
        let frames = service.frames(Self.subagentSpawned + Self.subagentAsks + Self.parentCompletes)
        var session = try Session(openCode: frames)
        try session.receive(openCode: frames[...], from: 6101)
        #expect(session.status == .needsApproval)

        session.heldByDesktopApp(at: foundAfter, launchTimeOf: { _ in .gone })

        #expect(session.status == .completed)
        #expect(session.drainedRequestKeys == ["per_1"], "the reply route of the approval is released")
        let shown: PresenceStatus? = foundAfter < AgentMonitorConstants.recentSessionWindow ? .completed : nil
        #expect(session.shownStatus == shown, "finding an orphan dead does not bring an old session back")
    }

    /// An OpenCode service whose events the plugin frames, each a millisecond after the one before.
    private struct FramedOpenCodeService {
        private var plugin = OpenCodePluginSimulator()
        var created = 1_783_000_000_000.0

        mutating func frames(_ events: [(type: String, data: [String: Any])]) -> [OpenCodePluginSimulator.Frame] {
            events.compactMap { event in
                created += 1
                return plugin.handle([
                    "id": "evt_\(Int(created))", "type": event.type, "created": created, "data": event.data,
                ])
            }
        }
    }

    /// A parent session starts a turn and a subagent in it.
    private static var subagentSpawned: [(type: String, data: [String: Any])] {
        [
            ("session.created", ["sessionID": "ses_parent", "location": ["directory": "/tmp/proj"]]),
            ("session.execution.started", ["sessionID": "ses_parent"]),
            ("session.created", ["sessionID": "ses_child", "parentID": "ses_parent"]),
            ("session.execution.started", ["sessionID": "ses_child"]),
        ]
    }

    private static var subagentAsks: [(type: String, data: [String: Any])] {
        [
            ("session.tool.input.started", ["sessionID": "ses_child", "id": "call_1", "name": "shell"]),
            ("session.tool.called", ["sessionID": "ses_child", "id": "call_1", "input": ["command": "make"]]),
            ("permission.asked", ["sessionID": "ses_child", "id": "per_1", "action": "shell",
                                  "resources": ["make"], "source": ["type": "tool", "id": "call_1"]]),
        ]
    }

    private static var subagentAnswered: [(type: String, data: [String: Any])] {
        [("permission.replied", ["sessionID": "ses_child", "requestID": "per_1", "reply": "once"])]
    }

    private static var subagentStopped: [(type: String, data: [String: Any])] {
        [
            ("session.tool.failed", ["sessionID": "ses_child", "id": "call_1", "error": ["type": "aborted"]]),
            ("session.execution.interrupted", ["sessionID": "ses_child"]),
        ]
    }

    private static var parentStarts: [(type: String, data: [String: Any])] {
        [("session.execution.started", ["sessionID": "ses_parent"])]
    }

    private static var parentCompletes: [(type: String, data: [String: Any])] {
        [("session.execution.succeeded", ["sessionID": "ses_parent"])]
    }

    // MARK: - Codex

    /// An asynchronous question is anchored to its message: the Agent does not wait inside a tool, so neither the end of
    /// the call that asked it nor any other tool's answers it.
    @Test
    func anAsynchronousCodexQuestionKeepsWaitingWhileToolsRun() throws {
        let thread = SessionID(product: .codex, productSessionID: "codex-thread")
        var session = Session(id: thread)
        let answer = CodexAsyncQuestionParser.envelopeText([.init(
            questionKey: CodexAsyncQuestionParser.questionKey(messageItemID: "call_ask", index: 0),
            question: "Which one?", answer: "First")])

        session.read(rollout: "event_msg", ["type": "task_started", "turn_id": Self.turnKey])
        session.read(rollout: "response_item", ["type": "function_call", "name": "request_user_input_async",
                                                "call_id": "call_ask", "arguments": "{}"])
        session.read(rollout: "event_msg", ["type": "item_completed", "item": [
            "type": "AgentMessage", "id": "call_ask", "delivery": "async",
            "content": [["type": "Text", "text": "Which one?"]], "questions": [["title": "Which one?"]]]])
        session.read(rollout: "response_item", ["type": "function_call_output", "call_id": "call_ask", "output": "ok"])
        for call in ["call_1", "call_2"] {
            session.read(rollout: "response_item", ["type": "function_call", "name": "exec_command",
                                                    "call_id": call, "arguments": #"{"cmd":"ls"}"#])
            session.read(rollout: "response_item", ["type": "function_call_output", "call_id": call, "output": "ok"])
        }
        session.read(rollout: "event_msg", ["type": "agent_message", "message": "Still working"])
        #expect(session.status == .needsAnswer)

        session.read(rollout: "event_msg", ["type": "item_completed", "item": [
            "type": "UserMessage", "id": "reply", "content": [["type": "text", "text": answer]]]])

        #expect(session.status == .working)
    }

    // MARK: - Session end

    @Test(.bug(id: "ended-session-returns-waiting", "A card brought back after its session ended showed the old plan"))
    func aPlanLeftOpenByAnEndedSessionIsGoneWhenTheCardReturns() throws {
        var session = Session(id: Self.claude)
        session.read(transcript: Self.prompt(at: 0))
        try session.requestPlan("toolu_plan", at: 1)
        session.read(transcript: Self.endTurn(at: 2))
        #expect(session.status == .needsApproval)

        try session.receive(#"{"hook_event_name":"SessionEnd","session_id":"\#(Self.claude.productSessionID)"}"#, at: 3)
        #expect(session.shownStatus == nil)
        #expect(session.drainedRequestKeys == ["toolu_plan"], "the reply route of the plan is released")
        session.heldByDesktopApp(at: 4)

        #expect(session.shownStatus == .completed)
    }

    /// Turning the agent off seals its sessions, but Claude reported no end: the plan may still wait in Claude.
    @Test
    func aPlanLeftOpenWhenTheAgentIsTurnedOffIsStillThereReadOnlyWhenTheCardReturns() async throws {
        let runtime = AgentWritebackCoordinator(transport: HookTransportSpy())
        let coordinator = AgentMonitorCoordinator(
            drainPort: runtime, completionPort: CompletionJumpPortSpy(),
            writebackPort: runtime, jumpPort: CompletionJumpPortSpy())
        await coordinator.beginMonitoring(.claudeCode, activation: AgentMonitoringActivation())
        // The coordinator ends the sessions at the current time, so this session is as recent.
        let started = Date().timeIntervalSince(Self.now) - 10
        var session = Session(id: Self.claude)
        session.read(transcript: Self.prompt(at: started))
        try session.requestPlan("toolu_plan", at: started + 1)
        await coordinator.ingest(session.observations)
        #expect(await coordinator.latestSnapshot()?.presences[Self.claude]?.status == .needsApproval)

        await coordinator.revokeMonitoring(for: .claudeCode)
        let resumed = AgentMonitoringActivation()
        await coordinator.beginMonitoring(.claudeCode, activation: resumed)
        await coordinator.ingest(SessionLivenessBatch(
            facts: [SessionLivenessEvidence(
                sessionID: Self.claude,
                liveness: .alive(
                    AgentProcessIdentity(pid: 7001, launchTime: nil, kind: .guiApp), reliability: .authoritative))],
            checkedAt: Date(), activation: resumed))

        let returned = try #require(await coordinator.latestSnapshot()?.presences[Self.claude])
        #expect(returned.inputInbox.pendingPlanApprovals.map(\.responseCapability) == [.sourceOnly])
    }

    @Test
    func aSubagentsApprovalLeftOpenWhenTheAgentIsTurnedOffIsNotWaitingWhenTheCardReturns() async throws {
        let started = Date().addingTimeInterval(-10)
        var service = FramedOpenCodeService()
        service.created = (started.timeIntervalSince1970 * 1_000).rounded(.down)
        let frames = service.frames(Self.subagentSpawned + Self.subagentAsks)
        var session = try Session(openCode: frames)
        let runtime = AgentWritebackCoordinator(transport: HookTransportSpy())
        let coordinator = AgentMonitorCoordinator(
            drainPort: runtime, completionPort: CompletionJumpPortSpy(),
            writebackPort: runtime, jumpPort: CompletionJumpPortSpy())
        await coordinator.beginMonitoring(.openCode, activation: AgentMonitoringActivation())
        // The coordinator ends the sessions at the current time, so this session is as recent.
        try session.receive(openCode: frames[...], at: started.timeIntervalSince(Self.now))
        await coordinator.ingest(session.observations)
        #expect(await coordinator.latestSnapshot()?.presences[session.id]?.status == .needsApproval)

        await coordinator.revokeMonitoring(for: .openCode)
        let resumed = AgentMonitoringActivation()
        await coordinator.beginMonitoring(.openCode, activation: resumed)
        await coordinator.ingest(SessionLivenessBatch(
            facts: [SessionLivenessEvidence(
                sessionID: session.id,
                liveness: .alive(
                    AgentProcessIdentity(pid: 7001, launchTime: nil, kind: .guiApp), reliability: .authoritative))],
            checkedAt: Date(), activation: resumed))

        let returned = try #require(await coordinator.latestSnapshot()?.presences[session.id])
        #expect(returned.inputInbox.requests.isEmpty)
        #expect(returned.status == .working)
    }

    /// A session resumed twice is held by two processes.
    @Test(.bug(id: "session-end-closes-another-process", "Leaving one of two processes dismissed what the other still asked"))
    func oneOfTwoProcessesLeavingKeepsTheOtherOnesApprovalWaiting() throws {
        var session = Session(id: Self.claude)
        let id = Self.claude.productSessionID
        let end = #"{"hook_event_name":"SessionEnd","session_id":"\#(id)"}"#
        let prompt = #"{"hook_event_name":"UserPromptSubmit","session_id":"\#(id)","prompt_id":"\#(Self.turnKey)"}"#
        try session.receive(prompt, at: 0, from: 6101)
        let input = #"{"command":"make"}"#
        try session.receive(Self.hookFrame("PreToolUse", tool: "Bash", id: "toolu_bash", input: input), at: 1, from: 6101)
        try session.receive(Self.hookFrame("PermissionRequest", tool: "Bash", input: input),
                            at: 1, blocking: true, from: 6101)

        try session.receive(end, at: 2, from: 6202)
        session.heldByDesktopApp(at: 3)
        #expect(session.shownStatus == .needsApproval)

        try session.receive(end, at: 4, from: 6101)
        session.heldByDesktopApp(at: 5)
        #expect(session.shownStatus == .working, "the process that asked left")
    }

    /// A rollout that vanishes can be a rename during compaction, so its end is read from records and is not final.
    @Test
    func aQuestionSurvivesARolloutThatVanishesAndReturns() {
        let thread = SessionID(product: .codex, productSessionID: "codex-thread")
        var session = Session(id: thread)
        session.read(rollout: "event_msg", ["type": "task_started", "turn_id": Self.turnKey])
        session.read(rollout: "event_msg", ["type": "item_completed", "item": [
            "type": "AgentMessage", "id": "call_ask", "delivery": "async",
            "content": [["type": "Text", "text": "Which one?"]], "questions": [["title": "Which one?"]]]])
        session.heldByDesktopApp(at: 1)
        #expect(session.shownStatus == .needsAnswer)

        session.persisted(.ended, at: 2)
        #expect(session.shownStatus == nil)
        session.heldByDesktopApp(at: 3)

        #expect(session.shownStatus == .needsAnswer)
    }

    // MARK: - One session, fed as the bridge feeds it

    /// Where the Claude that sends the hooks runs, as its hook context tells.
    enum ClaudeSurface {
        case terminal
        case desktopApp
        case desktopTerminalPanel

        var bundleIdentifier: String {
            self == .terminal ? "com.apple.Terminal" : "com.anthropic.claudefordesktop"
        }

        var termProgram: String? { self == .desktopTerminalPanel ? "claude-desktop" : nil }
    }

    private struct Session {
        let id: SessionID
        private let surface: ClaudeSurface
        private var registry = AgentPresenceIndex()
        private var binder = HookToolPermissionBinder()
        private(set) var drainedRequestKeys: [String] = []
        /// Everything read and received so far, for a test that hands it to the coordinator.
        private(set) var observations: [AgentObservation] = []

        init(id: SessionID, surface: ClaudeSurface = .terminal) {
            self.id = id
            self.surface = surface
        }

        /// A Claude session whose turn has started a subagent.
        static func withSubagent(surface: ClaudeSurface = .desktopApp) throws -> Session {
            var session = Session(id: claude, surface: surface)
            try session.receive(eventFrame("UserPromptSubmit"), at: 0)
            try session.receive(eventFrame("SubagentStart", agent: subagent), at: 1)
            return session
        }

        /// The session the frames of an OpenCode server describe.
        init(openCode frames: [OpenCodePluginSimulator.Frame]) throws {
            let observations = try frames.flatMap { try Self.observations(openCode: $0) }
            let first = try #require(observations.first)
            self.init(id: first.sessionID)
        }

        var status: PresenceStatus? { registry.allPresences[id]?.status }

        /// The status of the card on screen; nil while the session has none.
        var shownStatus: PresenceStatus? { registry.shownPresences[id]?.status }

        var pendingRequestKeys: [String] {
            registry.allPresences[id]?.inputInbox.requests.map(\.id.requestKey) ?? []
        }

        func card() throws -> TaskCardSnapshot {
            let board = AgentTaskBoardProjection().makeTaskBoard(
                from: AgentMonitorSnapshot(presences: registry.allPresences), generatedAt: now)
            return try #require(board.cards.first)
        }

        mutating func read(transcript line: String) {
            apply(ClaudeTranscriptParser.parse(
                line: line, sessionID: id, observedAt: now, currentTurnKey: turnKey).observations)
        }

        mutating func read(rollout type: String, _ payload: [String: Any]) {
            let line = try! JSONSerialization.data(withJSONObject: ["type": type, "payload": payload])
            apply(CodexRolloutParser.parse(
                line: String(decoding: line, as: UTF8.self),
                session: CodexRolloutSessionMeta(threadID: id.productSessionID, cwd: "/tmp", transcriptPath: "/tmp/t.jsonl"),
                observedAt: now, currentTurnKey: turnKey).observations)
        }

        /// `from` is the agent process the bridge finds behind the hook relay.
        mutating func receive(
            _ payload: String, at offset: TimeInterval, blocking: Bool = false, from pid: Int32? = nil
        ) throws {
            let capturedAt = now.addingTimeInterval(offset)
            let context = HookInvocationContext(
                bundleIdentifier: surface.bundleIdentifier, capturedAt: capturedAt, cwd: "/tmp/proj",
                parentPid: 6001, termProgram: surface.termProgram, termSessionId: nil, tmuxPane: nil, tty: nil)
            var observations = binder.apply(try ClaudeObservationAdapter.observations(
                frameID: UUID().uuidString, payload: Data(payload.utf8), context: context,
                deliveryMode: blocking ? .blocking : .fireAndForget, observedAt: capturedAt).get())
            if let pid {
                let process = AncestorProcess(pid: pid, launchTime: now, executable: "claude", command: "claude")
                observations = observations.map { $0.withExecutor(process) }
            }
            apply(observations)
        }

        /// The liveness probe of a session the desktop app lists. `launchTimeOf` answers for the processes recorded on turns.
        mutating func heldByDesktopApp(
            at offset: TimeInterval, launchTimeOf: (Int32) -> ProcessLaunchTimeQuery = { _ in .unknown }
        ) {
            let reduction = LivenessReducer.reduce(
                SessionLivenessEvent(
                    sessionID: id,
                    liveness: .alive(
                        AgentProcessIdentity(pid: 7001, launchTime: nil, kind: .guiApp), reliability: .authoritative),
                    checkedAt: now.addingTimeInterval(offset)),
                in: registry, launchTimeOf: launchTimeOf)
            registry = reduction.registry
            drain(reduction.effects)
        }

        /// What a read layer reports about the session as a whole, such as the end of a vanished record file.
        mutating func persisted(_ report: SessionObservation, at offset: TimeInterval) {
            let at = now.addingTimeInterval(offset)
            apply([AgentObservation(
                sessionID: id, occurredAt: at, observedAt: at, evidence: .persistedRecord, payload: .session(report))])
        }

        mutating func requestCommand(
            _ command: String, id toolUseID: String, at offset: TimeInterval,
            agent: String? = nil, prompt: String = RequestClosureTests.turnKey
        ) throws {
            let input = #"{"command":"\#(command)"}"#
            try receive(hookFrame("PreToolUse", tool: "Bash", id: toolUseID, input: input, agent: agent, prompt: prompt),
                        at: offset)
            try receive(hookFrame("PermissionRequest", tool: "Bash", input: input, agent: agent, prompt: prompt),
                        at: offset, blocking: true)
        }

        mutating func requestPlan(_ toolUseID: String, at offset: TimeInterval) throws {
            try receive(hookFrame("PreToolUse", tool: "ExitPlanMode", id: toolUseID), at: offset)
            try receive(hookFrame("PermissionRequest", tool: "ExitPlanMode"), at: offset, blocking: true)
        }

        /// `from` is the service process the bridge finds behind the plugin's relay.
        mutating func receive(
            openCode frames: ArraySlice<OpenCodePluginSimulator.Frame>, at offset: TimeInterval = 0,
            from pid: Int32? = nil
        ) throws {
            var observations = try frames.flatMap { try Self.observations(openCode: $0, at: offset) }
            if let pid {
                let process = AncestorProcess(pid: pid, launchTime: now, executable: "opencode", command: "opencode serve")
                observations = observations.map { $0.withExecutor(process) }
            }
            apply(observations)
        }

        private static func observations(
            openCode frame: OpenCodePluginSimulator.Frame, at offset: TimeInterval = 0
        ) throws -> [AgentObservation] {
            let capturedAt = now.addingTimeInterval(offset)
            let context = HookInvocationContext(
                bundleIdentifier: nil, capturedAt: capturedAt, cwd: "/tmp/proj",
                parentPid: 6001, termProgram: nil, termSessionId: nil, tmuxPane: nil, tty: nil)
            return try OpenCodeObservationAdapter.observations(
                frameID: UUID().uuidString, payload: frame.payload, context: context,
                deliveryMode: frame.blocking ? .blocking : .fireAndForget, observedAt: capturedAt).get()
        }

        mutating func apply(_ observations: [AgentObservation]) {
            self.observations += observations
            for observation in observations {
                let reduction = AgentObservationReducer.reduce(observation, in: registry)
                registry = reduction.registry
                drain(reduction.effects)
            }
        }

        private mutating func drain(_ effects: [AgentMonitorEffect]) {
            for case .drainResponseRoutes(let requestIDs) in effects {
                drainedRequestKeys += requestIDs.map(\.requestKey)
            }
        }
    }

    // MARK: - Claude hook frames and transcript lines

    private static let questionInput = #"{"questions":[{"question":"Which one?","header":"Pick","options":[{"label":"First"},{"label":"Second"}],"multiSelect":false}]}"#

    private static func hookFrame(
        _ event: String, tool: String, id: String? = nil, input: String = "{}",
        agent: String? = nil, prompt: String = Self.turnKey
    ) -> String {
        let toolUseID = id.map { #""tool_use_id":"\#($0)","# } ?? ""
        let subagent = agent.map { #""agent_id":"\#($0)","# } ?? ""
        return #"{"hook_event_name":"\#(event)","session_id":"\#(claude.productSessionID)","prompt_id":"\#(prompt)",\#(subagent)"tool_name":"\#(tool)",\#(toolUseID)"tool_input":\#(input)}"#
    }

    /// A frame about a turn: a prompt, a stop, or a subagent's start or end.
    private static func eventFrame(_ event: String, agent: String? = nil, prompt: String = Self.turnKey) -> String {
        let subagent = agent.map { #","agent_id":"\#($0)""# } ?? ""
        return #"{"hook_event_name":"\#(event)","session_id":"\#(claude.productSessionID)","prompt_id":"\#(prompt)"\#(subagent)}"#
    }

    private static func prompt(at offset: TimeInterval) -> String {
        #"{"type":"user","promptId":"\#(turnKey)","isSidechain":false,"origin":{"kind":"human"},"message":{"role":"user","content":"Go"},"timestamp":"\#(timestamp(offset))"}"#
    }

    private static func toolUse(_ id: String, _ name: String, _ input: String, at offset: TimeInterval) -> String {
        #"{"type":"assistant","isSidechain":false,"message":{"role":"assistant","content":[{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":\#(input)}],"stop_reason":"tool_use"},"timestamp":"\#(timestamp(offset))"}"#
    }

    /// The result Claude writes for a declined tool, a rejected plan included.
    private static func toolError(_ id: String, at offset: TimeInterval) -> String {
        #"{"type":"user","promptId":"\#(turnKey)","isSidechain":false,"message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)","is_error":true,"content":"The user doesn't want to proceed with this tool use."}]},"timestamp":"\#(timestamp(offset))"}"#
    }

    private static func endTurn(at offset: TimeInterval) -> String {
        #"{"type":"assistant","isSidechain":false,"message":{"role":"assistant","content":[{"type":"text","text":"Done."}],"stop_reason":"end_turn"},"timestamp":"\#(timestamp(offset))"}"#
    }

    private static func timestamp(_ offset: TimeInterval) -> String {
        now.addingTimeInterval(offset).formatted(.iso8601)
    }
}
