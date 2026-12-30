import Foundation
import SlashVibeDeviceProtocols
import SlashVibeDomain

/// The reply-wait state of one tracked Claude transcript (design/agents/claude.md "Reply wait").
///
/// A main turn the transcript has shown completed waits for the user's reply when it offered choices in the desktop app's
/// next-step box, or when the desktop app's GUI list summarizes it as blocked. The turn's latest next-step call decides
/// which. Choices with an ask need no summary and ignore what it says. A blocked summary is placed only once it names the
/// transcript's latest assistant line, so a summary the desktop app has not rewritten yet never lands on a later turn.
///
/// The wait is a source-only user action on the current main turn, dated when the reply came out. It resolves as seen
/// once the user has opened the conversation on the Mac since the turn ended, or had it in front when the reply came out or
/// when Claude next came to the front, with or without choices; a reply already seen is requested and resolved in one
/// batch, so it never shows as waiting. It resolves at the source when the list entry rules a wait out, or its summary
/// stops being current; a missing entry is unknown, so it resolves nothing and places nothing. A new main turn replaces
/// the old turn and its request in the reduction, so no resolution is sent for a turn that is no longer current.
///
/// The transcript side is fed line by line (`read`); the decision runs after every transcript batch and every GUI list
/// delivery (`reconcile`), so whichever of the two arrives last places the wait.
struct ClaudeReplyWaitTracker {

    /// Who asks the user in a reply wait: the agent itself, not an MCP server.
    static let requester = "Claude"

    /// Where a (re)started tail is in its replay. A reduction rebuilt from the replay may have lost the placed wait, so the
    /// wait is sent once more after the replay has shown the current turn's end, and not before: sent earlier, it could
    /// land on the turn while it is still working and be resolved by the turn end.
    private enum Replay {
        case settled
        case awaitingTurnEnd
        case resendDue
    }

    /// What is waiting: a reply, named by its assistant line, on a main turn. Another ask for the same line, such as a
    /// summary written after the choices placed the wait, is the same wait and is not sent again.
    private struct Wait: Equatable {
        let turnKey: String
        let lineID: String
    }

    /// A wait sent to the reduction, with the request key, the ask and the reply's time it was sent with.
    private struct Placement {
        let wait: Wait
        let requestKey: String
        let ask: String
        let repliedAt: Date
        var isSeen = false
    }

    /// What the Mac showed of a reply's conversation: at its turn end, or in front when read again; `sight` is nil while the
    /// turn-end read is pending. Kept by reply, so a replay of the same completion does not read it again, and a summary
    /// written later still has it.
    private struct ReplySight {
        let lineID: String
        var sight: ClaudeConversationSight?
    }

    /// The main turn whose `.completed` the transcript has shown, while it is still the current one.
    private var completedTurnKey: String?
    /// When that completion was written, and the assistant line that wrote it.
    private var completedAt: Date?
    private var completedLineID: String?
    private var replySight: ReplySight?
    /// `uuid` of the latest main-chain assistant line of the current turn.
    private var lastAssistantLineID: String?
    /// The current turn's latest next-step box call.
    private var nextStep = ClaudeTranscriptParser.NextStep.noChoices
    private var placed: Placement?
    /// Numbers the placements, so a wait placed again after its resolution gets a new request key: the reduction does
    /// not revive a resolved request.
    private var placementCount = 0
    private var replay = Replay.settled
    /// The summarized line last reported as not matching the transcript, so the report is written once.
    private var reportedStaleLineID: String?

    /// Folds one parsed transcript line. `previousTurnKey` is the current main turn before the line.
    mutating func read(_ output: ClaudeTranscriptParser.Output, previousTurnKey: String?) {
        if let turnKey = output.turnKeyUpdate {
            let isNewTurn = turnKey != previousTurnKey
            // A prompt that follows the turn's completion opens a new round even under the same turn id, so the reply and
            // the choices before it decide nothing any more. A restarted tail replays from that prompt and reads the same.
            if isNewTurn || completedTurnKey != nil {
                completedTurnKey = nil
                lastAssistantLineID = nil
                nextStep = .noChoices
            }
            if isNewTurn, replay == .awaitingTurnEnd { replay = .resendDue }
        }
        if let lineID = output.assistantLineID {
            lastAssistantLineID = lineID
        }
        if let latest = output.nextStep {
            nextStep = latest
        }
        for observation in output.observations {
            guard case .turn(let turnKey, nil, let turnObservation) = observation.payload else { continue }
            switch turnObservation {
            case .completed:
                completedTurnKey = turnKey
                completedAt = observation.occurredAt
                completedLineID = output.assistantLineID
            case .failed, .aborted: completedTurnKey = nil
            case .started, .progress, .todoList: continue
            }
            if replay == .awaitingTurnEnd { replay = .resendDue }
        }
    }

    mutating func restartReplay() {
        replay = .awaitingTurnEnd
    }

    /// The reply that completed the turn, the first time it is asked for after any replay has reached it: the caller reads
    /// what the Mac shows and hands it to `noteSight`. No wait is decided on that reply until then.
    mutating func takeUnreadTurnEnd(currentTurnKey: String?) -> String? {
        guard replay != .awaitingTurnEnd, let turnKey = currentTurnKey, completedTurnKey == turnKey,
              let lineID = completedLineID, lineID == lastAssistantLineID, replySight?.lineID != lineID else { return nil }
        replySight = ReplySight(lineID: lineID)
        return lineID
    }

    /// The reply of the placed wait on the current turn while the user has not seen it: the only thing another look at the
    /// Mac can settle. `repliedAt` orders the looks when several conversations wait.
    func unseenReply(currentTurnKey: String?) -> (lineID: String, repliedAt: Date)? {
        guard replay != .awaitingTurnEnd, let placed, !placed.isSeen, placed.wait.turnKey == currentTurnKey,
              placed.wait.lineID == lastAssistantLineID, replySight?.lineID == placed.wait.lineID else { return nil }
        return (placed.wait.lineID, placed.repliedAt)
    }

    /// The answer is dropped once another reply has been taken: it describes an earlier moment. A reply once found in
    /// front stays so.
    mutating func noteSight(_ sight: ClaudeConversationSight, replyLineID: String) {
        guard replySight?.lineID == replyLineID, replySight?.sight != .inFront else { return }
        replySight?.sight = sight
    }

    /// The observations that bring the reduction to the current wait: a resolution of the previous wait on the same turn,
    /// a request for the new one, its resolution once it is seen, or nothing. `entry` is the GUI list's reading, nil when
    /// the session has no list entry: a file being rewritten or deleted reads the same, so a missing entry is
    /// unknown and keeps the wait already placed on the current turn.
    mutating func reconcile(
        _ entry: ClaudeCodeGUISessionEntry?,
        currentTurnKey: String?,
        sessionID: SessionID,
        now: Date
    ) -> [AgentObservation] {
        guard replay != .awaitingTurnEnd else { return [] }
        // A wait sent before the turn end is read would show as waiting for a reply the user may be looking at.
        if let replySight, replySight.sight == nil, replySight.lineID == lastAssistantLineID { return [] }
        let wanted: (wait: Wait, ask: String, repliedAt: Date)?
        if let entry {
            wanted = currentWait(entry.replyWait, currentTurnKey: currentTurnKey, sessionID: sessionID)
        } else if let placed, placed.wait.turnKey == currentTurnKey {
            wanted = (placed.wait, placed.ask, placed.repliedAt)
        } else {
            wanted = nil
        }
        let isPlaced = placed?.wait == wanted?.wait
        let becomesSeen = wanted.map { wanted in
            !(isPlaced && placed?.isSeen == true) && isSeen(wanted.wait, opened: entry?.opened)
        } ?? false
        guard !isPlaced || becomesSeen || replay == .resendDue else { return [] }
        replay = .settled
        var batch: [AgentObservation] = []
        if let previous = placed, !isPlaced, previous.wait.turnKey == currentTurnKey {
            batch.append(observation(previous, update: .resolved(.resolvedAtSource), sessionID: sessionID, now: now))
        }
        guard let wanted else {
            placed = nil
            return batch
        }
        var placement: Placement
        if let placed, isPlaced {
            placement = placed
        } else {
            placementCount += 1
            placement = Placement(
                wait: wanted.wait,
                requestKey: "\(UserActionRequest.replyWaitKeyPrefix)\(wanted.wait.lineID)#\(placementCount)",
                ask: wanted.ask,
                repliedAt: wanted.repliedAt)
        }
        if becomesSeen { placement.isSeen = true }
        placed = placement
        let request = UserActionRequestObservation(
            elicitationKey: placement.requestKey,
            server: Self.requester,
            responseCapability: .sourceOnly,
            prompt: UserActionPrompt(message: placement.ask, destination: .mainWindow))
        batch.append(observation(
            placement, update: .requested(.userAction(request)), sessionID: sessionID,
            occurredAt: placement.repliedAt, now: now))
        if placement.isSeen {
            batch.append(observation(placement, update: .resolved(.seen), sessionID: sessionID, now: now))
        }
        if becomesSeen || !isPlaced {
            report(placement, opened: entry?.opened, sessionID: sessionID)
        }
        return batch
    }

    /// Seen on the Mac: the conversation was opened since the turn ended, or was found in front.
    private func isSeen(_ wait: Wait, opened: ClaudeGUIOpened?) -> Bool {
        if opened == .sinceTurnEnd(replyLineID: wait.lineID) { return true }
        return replySight?.lineID == wait.lineID && replySight?.sight == .inFront
    }

    /// Why a placed wait shows as waiting, or that it was seen.
    private func report(_ placement: Placement, opened: ClaudeGUIOpened?, sessionID: SessionID) {
        let outcome: String
        if placement.isSeen {
            outcome = "replyWait.seen"
        } else {
            let sight = replySight?.lineID == placement.wait.lineID ? replySight?.sight : nil
            let atTurnEnd: String = switch sight {
            case .notSeen(let reason)?: reason
            case .inFront?, nil: "not read"
            }
            let sinceTurnEnd: String = switch opened {
            case .unreadable(let reason)?: reason
            case .sinceTurnEnd?: "opened after another reply"
            case .notSinceTurnEnd?: "not opened on the Mac"
            case nil: "no list entry"
            }
            outcome = "replyWait.unseen atTurnEnd=\"\(atTurnEnd)\" sinceTurnEnd=\"\(sinceTurnEnd)\""
        }
        SlashVibeLog.log(
            "\(outcome) session=claudeCode/\(String(sessionID.productSessionID.prefix(12))) "
                + "line=\(String(placement.wait.lineID.prefix(8)))",
            category: .agent,
            level: .notice
        )
    }

    /// The wait on the current turn, only once the transcript has shown that turn completed: from its choices, on its latest
    /// assistant line, or from a blocked summary, once that line is the summarized one.
    private mutating func currentWait(
        _ entryWait: ClaudeGUIReplyWait, currentTurnKey: String?, sessionID: SessionID
    ) -> (wait: Wait, ask: String, repliedAt: Date)? {
        guard entryWait != .ruledOut, let turnKey = currentTurnKey, completedTurnKey == turnKey,
              let completedAt else { return nil }
        if case .choices(let ask?) = nextStep, let lineID = lastAssistantLineID {
            return (Wait(turnKey: turnKey, lineID: lineID), ask, completedAt)
        }
        guard case .waiting(let ask, let summarizedLineID) = entryWait else { return nil }
        guard lastAssistantLineID == summarizedLineID else {
            if reportedStaleLineID != summarizedLineID {
                reportedStaleLineID = summarizedLineID
                SlashVibeLog.log(
                    "replyWait.skip session=claudeCode/\(String(sessionID.productSessionID.prefix(12))) "
                        + "reason=the summary names another line than the transcript's latest assistant line",
                    category: .agent,
                    level: .info
                )
            }
            return nil
        }
        return (Wait(turnKey: turnKey, lineID: summarizedLineID), ask, completedAt)
    }

    private func observation(
        _ placement: Placement, update: UserInputActivityUpdate, sessionID: SessionID,
        occurredAt: Date? = nil, now: Date
    ) -> AgentObservation {
        AgentObservation(
            sessionID: sessionID, occurredAt: occurredAt ?? now, observedAt: now,
            evidence: .persistedRecord,
            payload: .activity(turnKey: placement.wait.turnKey, observation: .userInput(UserInputActivityObservation(
                requestKey: placement.requestKey, kind: .userAction, update: update))))
    }
}
