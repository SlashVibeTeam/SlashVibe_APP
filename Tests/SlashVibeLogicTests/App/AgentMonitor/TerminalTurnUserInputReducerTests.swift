import Foundation
import SlashVibeApplication
import SlashVibeDomain
import Testing

/// What user input a terminal turn still takes (design/reduction.md "How a turn ends"): a reply wait requested on a completed
/// turn — an agent that ended its turn waiting for the user's reply — and its resolution while it is pending.
/// Every other request on a terminal turn is refused, and a request the turn end already closed stays closed.
/// The reply wait stays through a session end and the conversation being resumed, until the user has seen it, its source
/// resolves it, a new turn replaces it or it is too old to show. Once seen, only a later reply waits again.
@Suite struct TerminalTurnUserInputReducerTests {

    private let sessionID = SessionID(product: .claudeCode, productSessionID: "terminal-input-session")
    private let turnKey = "turn-1"
    private let baseTime = Date(timeIntervalSince1970: 1_783_000_000)

    enum Row: String, CaseIterable, Sendable {
        case userActionOnCompletedTurn
        case userActionOnAbortedTurn
        case questionOnCompletedTurn
        case resolutionOfAPendingUserAction
        case resolutionOfARequestClosedByTheTurnEnd
    }

    @Test(arguments: Row.allCases)
    func terminalTurnTakesOnlyAReplyWaitAndResolutionsOfPendingRequests(row: Row) throws {
        var registry = AgentObservationReducer.reduce(
            observation(.turn(turnKey: turnKey, parentTurnKey: nil,
                              observation: .started(TurnStartObservation(taskPrompt: "set up storage"))), at: 0),
            in: AgentPresenceIndex()).registry
        registry = LivenessReducer.reduce(
            SessionLivenessEvent(
                sessionID: sessionID,
                liveness: .alive(
                    AgentProcessIdentity(pid: 8001, launchTime: baseTime.addingTimeInterval(-100), kind: .guiApp),
                    reliability: .authoritative),
                checkedAt: baseTime.addingTimeInterval(1)),
            in: registry).registry
        if row == .resolutionOfARequestClosedByTheTurnEnd {
            registry = AgentObservationReducer.reduce(question(at: 5), in: registry).registry
        }
        let outcome: TurnObservation = row == .userActionOnAbortedTurn
            ? .aborted(TurnCompletionObservation(text: nil))
            : .completed(TurnCompletionObservation(text: "Should I use SQLite or Postgres?"))
        registry = AgentObservationReducer.reduce(
            observation(.turn(turnKey: turnKey, parentTurnKey: nil, observation: outcome), at: 10),
            in: registry).registry

        let input: AgentObservation
        switch row {
        case .userActionOnCompletedTurn, .userActionOnAbortedTurn:
            input = userAction(.requested(.userAction(replyWait)), at: 20)
        case .questionOnCompletedTurn:
            input = question(at: 20)
        case .resolutionOfAPendingUserAction:
            registry = AgentObservationReducer.reduce(
                userAction(.requested(.userAction(replyWait)), at: 20), in: registry).registry
            input = userAction(.resolved(.resolvedAtSource), at: 30)
        case .resolutionOfARequestClosedByTheTurnEnd:
            input = observation(.activity(turnKey: turnKey, observation: .userInput(UserInputActivityObservation(
                requestKey: "question-1", kind: .question, update: .resolved(.questionAnswered)))), at: 20)
        }
        let reduction = AgentObservationReducer.reduce(input, in: registry)
        let inbox = try #require(reduction.registry.presentPresences[sessionID]).inputInbox

        switch row {
        case .userActionOnCompletedTurn:
            #expect(reduction.disposition == .applied)
            #expect(inbox.pendingUserActions.map(\.prompt.message) == ["Pick SQLite or Postgres."])
        case .userActionOnAbortedTurn, .questionOnCompletedTurn, .resolutionOfARequestClosedByTheTurnEnd:
            #expect(reduction.disposition == .ignored(.turnAlreadyTerminal))
            #expect(inbox.pendingUserActions.isEmpty && inbox.nextQuestion == nil)
        case .resolutionOfAPendingUserAction:
            #expect(reduction.disposition == .applied)
            #expect(inbox.pendingUserActions.isEmpty)
        }
    }

    enum Asked: String, CaseIterable, Sendable {
        case replyWait
        case userActionOnAWorkingTurn
        case questionOnAWorkingTurn
        case approvalOnAWorkingTurn
    }

    /// The desktop app ends the process of an idle conversation and still takes a reply to it. A probe that finds the
    /// conversation still listed brings the card back: waiting for that reply, and for nothing asked while a turn ran.
    @Test(arguments: Asked.allCases)
    func cardThatComesBackAfterASessionEndWaitsOnlyForAReply(asked: Asked) throws {
        var registry = asked == .replyWait ? waitingForReply() : workingTurn()
        switch asked {
        case .replyWait: break
        case .userActionOnAWorkingTurn:
            let form = "claude-elicitation-batch:frame-1"
            registry = reduce(userAction(.requested(.userAction(mcpRequest(key: form))), at: 5, key: form), in: registry)
            // A form asked while the turn runs is no reply wait: being seen does not end it.
            registry = reduce(userAction(.resolved(.seen), at: 6, evidence: .persistedRecord, key: form), in: registry)
        case .questionOnAWorkingTurn: registry = reduce(question(at: 5), in: registry)
        case .approvalOnAWorkingTurn: registry = reduce(approval(at: 5), in: registry)
        }
        #expect(registry.shownPresences[sessionID]?.inputInbox.requests.count == 1)

        registry = reduce(observation(.session(.ended), at: 30), in: registry)
        #expect(registry.shownPresences[sessionID] == nil)
        registry = probe(registry, at: 33)

        let presence = try #require(registry.shownPresences[sessionID])
        #expect(presence.status == (asked == .replyWait ? .needsApproval : .working))
        #expect(presence.inputInbox.requests.count == (asked == .replyWait ? 1 : 0))
    }

    /// Claude's MCP hooks name the main turn's prompt, so a form or a URL request can arrive after that turn completed:
    /// a late hook, or a background subagent still asking. It is not the reply the turn waits with.
    @Test(arguments: ["claude-elicitation-batch:frame-1", "claude-elicitation-url:6:linear:request-1"], [false, true])
    func mcpRequestAfterTheTurnCompletedNeitherWaitsNorCanBeSeen(key: String, whileAReplyWaits: Bool) throws {
        let before = whileAReplyWaits ? waitingForReply() : completedTurn()

        let late = AgentObservationReducer.reduce(
            userAction(.requested(.userAction(mcpRequest(key: key))), at: 30, key: key), in: before)
        let registry = reduce(
            userAction(.resolved(.seen), at: 31, evidence: .persistedRecord, key: key), in: late.registry)

        #expect(late.disposition == .ignored(.turnAlreadyTerminal))
        let presence = try #require(registry.shownPresences[sessionID])
        #expect(presence.status == (whileAReplyWaits ? .needsApproval : .completed))
        #expect(presence.inputInbox.pendingUserActions.map(\.prompt.message)
            == (whileAReplyWaits ? ["Pick SQLite or Postgres."] : []))
        #expect(presence.currentMainTurn?.activityLog.isReplyWaitSeen == false)
    }

    /// The source ends a wait when the conversation is archived or moves past it.
    @Test(arguments: [false, true])
    func replyWaitItsSourceResolvesLeavesACompletedCard(afterSessionEnd: Bool) throws {
        var registry = waitingForReply()
        if afterSessionEnd {
            registry = reduce(observation(.session(.ended), at: 30), in: registry)
        }

        registry = reduce(
            userAction(.resolved(.resolvedAtSource), at: 25, evidence: .persistedRecord), in: registry)
        registry = probe(registry, at: 33)

        let presence = try #require(registry.shownPresences[sessionID])
        #expect(presence.status == .completed)
        #expect(presence.inputInbox.requests.isEmpty)
    }

    enum AfterSeen: String, CaseIterable, Sendable {
        case sameRequestSentAgain
        case sourceResolvesIt
        case sameReplyUnderAnotherKey
        case sessionEndsAndTheConversationIsResumed
        /// Older Claude Code completes the turn again under its id: that reply came out after the user saw the earlier one.
        case laterReplyOnTheSameTurn
    }

    @Test(arguments: AfterSeen.allCases)
    func seenReplyWaitComesBackOnlyForALaterReply(then: AfterSeen) throws {
        var registry = reduce(userAction(.resolved(.seen), at: 25, evidence: .persistedRecord), in: waitingForReply())
        let another = "claude-reply-wait:line-a1#2"
        switch then {
        case .sameRequestSentAgain:
            registry = reduce(
                userAction(.requested(.userAction(replyWait)), at: 20, evidence: .persistedRecord), in: registry)
        case .sourceResolvesIt:
            registry = reduce(
                userAction(.resolved(.resolvedAtSource), at: 30, evidence: .persistedRecord), in: registry)
        case .sameReplyUnderAnotherKey, .sessionEndsAndTheConversationIsResumed:
            if then == .sessionEndsAndTheConversationIsResumed {
                registry = reduce(observation(.session(.ended), at: 30), in: registry)
                registry = probe(resume(registry, at: 40), at: 43)
            }
            registry = reduce(userAction(
                .requested(.userAction(replyWaitRequest(key: another))), at: 20, evidence: .persistedRecord, key: another),
                in: registry)
        case .laterReplyOnTheSameTurn:
            registry = reduce(userAction(
                .requested(.userAction(replyWaitRequest(key: another))), at: 30, evidence: .persistedRecord, key: another),
                in: registry)
        }

        let presence = try #require(registry.shownPresences[sessionID])
        #expect(presence.status == (then == .laterReplyOnTheSameTurn ? .needsApproval : .completed))
        #expect(presence.currentMainTurn?.activityLog.isReplyWaitSeen == (then != .laterReplyOnTheSameTurn))
    }

    enum PromptSent: String, CaseIterable, Sendable {
        case whileTheSessionRuns
        case afterItsEnd
        case onTheResumedConversation
    }

    @Test(arguments: PromptSent.allCases)
    func nextPromptReplacesTheReplyWait(sent: PromptSent) throws {
        var registry = waitingForReply()
        if sent != .whileTheSessionRuns {
            registry = reduce(observation(.session(.ended), at: 30), in: registry)
        }
        if sent == .onTheResumedConversation {
            registry = resume(registry, at: 35)
        }

        registry = reduce(observation(.turn(
            turnKey: "turn-2", parentTurnKey: nil,
            observation: .started(TurnStartObservation(taskPrompt: "Postgres"))), at: 40), in: registry)

        let presence = try #require(registry.shownPresences[sessionID])
        #expect(presence.status == .working)
        #expect(presence.inputInbox.requests.isEmpty)
    }

    enum Ending: String, CaseIterable, Sendable {
        case sessionEnd
        case presenceExpiry
        /// Resumed and closed again before any probe.
        case sessionEndAfterTheResume
    }

    /// Opening the conversation again starts its session; the user picked nothing and sent nothing.
    @Test(arguments: Ending.allCases)
    func resumedConversationStillWaitsForTheReply(ending: Ending) throws {
        var registry = waitingForReply()
        var resumedAt: TimeInterval = 40
        if ending == .presenceExpiry {
            resumedAt = AgentMonitorConstants.activityWindow + 60
            registry = probe(registry, alive: false, at: resumedAt - 1)
        } else {
            registry = reduce(observation(.session(.ended), at: 30), in: registry)
        }
        #expect(registry.shownPresences[sessionID] == nil)

        registry = resume(registry, at: resumedAt)
        if ending == .sessionEndAfterTheResume {
            registry = reduce(observation(.session(.ended), at: resumedAt + 1), in: registry)
        }
        registry = probe(registry, at: resumedAt + 3)

        let presence = try #require(registry.shownPresences[sessionID])
        #expect(presence.status == .needsApproval)
        #expect(presence.inputInbox.pendingUserActions.map(\.prompt.message) == ["Pick SQLite or Postgres."])
    }

    @Test
    func waitResolvedWhileTheSessionWasEndedStaysGoneOnResume() throws {
        var registry = reduce(observation(.session(.ended), at: 30), in: waitingForReply())
        registry = reduce(
            userAction(.resolved(.resolvedAtSource), at: 35, evidence: .persistedRecord), in: registry)

        registry = probe(resume(registry, at: 40), at: 43)

        let presence = try #require(registry.shownPresences[sessionID])
        #expect(presence.status != .needsApproval)
        #expect(presence.inputInbox.requests.isEmpty)
    }

    @Test
    func replyWaitWithNothingHoldingTheSessionHidesUntilAHolderIsSeenAgain() throws {
        let later = AgentMonitorConstants.activityWindow + 60
        var registry = probe(waitingForReply(), alive: false, at: later)
        #expect(registry.shownPresences[sessionID] == nil)

        registry = probe(registry, at: later + 3)

        #expect(try #require(registry.shownPresences[sessionID]).status == .needsApproval)
    }

    @Test(arguments: [0.0, 1.0])
    func replyWaitLeavesTheScreenOneScanWindowAfterItsTurn(secondsPast: TimeInterval) {
        let turnEnd: TimeInterval = 10
        let registry = probe(
            waitingForReply(), at: turnEnd + AgentMonitorConstants.recentSessionWindow + secondsPast)

        #expect((registry.shownPresences[sessionID] != nil) == (secondsPast == 0))
    }

    private func workingTurn() -> AgentPresenceIndex {
        let started = reduce(
            observation(.turn(turnKey: turnKey, parentTurnKey: nil,
                              observation: .started(TurnStartObservation(taskPrompt: "set up storage"))), at: 0),
            in: AgentPresenceIndex())
        return probe(started, at: 1)
    }

    private func completedTurn() -> AgentPresenceIndex {
        reduce(
            observation(.turn(turnKey: turnKey, parentTurnKey: nil, observation: .completed(
                TurnCompletionObservation(text: "Should I use SQLite or Postgres?"))), at: 10),
            in: workingTurn())
    }

    /// A completed turn whose ask the source reported from the conversation's records.
    private func waitingForReply() -> AgentPresenceIndex {
        reduce(userAction(.requested(.userAction(replyWait)), at: 20, evidence: .persistedRecord), in: completedTurn())
    }

    private func reduce(_ observation: AgentObservation, in registry: AgentPresenceIndex) -> AgentPresenceIndex {
        AgentObservationReducer.reduce(observation, in: registry).registry
    }

    private func probe(_ registry: AgentPresenceIndex, alive: Bool = true, at offset: TimeInterval) -> AgentPresenceIndex {
        let app = AgentProcessIdentity(pid: 8001, launchTime: baseTime.addingTimeInterval(-100), kind: .guiApp)
        return LivenessReducer.reduce(
            SessionLivenessEvent(
                sessionID: sessionID,
                liveness: alive ? .alive(app, reliability: .authoritative) : .absent(.authoritative),
                checkedAt: baseTime.addingTimeInterval(offset)),
            in: registry).registry
    }

    /// What the `SessionStart` hook of a resumed conversation reports.
    private func resume(_ registry: AgentPresenceIndex, at offset: TimeInterval) -> AgentPresenceIndex {
        let bundle: [SessionObservation] = [
            .started,
            .descriptor(SessionDescriptorObservation(title: "Storage", workingDirectory: "/tmp/proj")),
            .jumpAnchor(.application(.claudeDesktopSession(sessionID: sessionID.productSessionID))),
        ]
        return bundle.reduce(registry) { reduce(observation(.session($1), at: offset), in: $0) }
    }

    private var replyWait: UserActionRequestObservation { replyWaitRequest(key: "claude-reply-wait:line-a1#1") }

    private func replyWaitRequest(key: String) -> UserActionRequestObservation {
        UserActionRequestObservation(
            elicitationKey: key,
            server: "Claude",
            responseCapability: .sourceOnly,
            prompt: UserActionPrompt(message: "Pick SQLite or Postgres.", destination: .mainWindow))
    }

    /// The reminder Claude's MCP elicitation hooks raise.
    private func mcpRequest(key: String) -> UserActionRequestObservation {
        UserActionRequestObservation(
            elicitationKey: key,
            server: "linear",
            responseCapability: .sourceOnly,
            prompt: UserActionPrompt(message: "MCP needs your attention.", destination: .mainWindow))
    }

    private func userAction(
        _ update: UserInputActivityUpdate, at offset: TimeInterval, evidence: AgentObservationEvidence = .directEvent,
        key: String = "claude-reply-wait:line-a1#1"
    ) -> AgentObservation {
        observation(.activity(turnKey: turnKey, observation: .userInput(UserInputActivityObservation(
            requestKey: key, kind: .userAction, update: update))), at: offset, evidence: evidence)
    }

    private func approval(at offset: TimeInterval) -> AgentObservation {
        let request = UserInputRequestObservation.approval(ApprovalRequestObservation(
            toolActivityKey: "call-1", responseCapability: .writeBack,
            prompt: ApprovalPrompt(operation: .shell(command: "make"))))
        return observation(.activity(turnKey: turnKey, observation: .userInput(UserInputActivityObservation(
            requestKey: "call-1", kind: .approval, update: .requested(request)))), at: offset)
    }

    private func question(at offset: TimeInterval) -> AgentObservation {
        let request = UserInputRequestObservation.question(QuestionRequestObservation(
            anchor: .toolActivity(key: "question-1"),
            responseCapability: .sourceOnly,
            prompt: QuestionPromptObservation(questions: [
                QuestionItemObservation(questionKey: "q1", text: "Which database?", answerMode: .freeText),
            ])))
        return observation(.activity(turnKey: turnKey, observation: .userInput(UserInputActivityObservation(
            requestKey: "question-1", kind: .question, update: .requested(request)))), at: offset)
    }

    private func observation(
        _ payload: AgentObservationPayload, at offset: TimeInterval, evidence: AgentObservationEvidence = .directEvent
    ) -> AgentObservation {
        AgentObservation(
            sessionID: sessionID,
            occurredAt: baseTime.addingTimeInterval(offset),
            observedAt: baseTime.addingTimeInterval(offset),
            evidence: evidence,
            payload: payload)
    }
}
