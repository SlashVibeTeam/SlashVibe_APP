import Foundation
import SlashVibeDomain

/// Stateless parser from Grok Build's hook events → typed `AgentObservation` (hook integration chain;
/// design/agents/grok-build.md "Live events").
///
/// Events and fields follow the Grok 1.0.44 user guide `10-hooks.md` ("Hook Events", "Writing Hook Scripts", "Stop Decision
/// Control"): the payload is camelCase; the value of `hookEventName` is snake_case and the value of `hook_event_name` is Claude-style
/// PascalCase, and both spellings are accepted. The turn key is `promptId`, the same value as `_meta.promptId` on every line of the
/// session's `updates.jsonl` and `prompt_id` of `turn_completed`, so a live frame and the record reader name the same turn.
///
/// - Subagents: an event that carries `subagentType` belongs to the subagent's own session. It builds no card and is not attached to
///   the parent turn: the whole frame produces nothing.
/// - `Stop` completes a turn only with `reason == "end_turn"` or no reason; the extra `Stop` a closing session sends
///   (`channel_closed`, `shutdown`) is left to `SessionEnd`.
/// - Every event is fire-and-forget: a Grok hook cannot approve for the user (an `allow` only means "no objection"), so no event
///   waits for an answer.
/// - A missing required field or an unknown event name rejects the whole frame, recording the frameID and never the raw payload.
public enum GrokBuildObservationAdapter: HookObservationAdapter {
    public static func observations(
        frameID: String,
        payload: Data,
        context: HookInvocationContext,
        deliveryMode: DeliveryMode,
        observedAt: Date
    ) -> Result<[AgentObservation], HookAdapterRejection> {
        guard let root = try? JSONDecoder().decode(HookJSON.self, from: payload), root.object != nil else {
            return .failure(HookAdapterRejection(frameID: frameID, reason: "undecodable payload"))
        }
        let frame = Frame(frameID: frameID, root: root, context: context, observedAt: observedAt)
        guard let event = eventName(root) else {
            return .failure(frame.reject("missing hookEventName"))
        }
        guard let sessionID = frame.string("sessionId") ?? frame.string("session_id") else {
            return .failure(frame.reject("\(event) missing sessionId"))
        }
        if frame.string("subagentType") != nil { return .success([]) }
        let id = SessionID(product: .grokBuild, productSessionID: sessionID)

        let result: Result<[AgentObservation], HookAdapterRejection>
        switch event {
        case "SessionStart": result = .success(sessionStarted(frame, id: id))
        case "SessionEnd": result = .success([frame.observation(id, .session(.ended))])
        case "UserPromptSubmit": result = turnStarted(frame, id: id)
        case "PreToolUse": result = toolStarted(frame, id: id)
        case "PostToolUse": result = toolEnded(frame, id: id, failed: false)
        case "PostToolUseFailure": result = toolEnded(frame, id: id, failed: true)
        case "Stop": result = turnStopped(frame, id: id)
        case "StopFailure":
            result = turnEnded(frame, id: id, text: frame.string("errorDetails") ?? frame.string("lastAssistantMessage")) {
                .failed($0)
            }
        case "StopCancelled":
            result = turnEnded(frame, id: id, text: frame.string("reasonDetails") ?? frame.string("lastAssistantMessage")) {
                .aborted($0)
            }
        default:
            return .failure(frame.reject("unknown hook event: \(event)"))
        }
        return withApprovalPolicy(result, frame: frame, id: id)
    }

    // MARK: - Event name

    /// `hook_event_name` (PascalCase) first; a frame with only `hookEventName` (snake_case or camelCase) is turned into PascalCase.
    static func eventName(_ root: HookJSON) -> String? {
        if let pascal = HookText.sanitized(root.value(forKey: "hook_event_name")?.string) {
            return pascal
        }
        guard let raw = HookText.sanitized(root.value(forKey: "hookEventName")?.string) else { return nil }
        let words = raw.split(separator: "_")
        guard words.count > 1 || raw.first?.isLowercase == true else { return raw }
        return words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    // MARK: - Session

    private static func sessionStarted(_ frame: Frame, id: SessionID) -> [AgentObservation] {
        var observations = [
            frame.observation(id, .session(.started)),
            frame.observation(id, .session(.surface(.cli))),
        ]
        if let directory = frame.string("cwd") ?? HookText.sanitized(frame.context.cwd) {
            observations.append(frame.observation(id, .session(.descriptor(
                SessionDescriptorObservation(title: nil, workingDirectory: directory)
            ))))
        }
        if let anchor = TerminalContextAnchor.jumpAnchor(from: frame.context) {
            observations.append(frame.observation(id, .session(.jumpAnchor(anchor))))
        }
        return observations
    }

    /// `permissionMode` is common to every event: a frame that carries it adds a policy snapshot, and a change mid-session arrives
    /// with the next frame. `plan` is read-only planning, not an approval level, so it is unknown.
    private static func withApprovalPolicy(
        _ base: Result<[AgentObservation], HookAdapterRejection>,
        frame: Frame,
        id: SessionID
    ) -> Result<[AgentObservation], HookAdapterRejection> {
        guard case var .success(observations) = base, !observations.isEmpty,
              let mode = frame.string("permissionMode") else { return base }
        observations.append(frame.observation(id, .session(.approvalPolicy(
            approvalMode(permissionMode: mode),
            raw: RawApprovalPolicy(approvalPolicy: mode),
            reviewer: .unknown
        ))))
        return .success(observations)
    }

    static func approvalMode(permissionMode: String) -> ApprovalMode {
        switch permissionMode {
        case "default": .askAlways
        case "auto": .autoWithExceptions
        case "bypassPermissions": .autoAll
        default: .unknown
        }
    }

    // MARK: - Turn

    private static func turnStarted(_ frame: Frame, id: SessionID) -> Result<[AgentObservation], HookAdapterRejection> {
        guard let turnKey = frame.string("promptId") else {
            return .failure(frame.reject("UserPromptSubmit missing promptId"))
        }
        let start = TurnStartObservation(taskPrompt: frame.string("prompt"))
        var observations = [frame.observation(id, .turn(turnKey: turnKey, parentTurnKey: nil, observation: .started(start)))]
        // A Grok session opened before SlashVibe started sent its SessionStart to nobody: each turn start pushes the anchor once
        // more, and the reducer ignores a repeat.
        if let anchor = TerminalContextAnchor.jumpAnchor(from: frame.context) {
            observations.append(frame.observation(id, .session(.jumpAnchor(anchor))))
        }
        return .success(observations)
    }

    private static func turnStopped(_ frame: Frame, id: SessionID) -> Result<[AgentObservation], HookAdapterRejection> {
        if let reason = frame.string("reason"), reason != "end_turn" { return .success([]) }
        return turnEnded(frame, id: id, text: frame.string("lastAssistantMessage")) { .completed($0) }
    }

    private static func turnEnded(
        _ frame: Frame,
        id: SessionID,
        text: String?,
        outcome: (TurnCompletionObservation) -> TurnObservation
    ) -> Result<[AgentObservation], HookAdapterRejection> {
        // No `promptId` means Grok reports on the session, not on a turn (the guide's "Settle unconditionally when there is no
        // promptId"). A turn outcome needs a turn key, so such a frame produces nothing; the liveness probe settles the session.
        guard let turnKey = frame.string("promptId") else { return .success([]) }
        return .success([frame.observation(id, .turn(
            turnKey: turnKey, parentTurnKey: nil, observation: outcome(TurnCompletionObservation(text: text))
        ))])
    }

    // MARK: - Tool activity

    private static func toolStarted(_ frame: Frame, id: SessionID) -> Result<[AgentObservation], HookAdapterRejection> {
        guard let turnKey = frame.string("promptId") else {
            return .failure(frame.reject("PreToolUse missing promptId"))
        }
        guard let activityKey = frame.string("toolUseId") else {
            return .failure(frame.reject("PreToolUse missing toolUseId"))
        }
        guard let toolName = frame.string("toolName") else {
            return .failure(frame.reject("PreToolUse missing toolName"))
        }
        let operation = GrokBuildToolOperation.operation(toolName: toolName, toolInput: frame.root.value(forKey: "toolInput"))
        return .success([frame.observation(id, .activity(
            turnKey: turnKey,
            observation: .tool(ToolActivityObservation(activityKey: activityKey, update: .started(operation: operation)))
        ))])
    }

    private static func toolEnded(_ frame: Frame, id: SessionID, failed: Bool) -> Result<[AgentObservation], HookAdapterRejection> {
        let event = failed ? "PostToolUseFailure" : "PostToolUse"
        guard let turnKey = frame.string("promptId") else {
            return .failure(frame.reject("\(event) missing promptId"))
        }
        guard let activityKey = frame.string("toolUseId") else {
            return .failure(frame.reject("\(event) missing toolUseId"))
        }
        let update: ToolActivityUpdate = failed
            ? .failed(text: frame.string("error") ?? frame.string("errorDetails"))
            : .ended
        return .success([frame.observation(id, .activity(
            turnKey: turnKey,
            observation: .tool(ToolActivityObservation(activityKey: activityKey, update: update))
        ))])
    }

    // MARK: - Frame

    private struct Frame {
        let frameID: String
        let root: HookJSON
        let context: HookInvocationContext
        let observedAt: Date

        func string(_ key: String) -> String? {
            HookText.sanitized(root.value(forKey: key)?.string)
        }

        func reject(_ reason: String) -> HookAdapterRejection {
            HookAdapterRejection(frameID: frameID, reason: reason)
        }

        func observation(_ id: SessionID, _ payload: AgentObservationPayload) -> AgentObservation {
            AgentObservation(
                sessionID: id,
                occurredAt: context.capturedAt,
                observedAt: observedAt,
                evidence: .directEvent,
                payload: payload
            )
        }
    }
}

/// The `AgentOperation` of a Grok tool call, from `toolName` and `toolInput`. Grok's terminal tool is `run_terminal_command` (a
/// matcher also accepts Claude's `Bash` as its alias). Any other tool is summarized by one main input field, else shown by its
/// name alone, so the raw input never reaches the store.
enum GrokBuildToolOperation {
    static func operation(toolName: String, toolInput: HookJSON?) -> AgentOperation {
        if toolName == "run_terminal_command" || toolName == "Bash",
           let command = HookText.sanitized(toolInput?.value(forKey: "command")?.string) {
            return .shell(command: command)
        }
        return .tool(name: toolName, inputSummary: summarize(toolInput))
    }

    private static func summarize(_ input: HookJSON?) -> String? {
        guard let object = input?.object else { return nil }
        for key in ["target_file", "file_path", "path", "command", "pattern", "query", "url", "description"] {
            if let value = HookText.sanitized(object[key]?.string) { return value }
        }
        return nil
    }
}
