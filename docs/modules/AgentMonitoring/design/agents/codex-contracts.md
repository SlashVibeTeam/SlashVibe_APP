# Codex external contracts: monitoring points and response paths

A single user interaction can leave a tool call, a hook, a host request and a session record behind at the same time. SlashVibe correlates the available evidence into one pending item.

Use the [Codex profile](codex.md) to understand SlashVibe’s behavior and [support status](../../support-status.md#capability-by-agent) for available actions. This reference lists native events and response methods by behavior.

For a single interaction, find its row in the [catalog](#monitoring-point-catalog). Follow the relevant section on [approvals](#how-approvals-pass-through-hook-and-host), [questions](#synchronous-and-asynchronous-questions), [plans](#plan-confirmation-and-the-option-picker) or [MCP](#mcp-elicitation). Check [correlation keys](#cross-channel-correlation-and-response) before sending any response.

## Evidence

The Codex open-source baseline for the citations is commit [`7498521`](https://github.com/openai/codex/tree/7498521d288b9b3b96ffba4eedf089d8d6e06a84); the links under [Verification basis](#verification-basis) are pinned to it. A fact is of one of three kinds: **upstream source confirmed** (the execution path at that commit), **project implementation** (SlashVibe has the parsing or the response code) and **end-to-end verification** (the operation succeeded on the named host).

ChatGPT.app 26.1212.32238 no longer exposed the older desktop follower methods. An independent stdio client cannot answer requests owned by ChatGPT. SlashVibe uses the permission hook for supported desktop approvals.

On ChatGPT.app 26.1212.42035 the [Accessibility probe](../../../../../Tests/E2E/README.md#optional-macos-accessibility-check) could press a single choice for synchronous and asynchronous questions, allow a command once and deny it. The isolated test launched the target process with renderer accessibility enabled. The Screen experiment supplied request metadata through a test adapter. Identifying the exact pending request in an independently opened window remains unverified.

### What each entry point provides

| Entry | Who produces, who receives | SlashVibe's use | Response capability |
|---|---|---|---|
| Hook | Codex calls a local script | Session, turn, tool and subagent events | Direct terminals and Desktop can hold `PermissionRequest` for [manual approvals](codex.md#yield-rule) |
| Rollout | The engine writes the session JSONL, SlashVibe reads it | Activity, questions, plans and approval tier | Content and correlation keys only; the file has no response handle |
| App-server protocol | The engine sends requests and notifications over the host connection | The meaning of `item/...` events | The host can answer. Shared terminals also accept a subscribed client. |
| Daemon control socket | The local app-server daemon serves WebSocket on `~/.codex/app-server-control/app-server-control.sock` | Active TUI ownership and pending approvals | Command and file decisions on the originating connection, async replies to the current turn |

Processes, GUI lists and file-holding relationships decide whether a session is present (see [Perception](codex.md#perception)); they are handled apart from "needs user input". `HookConfigInstaller` installs eight hook events, and only `PermissionRequest` waits for a decision.

## Monitoring point catalog

The protocol names describe communication between the engine and the host. See [current availability](../../support-status.md#capability-by-agent) for actions that SlashVibe can submit.

| Behavior | Domain kind | Event / data | Hook | Response path | Status |
|---|---|---|---|---|---|
| Command execution approval | `.approval` | `item/commandExecution/requestApproval` | `PermissionRequest` runs before the native prompt | Timed hook or shared terminal JSON-RPC | See [support status](../../support-status.md#capability-by-agent) |
| File modification approval | `.approval` | `item/fileChange/requestApproval` | Same as command approval (`apply_patch`) | Same channels as command approval | Shared terminal requires the matching edit paths |
| Network destination approval | `.approval` | The command method with `networkApprovalContext` | May enter `PermissionRequest` | Same as command approval; the card shows the target host | Integrated, same path as command approval |
| Extra directory or network permission grant | Requires a subset and validity | `item/permissions/requestApproval` | [Bypasses the hook](#exception-for-extra-permission-requests) | Native host only | Not integrated |
| Synchronous question | `.question` | `request_user_input` → `item/tool/requestUserInput` | Outside `PermissionRequest` | Native host only | Read-only |
| Asynchronous question | `.question` (message anchor) | `request_user_input_async` → async `AgentMessage` | Does not wait for an answer | `turn/steer` with the marker envelope | [Shared terminals](#daemon-write-back) during the original turn |
| Plan confirmation | `.planApproval` | Desktop `item/plan/requestImplementation`, synthesized locally; rollout `<proposed_plan>` | A desktop-synthesized request, outside the tool-approval hook | None: approval is a desktop-internal action | Read-only card. It is not Claude's `ExitPlanMode` and is not answerable like an approval |
| MCP elicitation | No card | `mcpServer/elicitation/request` | See [MCP elicitation](#mcp-elicitation) | Native host only | Not integrated |
| Option picker | Not modeled | `item/tool/requestOptionPicker`; tools `request_option_picker` and similar | Unverified | Native has a dedicated reply | Not integrated: the trigger conditions and the snapshot visibility are unsampled |

Two reading conventions:

- **The same behavior may pass through hook and host request in turn** (the four approval rows). When a hook returns a decision the approval ends; only without a stance does it enter auto review or a native user request (see [How approvals pass through hook and host](#how-approvals-pass-through-hook-and-host)).
- **Classify by business meaning, map by verified request content.** The same elicitation may ask for confirmation, for information or for a sign-in; the tool name or the method name alone is not enough.

### Messages and auxiliary events

These signals are recognized by their meaning. A message alone builds no user input card.

| Event / signal | Meaning | SlashVibe's handling |
|---|---|---|
| `SessionStart`, `UserPromptSubmit`, `Stop` | Session and turn lifecycle | The hook adapter builds session and turn observations |
| `PreToolUse`, `PostToolUse` | Tool call start and end | Tool activity; an approval needs a concrete request |
| `SubagentStart`, `SubagentStop` | Subagent start and stop | Subagent activity |
| `update_plan` | Task list snapshot | To-do list; separate from plan confirmation |
| An async `AgentMessage` without questions | A message to the user | Turn progress; no reminder |
| Shared terminal request resolved | Pending approval cleared | Close the card without inferring a decision |
| Rollout `task_complete` with an `error` object | The source judged the turn failed (security policy, rate limit, stream disconnect) | The turn reduces to failed and `error.message` goes into the completion card |
| Rollout `require_escalated` | Escalation intent declared by the tool | Tool activity only; the real approval arrives through a catalog row |

## Responding to a request

Identify which interaction the user sees before choosing a reply channel. An approval, a synchronous form and a message that accepts later answers have different owners.

### How approvals pass through hook and host

```mermaid
flowchart TD
    A[Tool call] --> B[PreToolUse]
    B --> C{Permissions and execution policy}
    C -->|can execute directly| X[Execute tool]
    C -->|forbidden| D[Return denial]
    C -->|needs approval or strict auto review| H[PermissionRequest]
    N[Managed network access needs approval] --> H
    H -->|allow or deny| R[Use hook decision]
    H -->|no decision given| G{Does auto review take over}
    G -->|yes| V[Use auto review decision]
    G -->|no| U[Request user approval from the host]
    R --> E[Continue or deny per the decision]
    V --> E
    U --> E
    X -->|returns successfully| P[PostToolUse]
```

Network approval may appear during execution; the diagram shows the shared approval entry. Whether an ordinary tool call enters this entry is decided by permissions and policy. Strict auto review may also send an operation that could have been executed directly into review.

After entering the public `request_approval` the order is **PermissionRequest → auto review or user**. When a hook has already allowed or denied, that decision is used; only without a decision does it go on to the following flow. The user branch may also hit an approved cache within the session, so receiving a hook does not guarantee that a UI request will follow ([S1], [S2]).

Holding an approval inside the hook also delays auto review and hides any subsequent native prompt. [Hook yielding](../reduction.md#hook-lane-yielding) leaves shared terminals, unidentified sessions and automatic approvals to Codex. See [desktop handoff](codex.md#live-events).

#### Mapping rules

| Approval action | `tool_name` / content of `PermissionRequest` | Method when the host must respond |
|---|---|---|
| Run command | `Bash`, command and description | `item/commandExecution/requestApproval` |
| `apply_patch` file modification | `apply_patch`, patch content | `item/fileChange/requestApproval` |
| Managed network access | `Bash`, description contains `network-access <target>` | Same as command approval, with `networkApprovalContext` |
| `request_permissions` | Bypasses this hook, see the exception below | `item/permissions/requestApproval` |
| Built-in `request_user_input` | Has pre and post tool hooks, outside the approval entry | `item/tool/requestUserInput` |

The mapping is made by three explicit branches: the tool handler decides the call path, `ApprovalAction::permission_request_payload` builds the hook input, and the app-server converts the internal `EventMsg` into protocol requests with the method names of `common.rs` ([S2], [S3], [S5]). The whole path cannot be inferred from the tool name or the method name alone.

Hook names have compatibility aliases: the matcher of `apply_patch` also accepts `Write` and `Edit`, while the payload still says `apply_patch` ([S6]). This is a script matching rule and does not turn a patch into another kind of approval.

Business effect and tool path are separate: writing a file through an ordinary shell script is command execution, and a network prompt reuses the command approval protocol with `networkApprovalContext`.

#### Exception for extra permission requests

`request_permissions` checks the policy first; `never` or a granular policy that forbids this kind of request returns an empty grant at once. When allowed, `request_permissions_for_environment` calls `request_guardian_approval` directly, and only when no auto review decision is obtained is `RequestPermissions` sent, which the app-server converts into `item/permissions/requestApproval` ([S4], [S5]).

This path has the generic `PreToolUse` / `PostToolUse` after success but bypasses the public `request_approval`, so it does not trigger `PermissionRequest` at this commit.

The response carries the allowed permission subset `permissions` and the validity `scope` (`turn` or `session`). SlashVibe's binary approval cannot express a subset with a validity, and `request_permissions` is an experimental feature that is off by default, so SlashVibe builds no card for it.

### Synchronous and asynchronous questions

The chain of the built-in synchronous question ([S3], [S4], [S5]):

```text
Model calls request_user_input
  → PreToolUse
  → handler registers the pending question
  → EventMsg::RequestUserInput
  → app-server sends item/tool/requestUserInput
  → host returns answers
  → engine wakes the tool call waiting for the response
  → PostToolUse after successful return
```

`request_user_input` is the tool the model calls; `item/tool/requestUserInput` is the protocol request by which the engine asks the host for answers. `PreToolUse` can inspect or rewrite the question input and `PostToolUse` can observe the returned result; neither carries the answers back.

**Synchronous means the tool call waits until the response is complete.** The handler sets `is_blocking=true` in Plan mode and false in the other available modes, and then waits on `rx_response`.

`request_user_input_async` instead sends an `AgentMessage` carrying `delivery=async` and `questions`, delivered through the item start and complete events, and returns `accepted=true` at once ([S7]). The turn continues. A later answer travels as a separate user message.

#### Lifecycle and write-back of the async question

A question has a message item ID and an ordered list of questions. Each choice takes a single option or free text. A partial answer carries only the items answered. Preserve the exact wire identity in the user message.

```text
<send_user_message_question_reply>
[{"questionItemId":"[\"request_user_input_async\",\"<message itemId>\",0]","question":"<question title>","answer":"<answer>"}]
</send_user_message_question_reply>
```

`questionItemId` equals `JSON.stringify(["request_user_input_async", message itemId, question index])` byte for byte; the payload is an array of at least one item.

### Daemon write-back

On codex-cli 0.177.4 the default launch in a fresh home used a shared daemon. A `-c` provider URL override or `--no-daemon` kept the session off it. See [how the mock changes ownership](../../../../pitfalls/codex-cli-daemon-ownership.md).

Before discovery sends `initialize`, the socket peer must hold a rollout. The first client can supply the originator Codex persists. Check the loaded thread ID, `thread/read` path, `originator=codex-tui` and active status together. A cached rollout has no authority to admit an idle terminal.

For `waitingOnApproval`, a second client can call `thread/resume` and receive the pending request while the TUI remains subscribed. Preserve the JSON-RPC ID type, including integer zero. Send `accept` or `decline` on that connection only. Either client can finish first. `serverRequest/resolved` retires the request. A disconnect revokes write-back. For file approvals `grantRoot` can be null. Match turn and item IDs to the in-progress file changes before offering a decision.

### Asynchronous delivery constraints

Only models that offer `request_user_input_async` can produce this question. The rollout and verified shared terminal ownership must refer to the same active main turn. Before sending, read the most recent turn via `thread/turns/list` with full items. Require the original turn ID, `inProgress` status and all submitted question keys still open after processing prior user replies. Send the envelope as text via `turn/steer` with the original `expectedTurnId`. Never use `turn/start` for an answer. It can create a new turn after completion.

A terminal answer already present in the latest turn prevents a second submission. The check and delivery are separate operations. Nearly simultaneous input on both surfaces may still deliver two answers in one turn. A turn change is protected by `expectedTurnId`.

**On-disk shape.** The rollout question-emission triple: `function_call` (name `request_user_input_async`, `call_id` is the message item id) → `AgentMessage` of `item_completed` (`delivery:"async"` + `questions`) → `function_call_output` (`{"accepted":true}`). The answer pair: `response_item` `message` (`role:"user"`, `input_text` is the envelope text) + `UserMessage` of `item_completed`, linked by `client_id`. Only an `accepted` steering message counts as answered. The idempotency key is the message item id plus the question index.

### Plan confirmation and the option picker

**Plan confirmation has no external response.** The request is synthesized locally on the desktop (id `implement-plan:<turnId>`, params with `planContent`) and is visible to followers in the snapshot `requests[]`, but there is no protocol-level response: removing the request is a local state change, and the app-server has no pending request. Clicking Yes on the desktop removes the request, switches to default mode and submits the synthesized message `PLEASE IMPLEMENT THIS PLAN:\n<full plan text>` through the composer. An external follower cannot replicate this: the initiating methods `start-turn` and `update-thread-settings` return `no-client-found` for every client type, and at approval time the plan turn is already over, so a steer is rejected as well. SlashVibe therefore shows a read-only plan card.

**Option picker.** The desktop handles `item/tool/requestOptionPicker`, and there are dynamic tools such as `request_option_picker`, `request_onboarding_input` and `request_environment_input`. Whether the hook triggers and whether the follower snapshot shows the request are unsampled, so SlashVibe does not treat these tools as user interactions.

### MCP elicitation

A host may ask for MCP tool approval, a form or identity verification through `mcpServer/elicitation/request`. The rollout alone supplies no response handle. An ordinary `PermissionRequest` for a tool is handled separately.

## Cross-channel correlation and response

| Boundary | Minimum correlation info | Rule |
|---|---|---|
| Tool hook → approval hook | Session, turn, tool name and operation content | `PreToolUse` has `tool_use_id`; `PermissionRequest` does not, so the binder matches the two |
| Rollout → Domain question | `call_id`, each question `id` | `call_id` anchors the activity; each question `id` is the question key |
| Pending approval → response | Shared connection, thread, turn, typed JSON-RPC ID | Match the request on its original connection |
| Async answer → shared terminal | Thread, active turn, message item and question index | Verify the [original question](#asynchronous-delivery-constraints) immediately before steering |

### Exceptions and current constraints

- Observing `PreToolUse` builds tool activity only; question cards come from rollout parsing. A hook capability in the source is not an answer path in SlashVibe.
- A synchronous question ends with the tool output of a known `call_id`. A shared terminal approval ends with native resolution or completion of its turn.
- An unanswered desktop hook can give way to a native request. Only the live route may accept a decision. Ordinary command and network approvals have independent native request ids and are not merged by command text.
- The sync question conclusion applies to built-in tools only; it is not generalized to every caller that carries `requestUserInput`.
- **The same thread may open a new rollout file.** When the desktop continues a session it opens a new `<thread>_<run>.jsonl` and the old file stops being written. The ingress switches the tail of the tracked session to the newer file; otherwise rollout content, including async questions, is never read.
- Async questions never block the turn. Completion closes remaining questions.
- **Since 0.158 code-mode, a command ends in the rollout with an `item_completed` tool-family item.** The model-level `custom_tool_call` / `custom_tool_call_output` describe a JS package with any number of `exec_command` calls; the only end records are the `item_completed` `CommandExecution`, `FileChange`, `McpToolCall` and `Extension` items, whose id is in the same namespace as the hook `PreToolUse.tool_use_id`. Consuming these items is what closes the tool row the hook built. A command rejected by the sandbox leaves no item, so that row has no terminal signal. Before 0.158 the items are redundant with the model-level pair.

## Verification basis

On a Codex upgrade, re-verify along the call entry, then on the target host. Type definitions and schemas prove data shapes only.

- [S1] [Tool execution policy and approval entry](https://github.com/openai/codex/blob/7498521d288b9b3b96ffba4eedf089d8d6e06a84/codex-rs/core/src/tools/orchestrator.rs#L175)
- [S2] [Approval action mapping and ruling order](https://github.com/openai/codex/blob/7498521d288b9b3b96ffba4eedf089d8d6e06a84/codex-rs/core/src/tools/approvals.rs#L166)
- [S3] [Generic tool hook](https://github.com/openai/codex/blob/7498521d288b9b3b96ffba4eedf089d8d6e06a84/codex-rs/core/src/tools/registry.rs#L98) and [sync question handler](https://github.com/openai/codex/blob/7498521d288b9b3b96ffba4eedf089d8d6e06a84/codex-rs/core/src/tools/handlers/request_user_input.rs#L80)
- [S4] [Session entry for permission requests and sync questions](https://github.com/openai/codex/blob/7498521d288b9b3b96ffba4eedf089d8d6e06a84/codex-rs/core/src/session/mod.rs#L3010)
- [S5] [app-server event conversion](https://github.com/openai/codex/blob/7498521d288b9b3b96ffba4eedf089d8d6e06a84/codex-rs/app-server/src/bespoke_event_handling.rs#L638) and [protocol method names](https://github.com/openai/codex/blob/7498521d288b9b3b96ffba4eedf089d8d6e06a84/codex-rs/app-server-protocol/src/protocol/common.rs#L1758)
- [S6] [Hook names and matcher aliases](https://github.com/openai/codex/blob/7498521d288b9b3b96ffba4eedf089d8d6e06a84/codex-rs/core/src/tools/hook_names.rs#L28)
- [S7] [Async question handler](https://github.com/openai/codex/blob/7498521d288b9b3b96ffba4eedf089d8d6e06a84/codex-rs/core/src/tools/handlers/request_user_input_async.rs#L119)
- [Official app-server docs](https://developers.openai.com/codex/app-server#approvals): request parameters, responses and lifecycle; the page follows upstream.
- Project implementation: [Hook adapter](../../../../../Sources/SlashVibeInfrastructure/AgentMonitoring/Providers/Codex/CodexObservationAdapter.swift), [Rollout parser](../../../../../Sources/SlashVibeInfrastructure/AgentMonitoring/ReadLayer/Codex/CodexRolloutParser.swift), [Daemon approvals](../../../../../Sources/SlashVibeInfrastructure/AgentMonitoring/IPC/CodexIPCApprovalParser.swift).

## Related

- Authority: [[modules/AgentMonitoring/design]]
- Related: [[modules/AgentMonitoring/overview]]
- Related: [[modules/AgentMonitoring/agent-matrix]]
