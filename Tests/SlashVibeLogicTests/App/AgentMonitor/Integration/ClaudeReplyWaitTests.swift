import Foundation
@testable import SlashVibeApplication
import SlashVibeDeviceProtocols
import SlashVibeDomain
@testable import SlashVibeInfrastructure
import Testing

/// Claude Desktop reply wait (design/agents/claude.md "Reply wait"), from the files on disk to the device card: a turn
/// whose latest next-step box call offers choices, or that the desktop app summarized as blocked on the user, shows a
/// waiting card that carries the ask and keeps the reply, whichever of the transcript and the list is read first. Once
/// the user has seen it (opened on the Mac since the turn ended, or in front as the reply came out or when Claude next
/// came to the front) the card is idle and stays so, with or without choices. It also leaves waiting when the user
/// replies, a turn opens or the conversation is archived, and a wait from a summary when the summary stops being current.
/// It does not end when the desktop app ends the session or Claude monitoring is switched off and on.
@Suite struct ClaudeReplyWaitTests {

    private static let now = Date(timeIntervalSince1970: 1_783_000_000)
    private static let sessionKey = "reply-wait-session"
    private static let sessionID = SessionID(product: .claudeCode, productSessionID: sessionKey)
    private static let ask = "Pick SQLite or Postgres for storage."
    private static let reply = "Should I use SQLite or Postgres?"
    private static let laterReply = "Postgres is set up."
    private static let laterAsk = "Say whether to add a migration."
    private static let choicesAsk = "Which database?"
    private static let laterChoicesAsk = "Add a migration now?"

    enum Row: String, CaseIterable, Sendable {
        /// The user picks a choice or replies in the desktop app: the transcript starts the next main turn.
        case userReplies
        /// The desktop app rewrites the summary of the same turn as completed.
        case summarySettles
        /// The user archives the conversation in the desktop app.
        case conversationArchived
        /// The transcript shows the turn end first; the desktop app writes its blocked summary seconds later.
        case summaryWrittenAfterTheTurnEnds
        /// The conversation went on in the terminal; the desktop app still lists the blocked summary of the earlier turn.
        case summaryOfAnEarlierLine
        /// The list file is unreadable for a moment (rewritten mid-read) while the transcript grows, then reads again.
        case entryBrieflyUnreadable
        /// The desktop app opens a turn and closes it again without the transcript starting one.
        case turnOpensAndClosesWithoutANewTurn
        /// The transcript tail restarts and the reduction is rebuilt from its replay.
        case tailRestarts
        /// The user opens the conversation in the desktop app after the turn ended, without replying.
        case openedOnTheMac
        /// The same, on a turn that offered choices in the desktop app's next-step box and has no summary at all.
        case openedOnTheMacWithChoicesOffered
        /// The same, when the desktop app summarized the turn with choices as completed.
        case openedOnTheMacWithChoicesAndACompletedSummary
        /// The desktop app writes a blocked summary of the turn with choices after its card shows waiting, then rewrites it
        /// as completed.
        case blockedSummaryAfterTheChoices
        /// The conversation was in front when its reply with choices came out.
        case inFrontAtTurnEnd
        /// The conversation was in front when its reply came out; the blocked summary is written after the user left.
        case inFrontWhenTheSummaryComesLater
        /// Another app is in front as the reply comes out; then Claude comes to the front on this conversation, and again.
        case claudeComesToTheFrontOnIt
        /// The same, with Claude coming to the front on another conversation.
        case claudeComesToTheFrontElsewhere
        /// The user sees a wait with choices, then the desktop app writes its summary in a list without the focus stamp.
        case summaryWrittenAfterSeen
        /// The user sees the wait, then the transcript tail restarts and the reduction is rebuilt from its replay.
        case seenThenTailRestarts
        /// The user sees the wait, then switches Claude monitoring off and on.
        case seenThenMonitoringSwitchedOffAndOn
        /// The user sees the wait, the desktop app ends the session, and the conversation is resumed.
        case seenThenSessionResumes
        /// The same as `openedOnTheMac`, on a turn whose choices come without an ask: the summary's ask is shown.
        case openedOnTheMacWithChoicesAndNoAsk
        /// The same, after a later next-step box call of that turn that offers none.
        case openedOnTheMacWithChoicesWithdrawn
        /// The desktop app ends the idle conversation's process; the conversation stays in its list.
        case sessionEndsWithChoicesOffered
        /// The same on a turn without choices, and the user opens the conversation before the next probe.
        case openedOnTheMacAfterTheSessionEnded
        /// The user switches Claude monitoring off, which ends the cards on screen, and on again.
        case monitoringSwitchedOffAndOn
        /// The user replies and the transcript keeps the turn's id for the reply, as older Claude Code versions write it.
        case userRepliesUnderTheSameTurnID
        /// A terminal session, which the desktop app does not list, makes the same next-step box call.
        case terminalSessionWithChoices

        /// The turn's latest next-step box call offers choices and carries an ask, which the card then shows.
        var asksWithChoices: Bool {
            switch self {
            case .userReplies, .conversationArchived, .tailRestarts, .openedOnTheMacWithChoicesOffered,
                 .openedOnTheMacWithChoicesAndACompletedSummary, .blockedSummaryAfterTheChoices, .inFrontAtTurnEnd,
                 .sessionEndsWithChoicesOffered, .monitoringSwitchedOffAndOn, .userRepliesUnderTheSameTurnID,
                 .terminalSessionWithChoices, .summaryWrittenAfterSeen: true
            default: false
            }
        }

        /// What the Mac shows the first time it is asked. Every later read finds the conversation in front, unless the row
        /// says otherwise, so a completion read twice would show as seen.
        var inFrontAtFirstRead: Bool { self == .inFrontAtTurnEnd || self == .inFrontWhenTheSummaryComesLater }

        /// The `status_category` of the summary the list holds when the session is discovered; nil for no summary.
        var summaryAtDiscovery: String? {
            switch self {
            case .summaryWrittenAfterTheTurnEnds, .userReplies, .userRepliesUnderTheSameTurnID, .conversationArchived,
                 .openedOnTheMacWithChoicesOffered, .blockedSummaryAfterTheChoices, .inFrontAtTurnEnd,
                 .inFrontWhenTheSummaryComesLater, .summaryWrittenAfterSeen: nil
            case .openedOnTheMacWithChoicesAndACompletedSummary: "completed"
            default: "blocked"
            }
        }

        /// The card's state once the session is discovered and its replay is read.
        var boardStateAfterDiscovery: BoardState {
            switch self {
            case .summaryWrittenAfterTheTurnEnds, .summaryOfAnEarlierLine, .terminalSessionWithChoices,
                 .inFrontWhenTheSummaryComesLater: .check
            case .inFrontAtTurnEnd: .idle
            default: .approve
            }
        }

        enum End { case waiting, seen, completed(reply: String), working }

        var end: End {
            switch self {
            case .userReplies: .working
            case .openedOnTheMac, .openedOnTheMacWithChoicesOffered, .openedOnTheMacWithChoicesAndACompletedSummary,
                 .openedOnTheMacWithChoicesAndNoAsk, .openedOnTheMacWithChoicesWithdrawn,
                 .openedOnTheMacAfterTheSessionEnded, .inFrontAtTurnEnd,
                 .inFrontWhenTheSummaryComesLater, .summaryWrittenAfterSeen, .seenThenTailRestarts,
                 .seenThenMonitoringSwitchedOffAndOn, .seenThenSessionResumes, .claudeComesToTheFrontOnIt: .seen
            case .summarySettles, .conversationArchived, .userRepliesUnderTheSameTurnID, .terminalSessionWithChoices:
                .completed(reply: ClaudeReplyWaitTests.reply)
            case .summaryOfAnEarlierLine: .completed(reply: ClaudeReplyWaitTests.laterReply)
            case .summaryWrittenAfterTheTurnEnds, .entryBrieflyUnreadable, .turnOpensAndClosesWithoutANewTurn,
                 .tailRestarts, .blockedSummaryAfterTheChoices,
                 .sessionEndsWithChoicesOffered, .monitoringSwitchedOffAndOn, .claudeComesToTheFrontElsewhere:
                .waiting
            }
        }
    }

    @Test(arguments: Row.allCases)
    func turnAskingTheUserShowsAWaitingCardUntilTheWaitEnds(row: Row) async throws {
        var lines = [Self.promptLine(promptID: "turn-1", text: "Set up storage", offset: -120)]
        if row.asksWithChoices || row == .openedOnTheMacWithChoicesWithdrawn
            || row == .openedOnTheMacWithChoicesAndNoAsk {
            lines += Self.nextStepLines(
                callID: "wrap-1", choices: ["SQLite", "Postgres"],
                ask: row == .openedOnTheMacWithChoicesAndNoAsk ? nil : Self.choicesAsk, offset: -104)
        }
        if row == .openedOnTheMacWithChoicesWithdrawn {
            lines += Self.nextStepLines(callID: "wrap-2", choices: [], offset: -102)
        }
        lines.append(Self.endTurnLine(uuid: "line-a1", text: Self.reply, offset: -100))
        if row == .summaryOfAnEarlierLine {
            lines += [
                Self.promptLine(promptID: "turn-2", text: "Postgres", offset: -90),
                Self.endTurnLine(uuid: "line-a2", text: Self.laterReply, offset: -80),
            ]
        }
        let listed = row != .terminalSessionWithChoices
        let terminalAnchor: JumpAnchor? = listed ? nil : .terminal(.appleTerminalTab(tty: "/dev/ttys001"))
        let mac = MacInFront(
            atFirstRead: row.inFrontAtFirstRead,
            later: row == .claudeComesToTheFrontElsewhere ? .notSeen(reason: "Claude shows another page") : .inFront)
        let (activations, claudeComesToTheFront) = AsyncStream.makeStream(of: Void.self)
        let world = try await ClaudeReadLayerWorld.make(
            livePIDs: { listed ? [] : [6001] }, appRunning: RunningDesktop(),
            anchorResolver: { _ in terminalAnchor }, conversationSight: { await mac.sight(of: $0) },
            claudeActivations: { activations }, registryLivePIDs: { listed ? [] : [6001] }, clock: { Self.now }
        ) { dirs in
            _ = try ClaudeReadLayerWorld.writeTranscript(
                dirs: dirs, name: Self.sessionKey, lines: lines, modifiedAt: Self.now.addingTimeInterval(-100))
            if listed {
                try Self.writeGuiEntry(dirs: dirs, category: row.summaryAtDiscovery)
            } else {
                try ClaudeReadLayerWorld.writeRegistryEntry(
                    dirs: dirs, pid: 6001, sessionID: Self.sessionKey, startedAt: Self.now.addingTimeInterval(-120))
            }
        }
        defer { Task { await world.teardown() } }
        let ask = row.asksWithChoices ? Self.choicesAsk : Self.ask

        var registry = AgentPresenceIndex()
        let discovery = await world.flatBatches()
        Self.reduce(discovery, into: &registry)
        world.tickTails()                                          // replay, then the reply wait
        await Self.reducePublished(world, into: &registry, neverWaiting: row.inFrontAtFirstRead)
        await Self.applyLiveness(world, to: &registry)

        let first = try Self.card(in: registry)
        #expect(first.boardState == row.boardStateAfterDiscovery)
        if row.boardStateAfterDiscovery == .approve {
            try Self.expectWaiting(first, in: registry, ask: ask)
        }
        switch row {
        case .summaryWrittenAfterSeen, .seenThenTailRestarts, .seenThenMonitoringSwitchedOffAndOn, .seenThenSessionResumes:
            try Self.writeGuiEntry(dirs: world.dirs, category: row.summaryAtDiscovery, openedAfterTheTurn: true)
            await world.reconcileSources()
            Self.reduce(await world.flatBatches(), into: &registry)
            try Self.expectSeen(try Self.card(in: registry), in: registry)
        default: break
        }

        switch row {
        case .userReplies:
            try Self.append(Self.promptLine(promptID: "turn-2", text: "Postgres", offset: -1), to: world)
            world.tickTails()
        case .summarySettles:
            try Self.writeGuiEntry(dirs: world.dirs, category: "completed")
            await world.reconcileSources()
        case .userRepliesUnderTheSameTurnID:
            try Self.append(Self.promptLine(promptID: "turn-1", text: "Postgres", offset: -2), to: world)
            try Self.append(Self.endTurnLine(uuid: "line-a2", text: Self.laterReply, offset: -1), to: world)
            world.tickTails()
        case .conversationArchived:
            try Self.writeGuiEntry(
                dirs: world.dirs, category: row.summaryAtDiscovery, isArchived: true, openedAfterTheTurn: true)
            await world.reconcileSources()
        case .blockedSummaryAfterTheChoices:
            let request = try Self.pendingRequestKeys(in: registry)
            for category in ["blocked", "completed"] {
                try Self.writeGuiEntry(dirs: world.dirs, category: category)
                await world.reconcileSources()
                Self.reduce(await world.flatBatches(), into: &registry)
                #expect(try Self.pendingRequestKeys(in: registry) == request)
            }
        case .summaryWrittenAfterTheTurnEnds, .inFrontWhenTheSummaryComesLater, .summaryWrittenAfterSeen:
            try Self.writeGuiEntry(dirs: world.dirs, category: "blocked")
            await world.reconcileSources()
        case .summaryOfAnEarlierLine, .terminalSessionWithChoices, .inFrontAtTurnEnd:
            break
        case .claudeComesToTheFrontOnIt, .claudeComesToTheFrontElsewhere:
            claudeComesToTheFront.yield()
            await eventuallyHolds("the Mac is read again") { await mac.reads == 2 }
            if row == .claudeComesToTheFrontOnIt {
                await Self.reducePublished(world, into: &registry, neverWaiting: false)
                claudeComesToTheFront.yield()                      // nothing waits unseen any more
            }
        case .openedOnTheMac, .openedOnTheMacWithChoicesWithdrawn:
            try Self.writeGuiEntry(dirs: world.dirs, category: "blocked", openedAfterTheTurn: true)
            await world.reconcileSources()
        case .openedOnTheMacWithChoicesOffered, .openedOnTheMacWithChoicesAndACompletedSummary,
             .openedOnTheMacWithChoicesAndNoAsk:
            try Self.writeGuiEntry(dirs: world.dirs, category: row.summaryAtDiscovery, openedAfterTheTurn: true)
            await world.reconcileSources()
        case .sessionEndsWithChoicesOffered:
            Self.endSession(in: &registry)
            #expect(registry.presentPresences[Self.sessionID] == nil)
            await Self.applyLiveness(world, to: &registry, at: Self.now.addingTimeInterval(2))
        case .openedOnTheMacAfterTheSessionEnded:
            Self.endSession(in: &registry)
            try Self.writeGuiEntry(dirs: world.dirs, category: "blocked", openedAfterTheTurn: true)
            await world.reconcileSources()
            Self.reduce(await world.flatBatches(), into: &registry)
            await Self.applyLiveness(world, to: &registry, at: Self.now.addingTimeInterval(2))
        case .seenThenSessionResumes:
            try Self.writeGuiEntry(dirs: world.dirs, category: "blocked")
            await world.reconcileSources()
            Self.endSession(in: &registry)
            let resumedAt = Self.now.addingTimeInterval(2)
            Self.reduce([AgentObservation(
                sessionID: Self.sessionID, occurredAt: resumedAt, observedAt: resumedAt,
                evidence: .directEvent, payload: .session(.started))], into: &registry)
            await Self.applyLiveness(world, to: &registry, at: Self.now.addingTimeInterval(3))
        case .monitoringSwitchedOffAndOn, .seenThenMonitoringSwitchedOffAndOn:
            if row == .seenThenMonitoringSwitchedOffAndOn {
                try Self.writeGuiEntry(dirs: world.dirs, category: "blocked")
                await world.reconcileSources()
            }
            await world.ingress.deactivate()
            Self.endSession(in: &registry)
            #expect(registry.presentPresences[Self.sessionID] == nil)
            await world.ingress.activate()
            world.tickTails()
            Self.reduce(await world.flatBatches(), into: &registry)
            await Self.applyLiveness(world, to: &registry, at: Self.now.addingTimeInterval(2))
        case .entryBrieflyUnreadable:
            try FileManager.default.removeItem(at: Self.guiEntryURL(dirs: world.dirs))
            await world.reconcileSources()
            try Self.append(#"{"type":"ai-title","aiTitle":"Storage setup"}"#, to: world)
            world.tickTails()
            Self.reduce(await world.flatBatches(), into: &registry)
            try Self.expectWaiting(try Self.card(in: registry), in: registry, ask: ask)
            try Self.writeGuiEntry(dirs: world.dirs, category: "blocked")
            await world.reconcileSources()
        case .turnOpensAndClosesWithoutANewTurn:
            try Self.writeGuiEntry(
                dirs: world.dirs, category: "blocked", turnOpenAt: Self.now.timeIntervalSince1970 * 1_000)
            await world.reconcileSources()
            Self.reduce(await world.flatBatches(), into: &registry)
            #expect(try Self.card(in: registry).boardState == .check)
            try Self.writeGuiEntry(dirs: world.dirs, category: "blocked")
            await world.reconcileSources()
        case .tailRestarts, .seenThenTailRestarts:
            if row == .seenThenTailRestarts {
                try Self.writeGuiEntry(dirs: world.dirs, category: "blocked")
                await world.reconcileSources()
            }
            await world.ingress.deactivate()
            await world.ingress.activate()
            world.tickTails()
            registry = AgentPresenceIndex()
            Self.reduce(discovery, into: &registry)
            Self.reduce(await world.flatBatches(), into: &registry)
            await Self.applyLiveness(world, to: &registry)
        }
        await Self.reducePublished(world, into: &registry, neverWaiting: row.inFrontAtFirstRead)

        if row == .claudeComesToTheFrontOnIt { #expect(await mac.reads == 2) }

        let after = try Self.card(in: registry)
        switch row.end {
        case .waiting:
            try Self.expectWaiting(after, in: registry, ask: ask)
        case .seen:
            try Self.expectSeen(after, in: registry)
        case .completed(let reply):
            #expect(after.boardState == .check)
            #expect(after.replyText == reply)
        case .working:
            #expect(after.boardState == .run)
            #expect(after.replyText.isEmpty)
        }
        if case .waiting = row.end { return }
        #expect(try #require(registry.presentPresences[Self.sessionID]).inputInbox.pendingUserActions.isEmpty)
        #expect(after.interaction?.question == "Open this session on Mac.")
    }

    /// The user sees the first wait, then the next turn ends blocked too: it waits again, with the ask its own next-step
    /// box call, or the lack of one, gives it, until that reply is seen as well.
    @Test(arguments: [false, true])
    func laterBlockedTurnReplacesTheWaitAndItsChoices(laterTurnOffersChoices: Bool) async throws {
        var lines = [Self.promptLine(promptID: "turn-1", text: "Set up storage", offset: -120)]
        if !laterTurnOffersChoices {
            lines += Self.nextStepLines(callID: "wrap-1", choices: ["SQLite", "Postgres"], offset: -104)
        }
        lines.append(Self.endTurnLine(uuid: "line-a1", text: Self.reply, offset: -100))
        let firstAsk = laterTurnOffersChoices ? Self.ask : Self.choicesAsk
        let secondAsk = laterTurnOffersChoices ? Self.laterChoicesAsk : Self.laterAsk
        let world = try await ClaudeReadLayerWorld.make(
            livePIDs: { [] }, appRunning: RunningDesktop(), clock: { Self.now }
        ) { dirs in
            _ = try ClaudeReadLayerWorld.writeTranscript(
                dirs: dirs, name: Self.sessionKey, lines: lines, modifiedAt: Self.now.addingTimeInterval(-100))
            try Self.writeGuiEntry(dirs: dirs, category: "blocked")
        }
        defer { Task { await world.teardown() } }

        var registry = AgentPresenceIndex()
        Self.reduce(await world.flatBatches(), into: &registry)
        world.tickTails()
        Self.reduce(await world.flatBatches(), into: &registry)
        await Self.applyLiveness(world, to: &registry)
        try Self.expectWaiting(try Self.card(in: registry), in: registry, ask: firstAsk)
        try Self.writeGuiEntry(dirs: world.dirs, category: "blocked", openedAfterTheTurn: true)
        await world.reconcileSources()
        Self.reduce(await world.flatBatches(), into: &registry)
        try Self.expectSeen(try Self.card(in: registry), in: registry)

        try Self.append(Self.promptLine(promptID: "turn-2", text: "Postgres", offset: -90), to: world)
        if laterTurnOffersChoices {
            for line in Self.nextStepLines(
                callID: "wrap-2", choices: ["Add it", "Skip it"], ask: Self.laterChoicesAsk, offset: -84) {
                try Self.append(line, to: world)
            }
        }
        try Self.append(Self.endTurnLine(uuid: "line-a2", text: Self.laterReply, offset: -80), to: world)
        world.tickTails()
        Self.reduce(await world.flatBatches(), into: &registry)
        try Self.writeGuiEntry(dirs: world.dirs, category: "blocked", ask: Self.laterAsk, lineID: "line-a2")
        await world.reconcileSources()
        Self.reduce(await world.flatBatches(), into: &registry)
        try Self.expectWaiting(
            try Self.card(in: registry), in: registry, ask: secondAsk, reply: Self.laterReply)

        try Self.writeGuiEntry(
            dirs: world.dirs, category: "blocked", openedAfterTheTurn: true, ask: Self.laterAsk, lineID: "line-a2")
        await world.reconcileSources()
        Self.reduce(await world.flatBatches(), into: &registry)

        try Self.expectSeen(try Self.card(in: registry), in: registry, reply: Self.laterReply)
    }

    /// How a turn Claude started itself ends.
    enum SelfStartedTurnEnd: CaseIterable, Sendable {
        /// The next-step box offers choices.
        case choices
        /// The reply asks in plain text, which only the desktop app's blocked summary marks.
        case plainAsk
        /// The reply only reports: the next-step box offers nothing and the desktop app summarizes it as completed.
        case reportOnly

        var nextStepCall: [String] {
            switch self {
            case .choices:
                ClaudeReplyWaitTests.nextStepLines(callID: "wrap-2", choices: ["SQLite", "Postgres"], offset: -103)
            case .plainAsk: []
            case .reportOnly:
                ClaudeReplyWaitTests.nextStepLines(callID: "wrap-2", choices: [], ask: nil, offset: -103)
            }
        }

        var summaryCategory: String { self == .reportOnly ? "completed" : "blocked" }

        /// The ask the card waits with; nil when the turn asks nothing.
        var ask: String? {
            switch self {
            case .choices: ClaudeReplyWaitTests.choicesAsk
            case .plainAsk: ClaudeReplyWaitTests.ask
            case .reportOnly: nil
            }
        }
    }

    /// Claude starts a turn on its own for another session's message or a finished background task. The hook opens that
    /// turn, which ends the wait of the turn before. The card waits again only when the new turn asks the user, also after
    /// the transcript is read again, until the conversation is opened on the Mac; a reply that only reports never waits.
    @Test(arguments: ["peer", "task-notification"], SelfStartedTurnEnd.allCases)
    func turnClaudeStartedItselfWaitsOnlyWhenItAsks(origin: String, end: SelfStartedTurnEnd) async throws {
        let earlierReply = "Started in the background."
        var lines = [Self.promptLine(promptID: "turn-1", text: "Set up storage", offset: -120)]
        lines += Self.nextStepLines(callID: "wrap-1", choices: ["Wait", "Stop"], offset: -114)
        lines.append(Self.endTurnLine(uuid: "line-a0", text: earlierReply, offset: -110))
        let world = try await ClaudeReadLayerWorld.make(
            livePIDs: { [] }, appRunning: RunningDesktop(), clock: { Self.now }
        ) { dirs in
            _ = try ClaudeReadLayerWorld.writeTranscript(
                dirs: dirs, name: Self.sessionKey, lines: lines, modifiedAt: Self.now.addingTimeInterval(-110))
            try Self.writeGuiEntry(dirs: dirs, category: nil, lineID: "line-a0")
        }
        defer { Task { await world.teardown() } }

        var registry = AgentPresenceIndex()
        let discovery = await world.flatBatches()
        Self.reduce(discovery, into: &registry)
        world.tickTails()
        Self.reduce(await world.flatBatches(), into: &registry)
        await Self.applyLiveness(world, to: &registry)
        try Self.expectWaiting(
            try Self.card(in: registry), in: registry, ask: Self.choicesAsk, reply: earlierReply)

        let prompt = origin == "peer"
            ? "<agent-message>The schema is ready.</agent-message>"
            : "<task-notification><status>completed</status></task-notification>"
        let startedAt = Self.now.addingTimeInterval(-105)
        Self.reduce(try ClaudeObservationAdapter.observations(
            frameID: "frame",
            payload: JSONSerialization.data(withJSONObject: [
                "hook_event_name": "UserPromptSubmit", "session_id": Self.sessionKey,
                "prompt_id": "turn-2", "prompt": prompt,
            ]),
            context: HookInvocationContext(
                bundleIdentifier: "com.anthropic.claudefordesktop", capturedAt: startedAt,
                cwd: "/tmp/proj", parentPid: nil, termProgram: nil, termSessionId: nil, tmuxPane: nil, tty: nil),
            deliveryMode: .fireAndForget, observedAt: startedAt
        ).get(), into: &registry)
        try Self.append(Self.promptLine(promptID: "turn-2", text: prompt, offset: -105, origin: origin), to: world)
        world.tickTails()
        Self.reduce(await world.flatBatches(), into: &registry)
        try Self.expectWorking(in: registry)

        for line in end.nextStepCall {
            try Self.append(line, to: world)
        }
        try Self.append(Self.endTurnLine(uuid: "line-a1", text: Self.reply, offset: -100), to: world)
        world.tickTails()
        Self.reduce(await world.flatBatches(), into: &registry)
        // Choices wait before the list says anything about the turn.
        try Self.expectCard(in: registry, ask: end == .choices ? end.ask : nil)
        try Self.writeGuiEntry(dirs: world.dirs, category: end.summaryCategory)
        await world.reconcileSources()
        Self.reduce(await world.flatBatches(), into: &registry)
        try Self.expectCard(in: registry, ask: end.ask)

        await world.ingress.deactivate()
        await world.ingress.activate()
        world.tickTails()
        registry = AgentPresenceIndex()
        Self.reduce(discovery, into: &registry)
        Self.reduce(await world.flatBatches(), into: &registry)
        await Self.applyLiveness(world, to: &registry)
        try Self.expectCard(in: registry, ask: end.ask)

        try Self.writeGuiEntry(dirs: world.dirs, category: end.summaryCategory, openedAfterTheTurn: true)
        await world.reconcileSources()
        Self.reduce(await world.flatBatches(), into: &registry)
        if end == .reportOnly {
            try Self.expectCard(in: registry, ask: nil)
        } else {
            try Self.expectSeen(try Self.card(in: registry), in: registry)
        }

        guard end == .choices else { return }
        try Self.append(Self.promptLine(promptID: "turn-3", text: "Postgres", offset: -1), to: world)
        world.tickTails()
        Self.reduce(await world.flatBatches(), into: &registry)
        try Self.expectWorking(in: registry)
    }

    // MARK: - Fixtures

    private static func reduce(_ observations: [AgentObservation], into registry: inout AgentPresenceIndex) {
        for observation in observations {
            registry = AgentObservationReducer.reduce(observation, in: registry).registry
        }
    }

    /// Reduces batch by batch, as each is published on its own. `neverWaiting` holds the card to asking nothing after
    /// every one of them.
    private static func reducePublished(
        _ world: ClaudeReadLayerWorld, into registry: inout AgentPresenceIndex, neverWaiting: Bool
    ) async {
        for batch in await world.drainBatches() {
            reduce(batch, into: &registry)
            // Every record, not only the present ones: no probe has run for this batch.
            if neverWaiting { #expect(registry.allPresences[sessionID]?.inputInbox.pendingUserActions.isEmpty != false) }
        }
    }

    /// The desktop app's `SessionEnd` hook, or the end sent when monitoring is switched off, a second after `now`.
    private static func endSession(in registry: inout AgentPresenceIndex) {
        let endedAt = now.addingTimeInterval(1)
        reduce([AgentObservation(
            sessionID: sessionID, occurredAt: endedAt, observedAt: endedAt,
            evidence: .directEvent, payload: .session(.ended))], into: &registry)
    }

    private static func applyLiveness(
        _ world: ClaudeReadLayerWorld, to registry: inout AgentPresenceIndex, at checkedAt: Date = now
    ) async {
        let evidence = MergingEvidenceSource(
            targets: { [ingress = world.ingress] in await LivenessProbeTarget.tracked(by: ingress) },
            probe: world.reachability,
            logLabel: "claude.liveness.test")
        var rounds = evidence.evidence.makeAsyncIterator()
        await evidence.activate()
        await evidence.probeOnce()
        for fact in await rounds.next()?.facts ?? [] {
            registry = LivenessReducer.reduce(
                SessionLivenessEvent(sessionID: fact.sessionID, liveness: fact.liveness, checkedAt: checkedAt), in: registry
            ).registry
        }
    }

    private static func expectWaiting(
        _ card: TaskCardSnapshot, in registry: AgentPresenceIndex, ask: String = Self.ask, reply: String = Self.reply
    ) throws {
        #expect(card.boardState == .approve)
        #expect(card.progressText == ask)
        #expect(card.replyText == reply)
        #expect(card.interaction?.kind == .hostHandoff)
        #expect(card.interaction?.question == ask)
        #expect(card.interaction?.options.map(\.label) == ["Open on Mac"])
        #expect(try #require(registry.presentPresences[sessionID]).inputInbox.pendingUserActions.count == 1)
    }

    private static func expectCompleted(
        _ card: TaskCardSnapshot, in registry: AgentPresenceIndex, reply: String = Self.reply
    ) throws {
        #expect(card.boardState == .check)
        #expect(card.replyText == reply)
        #expect(try pendingRequestKeys(in: registry).isEmpty)
    }

    /// The card of a reply the user has seen: idle, keeping the reply, asking nothing.
    private static func expectSeen(
        _ card: TaskCardSnapshot, in registry: AgentPresenceIndex, reply: String = Self.reply
    ) throws {
        #expect(card.boardState == .idle)
        #expect(card.replyText == reply)
        #expect(try pendingRequestKeys(in: registry).isEmpty)
    }

    /// A waiting card that carries `ask`, or with no `ask` the completed turn's card.
    private static func expectCard(in registry: AgentPresenceIndex, ask: String?) throws {
        let card = try Self.card(in: registry)
        if let ask {
            try expectWaiting(card, in: registry, ask: ask)
        } else {
            try expectCompleted(card, in: registry)
        }
    }

    private static func expectWorking(in registry: AgentPresenceIndex) throws {
        #expect(try card(in: registry).boardState == .run)
        #expect(try pendingRequestKeys(in: registry).isEmpty)
    }

    private static func pendingRequestKeys(in registry: AgentPresenceIndex) throws -> [String] {
        try #require(registry.presentPresences[sessionID]).inputInbox.pendingUserActions.map(\.id.requestKey)
    }

    private static func append(_ line: String, to world: ClaudeReadLayerWorld) throws {
        let transcript = ClaudeReadLayerWorld.transcriptURL(dirs: world.dirs, name: sessionKey)
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
        try handle.close()
    }

    private static func card(in registry: AgentPresenceIndex) throws -> TaskCardSnapshot {
        let snapshot = AgentMonitorSnapshot(presences: registry.presentPresences)
        let board = AgentTaskBoardProjection().makeTaskBoard(from: snapshot, generatedAt: now)
        #expect(board.cards.count == 1)
        return try #require(board.cards.first)
    }

    private static func timestamp(_ offset: TimeInterval) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: now.addingTimeInterval(offset))
    }

    private static func promptLine(
        promptID: String, text: String, offset: TimeInterval, origin: String = "human"
    ) -> String {
        """
        {"type":"user","uuid":"user-\(promptID)","promptId":"\(promptID)","origin":{"kind":"\(origin)"},\
        "message":{"content":"\(text)"},"timestamp":"\(timestamp(offset))","cwd":"/tmp/proj"}
        """
    }

    private static func endTurnLine(uuid: String, text: String, offset: TimeInterval) -> String {
        """
        {"type":"assistant","uuid":"\(uuid)","isSidechain":false,"message":{"role":"assistant",\
        "stop_reason":"end_turn","content":[{"type":"text","text":"\(text)"}]},\
        "timestamp":"\(timestamp(offset))","cwd":"/tmp/proj"}
        """
    }

    /// The desktop app's next-step box: the agent's `wrap_up` call, whose actions become buttons under the reply, and
    /// its result. No `choices` leaves `actions` out of the call, and no `ask` leaves out `ask`.
    private static func nextStepLines(
        callID: String, choices: [String], ask: String? = Self.choicesAsk, offset: TimeInterval
    ) -> [String] {
        let labels = choices.map { #"{"label":"\#($0)"}"# }.joined(separator: ",")
        let actions = choices.isEmpty ? "" : #","actions":[\#(labels)]"#
        let question = ask.map { #","ask":"\#($0)""# } ?? ""
        return [
            """
            {"type":"assistant","uuid":"line-\(callID)","isSidechain":false,"message":{"role":"assistant",\
            "stop_reason":"tool_use","content":[{"type":"tool_use","id":"\(callID)","name":"mcp__ccd_turn__wrap_up",\
            "input":{"recap":"Storage is next."\(question)\(actions)}}]},\
            "timestamp":"\(timestamp(offset))","cwd":"/tmp/proj"}
            """,
            """
            {"type":"user","message":{"content":[{"tool_use_id":"\(callID)","type":"tool_result","content":"shown"}]},\
            "timestamp":"\(timestamp(offset + 1))","cwd":"/tmp/proj"}
            """,
        ]
    }

    /// The conversation's list entry. `category` nil writes no summary yet; the summary describes `lineID`, which the
    /// entry also names as its latest assistant line. `openedAfterTheTurn` stamps the user's navigation into the
    /// conversation after the turn ended, and otherwise before it.
    private static func writeGuiEntry(
        dirs: ClaudeReadLayerFixtureDirs, category: String?, isArchived: Bool = false, turnOpenAt: Double? = nil,
        openedAfterTheTurn: Bool = false, ask: String = Self.ask, lineID: String = "line-a1"
    ) throws {
        var fields: [String: Any] = [
            "lastAssistantUuid": lineID,
            "lastAssistantCliSessionId": sessionKey,
            "lastTurnEdgeAt": now.addingTimeInterval(-100).timeIntervalSince1970 * 1_000,
            "lastFocusedAt": focusStamp(openedAfterTheTurn: openedAfterTheTurn),
        ]
        // The desktop app writes `turnOpenAt` only while a turn is open.
        if let turnOpenAt { fields["turnOpenAt"] = turnOpenAt }
        if let category {
            fields["postTurnSummary"] = [
                "status_category": category, "needs_action": category == "blocked" ? ask : "",
                "status_detail": "", "summarizes_uuid": lineID,
            ]
        }
        try ClaudeReadLayerWorld.writeGuiEntry(
            dirs: dirs, cliSessionID: sessionKey, title: "Storage",
            lastActivityAt: now.addingTimeInterval(-100), createdAt: now.addingTimeInterval(-120),
            isArchived: isArchived, extraFields: fields)
    }

    private static func focusStamp(openedAfterTheTurn: Bool) -> Double {
        now.addingTimeInterval(openedAfterTheTurn ? -10 : -110).timeIntervalSince1970 * 1_000
    }

    private static func guiEntryURL(dirs: ClaudeReadLayerFixtureDirs) -> URL {
        dirs.guiStoreDir
            .appendingPathComponent("account-uuid", isDirectory: true)
            .appendingPathComponent("org-uuid", isDirectory: true)
            .appendingPathComponent("local_\(sessionKey).json")
    }

    private actor MacInFront {
        private var next: ClaudeConversationSight
        private let later: ClaudeConversationSight
        private(set) var reads = 0

        init(atFirstRead: Bool, later: ClaudeConversationSight) {
            next = atFirstRead ? .inFront : .notSeen(reason: "Claude is not frontmost")
            self.later = later
        }

        func sight(of guiSessionID: String) -> ClaudeConversationSight {
            reads += 1
            defer { next = later }
            return guiSessionID == "local_\(ClaudeReplyWaitTests.sessionKey)" ? next : .notSeen(reason: "another page")
        }
    }

    private struct RunningDesktop: AgentAppRunStateSource {
        func isRunning() async -> Bool { true }
        func runningHostProcess() async -> AgentHostProcess? {
            AgentHostProcess(pid: 7_001, launchTime: ClaudeReplyWaitTests.now.addingTimeInterval(-60))
        }
    }
}
