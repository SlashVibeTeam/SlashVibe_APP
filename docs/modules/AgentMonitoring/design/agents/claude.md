# Claude

Claude Code runs in terminals and Desktop. The same conversation can appear in a live process, a desktop list and a transcript. Merge by CLI session ID. A Desktop rewind is an exception because it replaces that ID.

## Where the evidence comes from

Desktop membership can keep a conversation visible after a terminal is gone. The transcript supplies the work, and a live hook may supply a decision to make.

### Hook installation

Manage [hooks](../mechanisms.md#hook-installation) in `~/.claude/settings.json`. Open a new CLI session after installation or repair. Running sessions do not reload the file. Only `PermissionRequest` blocks. MCP elicitation hooks can remind the user but cannot submit a form.

### Perception

Prefer a live registry match, then the running Desktop's unarchived Code list. Registry evidence is best effort. Desktop membership is authoritative. The registry follows activation and may miss an inactive GUI session or retain an old entry. A missing source means absence on that channel. An existing but unreadable list or a registry where no entry parses supplies no verdict. [Shared merge rules](../mechanisms.md#liveness-evidence-source-protocol) apply.

- Match the registry PID to a live `claude` process. Recheck processes on registry changes to catch a new launch. Reject a reported start more than 60 seconds before the kernel start when both are known. Prefer the lowest matching PID.
- Combine official `Claude`, third-party `Claude-3p` and other existing `Claude*` roots. Deduplicate on `cliSessionID`. Exclude CoWork. See [subscription-specific directories](../../../../pitfalls/claude-desktop-userdata-fork.md).

#### Headless entry filter

Exclude kinds `bg`, `daemon`, `daemon-worker` and entrypoints `sdk-cli`, `sdk-ts`, `sdk-py`. Log unknown values and admit them. A Desktop child running `claude -p` may inherit `claude-desktop` and report interactive, so this filter cannot exclude every one-shot process.

### Discovery

Discover from a live registry match or running Desktop membership. Missing activity is admissible. Opening an old conversation changes registry timestamps, so check the last real transcript turn. Search backwards for the latest title. Without the registry, hooks can still introduce CLI sessions.

#### Follow

| Evidence | Effect |
|---|---|
| GUI member with no transcript | Use creation time or discovery time for the start. Age by list activity or discovery time. Archive ends the card. |
| Tracked transcript | Disappearance ends the session. Archive alone leaves retirement to liveness. |
| Desktop rewind | End the ID listed in `priorCliSessionIds` immediately. Its old transcript survives and would otherwise leave two cards. |
| Copied history in a rewound transcript | A human line whose `turnPromptId` differs from its `promptId` starts no turn, and the assistant lines after it belong to no turn until the next turn start. Claude stamps copied lines with the new turn's `promptId`, so the copied `end_turn` would otherwise complete the new turn and every request in it would be refused. A copied line without a `turnPromptId` is not recognized. |

### Record reading

Replay from the last main prompt or the beginning if absent. Skip sidechains. A header can lack both title and directory. Wait for later lines to supply them.

| Transcript evidence | Meaning |
|---|---|
| Human or unspecified origin with `promptId` | Start a turn. Exclude tool results and interruption messages even though they also use the user role. A line copied by a desktop rewind starts no turn ([Follow](#follow)) but still counts as a prompt. |
| Assistant `tool_use`, then user `tool_result` | Tool start and end. `toolUseResult.answers` resolves a question. |
| `ai-title` or `custom-title` | Session title |
| Assistant `end_turn` with reply text | Completion |

A turn's prompt is all text blocks of the line, joined. `ClaudeUserPromptText` removes the context Claude Code and the desktop app inject into the user message (`system-reminder`, `side-sessions-event`, `task-notification`, `artifact-view-context`, `<artifact-content-authored-by-others/>`, `command-message`, local command and shell output, a `<!-- reply` comment) before the 1,200-character cap; the `UserPromptSubmit` hook prompt follows the same rule. Pasted text, a slash command's name and arguments, shell input and another session's message lose only their tags. An unknown tag, or a context tag inside a typed line, stays as text. A prompt with nothing typed left has no prompt.

### Live events

Reject frames without `session_id`. Subagent start and stop describe child work. Tool and stop failures mark the corresponding activity failed. Pair elicitation and result by form batch. A [start and end alone](../perception.md#bookkeeping) never justify a card.

Take `permission_mode` from handled events except elicitation and its result. The next such event reveals mode changes. Default asks, `acceptEdits` and `auto` allow exceptions, and `bypassPermissions` automates all. Keep `plan`, `dontAsk` and reviewer unknown.

## How events become turns

Use session, human prompt and tool-use IDs. Permission requests omit tool IDs. Match the same turn's preceding tool by name and operation. Use a question's native ID or its text.

### Subagent work

The `Agent` tool returns at once, so the parent's `Stop` usually comes before a background subagent's first approval. A subagent's tool, permission and failure frames carry its `agent_id`. Their `prompt_id` is the session's current prompt, which can be newer than the one that started the subagent. Subagents are offered neither `AskUserQuestion` nor `ExitPlanMode`, so approvals are all they ask.

| Surface | Turn that owns a subagent's tools and approvals |
|---|---|
| Desktop app | The subagent's own, keyed by `agent_id`, which can ask after the parent's turn has ended. A tool start or permission request opens it if `SubagentStart` was missed. |
| Terminal and other surfaces, including the desktop app's terminal panel | The turn of the frame's `prompt_id`. An ended turn takes no request. |

The hook context tells the desktop app's own `claude` from one typed in its terminal panel: both carry the app's bundle identifier, and only the panel's has `TERM_PROGRAM`.

| How a subagent ends or returns | Frame | Effect |
|---|---|---|
| Normal completion, or a plain denial | `SubagentStop` | Its turn completes |
| A failed API call | `StopFailure` with `agent_id`, no `SubagentStop` | Its turn fails, on every surface. The parent's turn is untouched. |
| Interrupted, stopped (stop task, `TaskStop`, kill all) or denied with interrupt | None | In Desktop the [closed dialog](#permission-dialogs) ends the request. With a missing or unknown registry status it stays until the session ends. |
| Resumed by `SendMessage` | `SubagentStart` with the same `agent_id` | [A new run begins](../reduction.md#turn) |

In an interactive terminal, while a background subagent's `PermissionRequest` hook blocks, Claude shows no dialog, ignores keys and leaves the registry status unchanged. The dialog opens when the hook returns no decision, and nothing reports that the subagent was stopped. A request left with the main turn can be answered on the Screen until that turn ends; after that its hook is [released](../reduction.md#hook-lane-yielding). Measured with Claude Code 2.1.346 and 2.1.355 against a mock model.

### Judgment

Claude does not keep transcripts open. Use the registry for presence and hook ancestry for the executor. Only the user message prefix `[Request interrupted by user` proves transcript interruption. A missing completion alone cannot prove it.

## What the user can do

Show the prompt unchanged: injected context was removed at [intake](#record-reading).

### User actions

See [supported actions](../../support-status.md#capability-by-agent). Claude keeps blocking approvals on the hook connection unless the [yield rule](#yield-rule) returns them. Nonblocking plan requests carry no options.

#### Yield rule

[Yield](../reduction.md#hook-lane-yielding) a tool approval only in `bypassPermissions`, on every surface, a terminal session that states none included. Claude still asks in that mode for the [actions no mode approves](https://code.claude.com/docs/en/permission-modes#actions-no-mode-auto-approves), such as a matching `ask` rule or a removal of a critical path. Each of those needs a decision. SlashVibe treats the session as unattended and does not take it, because a hook held where Claude shows no prompt stops the session until the timeout. The Screen therefore cannot allow these actions. Every other mode, `plan`, `dontAsk` and an unread one included, keeps the request on the Screen whether or not the Screen can take input. Questions, plan approvals and forms are never yielded.

Returning no decision allows nothing. Claude then handles the request as it would without SlashVibe. Its documentation says a terminal prompts for a critical-path removal, while the desktop app and VS Code [deny it unless a hook allows it](https://code.claude.com/docs/en/permission-modes#time-limits-and-denials-in-auto-and-bypasspermissions-modes). This behavior is not covered by our captures.

#### Permission dialogs

An approval answered in Claude's own dialog reaches neither hooks nor the transcript until the approved tool ends. The registry entry shows it sooner. Its `status` is `waiting`, with `waitingFor`, while any permission dialog of the session is open. It leaves `waiting` within about 20 ms of the answer, also while a `PermissionRequest` hook still blocks. `statusUpdatedAt` of `waiting` is earlier than the hook's timestamp, and that of the next status is later. Measured with Claude Code 2.1.346 and 2.1.355 in SDK mode, as the desktop app runs it. With background subagents and background commands (2.1.355), `waiting` and its time stay unchanged while any of their dialogs is unanswered, even after the main thread's own is answered. Claude documents neither field.

So for the desktop entrypoints, `claude-desktop` and `claude-desktop-3p`, an `idle` or `busy` entry [closes the approvals](../reduction.md#requests) asked before its `statusUpdatedAt`. Other sessions, terminal ones included, wait for the tool's end: in an interactive terminal a blocking `PermissionRequest` hook can [keep the dialog from opening](#subagent-work), so a status other than `waiting` would show no answer. The report closes no question, plan or MCP form: a question or plan can be recorded before its dialog opens, and forms are unmeasured. With two dialogs open, only the last answer changes the status. An answer faster than the hook leaves an earlier time, and the tool's end still closes the approval. A missing or unknown status proves nothing. When two processes hold one session, both must report it.

#### Plan approval

A blocking `ExitPlanMode` permits [plan decisions](../reduction.md#plan-approval) without a plan body. In captured versions through 2.1.283 the plan appeared in `tool_input.plan`. In 2.1.319 and 2.1.337 the input can be empty and the path in `PostToolUse` arrives after the decision.

| Option | Required Claude reply |
|---|---|
| Auto or manual | Allow in `auto` or `default` mode. Echo the full input as `updatedInput`, even `{}`. Claude ignores bare allow. |
| Revise | Deny with required feedback. Only this option accepts feedback. |
| Reject | Deny with `interrupt: true`. The turn aborts as with Esc. |

Unknown options send nothing. Successful submission or the matching tool's success or failure closes the request.

#### JumpAnchor

A hook can supply the application or terminal. At discovery prefer the live registry's terminal via its TTY and parents, then a matching Desktop entry. A held session may have no jump target. Later Desktop membership can fill that gap. A later terminal attachment does not replace a target.

Resolve the CLI ID to the GUI session ID before opening `claude://resume`. Using the CLI ID can import a duplicate. If unresolved, activate Desktop without a deep link.

### Write-back

Answer via the blocking hook. For `AskUserQuestion`, merge answers into the original tool input including `questions`. Claude rejects answers alone.

## What runs while enabled

Follow [shared consent](../mechanisms.md#startup-pause-and-exit). Disabling Claude also stops quota polling.

### Side channels

Count only main human prompts as defined [above](#record-reading). Count usage from observed transcript lines.

#### Quota observation (Claude statusLine)

Preserve the user's original command, streams and exit status. Restore it on uninstall only if the managed wrapper still owns it. Forward only `session_id` and [rate limits](https://code.claude.com/docs/en/statusline#rate-limit-usage). Context occupancy cannot measure quota.

- Read `used_percentage` (0–100) and Unix `resets_at` for five-hour and seven-day windows. Invalid or reset windows are unavailable. Missing `rate_limits` preserves the prior observation. An empty object reports unavailable. Malformed JSON supplies nothing.
- Prefer a complete push from the past 120 seconds. Otherwise read only a validated, bounded official Desktop cache response. Third-party login has no official cache. Never fetch quota over the network or inspect credentials, cookies or conversations.
- Keep only unexpired quota keyed by data directory and organization, without session IDs or credentials. Reject corrupt or unknown cache versions. A transient read failure preserves unexpired values.

### Resources

| Recurring source | Purpose |
|---|---|
| Claude process and Desktop, `~/.claude/sessions/<pid>.json` | Presence and terminal ownership |
| `~/Library/Application Support/Claude*/claude-code-sessions/**/local_*.json` | List and return target |
| `~/.claude/projects/**/*.jsonl` | Turns and usage |
| Settings, `state/claude-code.sock` and `state/claude-quota.sock` | Hook health and separate event and quota channels |
| `state/claude-quota-cache.json` (0600, 16 KiB), Desktop `Cache/Cache_Data/*_0` and `plan-usage-history.json` | Restore and reconcile quota |
