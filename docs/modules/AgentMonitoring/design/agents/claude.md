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
| Copied history in a rewound transcript | A `user` line whose `turnPromptId` differs from its `promptId` starts no turn, and the assistant lines after it belong to no turn until the next turn start. Claude stamps copied lines with the new turn's `promptId`, so the copied `end_turn` would otherwise complete the new turn and every request in it would be refused. A copied line without a `turnPromptId` is not recognized. |

### Record reading

Replay from the last main prompt or the beginning if absent. Skip sidechains. A header can lack both title and directory. Wait for later lines to supply them.

| Transcript evidence | Meaning |
|---|---|
| `user` line with `promptId`, whatever its `origin` | Start a turn. Another session's message and a finished background task start turns too, and `UserPromptSubmit` reports them with the same ID, so both channels name the same current turn. Exclude tool results and interruption messages even though they also use the user role. A line copied by a desktop rewind starts no turn ([Follow](#follow)). |
| Assistant `tool_use`, then user `tool_result` | Tool start and end. `toolUseResult.answers` resolves a question. |
| `ai-title` or `custom-title` | Session title |
| Assistant `end_turn` with reply text | Completion |

A turn's prompt is all text blocks of the line, joined. `ClaudeUserPromptText` removes the context Claude Code and the desktop app inject into the user message (`system-reminder`, `side-sessions-event`, `task-notification`, `artifact-view-context`, `<artifact-content-authored-by-others/>`, `command-message`, local command and shell output, a `<!-- reply` comment) before the 1,200-character cap; the `UserPromptSubmit` hook prompt follows the same rule. Pasted text, a slash command's name and arguments, shell input and another session's message lose only their tags; a peer session's message also loses the sentence the transcript puts before it and the instructions after it. An unknown tag, or a context tag inside a typed line, stays as text. A prompt with nothing typed left has no prompt.

### Live events

Reject frames without `session_id`. Subagent start and stop describe child work. Tool and stop failures mark the corresponding activity failed. Pair elicitation and result by form batch. A [start and end alone](../perception.md#bookkeeping) never justify a card.

Take `permission_mode` from handled events except elicitation and its result. The next such event reveals mode changes. Default asks, `acceptEdits` and `auto` allow exceptions, and `bypassPermissions` automates all. Keep `plan`, `dontAsk` and reviewer unknown.

## How events become turns

Use session, prompt and tool-use IDs. Permission requests omit tool IDs. Match the same turn's preceding tool by name and operation. Use a question's native ID or its text.

### Judgment

Claude does not keep transcripts open. Use the registry for presence and hook ancestry for the executor. Only the user message prefix `[Request interrupted by user` proves transcript interruption. A missing completion alone cannot prove it.

## What the user can do

Show the prompt unchanged: injected context was removed at [intake](#record-reading).

### User actions

See [supported actions](../../support-status.md#capability-by-agent). Claude keeps blocking approvals on the hook connection. Nonblocking plan requests carry no options.

#### Permission dialogs

An approval answered in Claude's own dialog reaches neither hooks nor the transcript until the approved tool ends. The registry entry shows it sooner. Its `status` is `waiting`, with `waitingFor`, while any permission dialog of the session is open. It leaves `waiting` within about 20 ms of the answer, also while a `PermissionRequest` hook still blocks. `statusUpdatedAt` of `waiting` is earlier than the hook's timestamp, and that of the next status is later. Measured with Claude Code 2.1.346 and 2.1.355 in SDK mode, as the desktop app runs it. With background subagents and background commands (2.1.355), `waiting` and its time stay unchanged while any of their dialogs is unanswered, even after the main thread's own is answered. Claude documents neither field.

So for the desktop entrypoints, `claude-desktop` and `claude-desktop-3p`, an `idle` or `busy` entry [closes the approvals](../reduction.md#requests) asked before its `statusUpdatedAt`. Other sessions, terminal ones included, wait for the tool's end: the interactive terminal is unmeasured, and there a `PermissionRequest` hook may block without opening a dialog, so a status other than `waiting` would show no answer. The report closes no question, plan or MCP form: a question or plan can be recorded before its dialog opens, and forms are unmeasured. With two dialogs open, only the last answer changes the status. An answer faster than the hook leaves an earlier time, and the tool's end still closes the approval. A missing or unknown status proves nothing. When two processes hold one session, both must report it.

#### Plan approval

A blocking `ExitPlanMode` permits [plan decisions](../reduction.md#plan-approval) without a plan body. In captured versions through 2.1.283 the plan appeared in `tool_input.plan`. In 2.1.319 and 2.1.337 the input can be empty and the path in `PostToolUse` arrives after the decision.

| Option | Required Claude reply |
|---|---|
| Auto or manual | Allow in `auto` or `default` mode. Echo the full input as `updatedInput`, even `{}`. Claude ignores bare allow. |
| Revise | Deny with required feedback. Only this option accepts feedback. |
| Reject | Deny with `interrupt: true`. The turn aborts as with Esc. |

Unknown options send nothing. Successful submission or the matching tool's success or failure closes the request.

#### Reply wait

A Desktop turn can end asking the user, with choices in the next-step box or in plain text. The choices are in the transcript; a plain ask is marked only in the conversation's `local_*.json`. A terminal session has no list entry, so a CLI card stays completed with the reply text.

| List entry field | Meaning |
|---|---|
| `postTurnSummary` | Written seconds after a turn ends: `status_category` (`completed`, `review_ready`, `blocked`), `needs_action` (the ask) and `summarizes_uuid` (the assistant line it describes) |
| `lastAssistantUuid`, `lastAssistantCliSessionId` | The latest assistant line and its CLI session |
| `turnOpenAt` | A number while a turn is open. Absent or null means closed. |
| `lastTurnEdgeAt`, `lastFocusedAt` | Epoch ms of the latest turn edge, and of the user navigating into the conversation or its page going from hidden to visible (the window was covered, hidden or minimized), not of the window only getting focus |

- **Current.** An archived conversation, an open turn, or a `lastAssistantCliSessionId` (when present) other than the entry's rules out every wait. Otherwise `ClaudeGUIReplyWait` reads a `blocked` summary as a wait when it describes `lastAssistantUuid`. Anything else is no blocked summary, and so is an unknown shape or category, which logs one `claudeGuiStore.drift` warning per reason; the reason names the kind of drift, never the unknown value.
- **Placement.** `ClaudeReplyWaitTracker` re-decides after every transcript batch and list delivery. It places the wait on the current main turn only after the transcript shows that turn completed and the Mac has been [read](#reply-wait), and only with a list entry that rules nothing out. A turn with [choices](#reply-wait) and an ask needs no summary: the wait names the latest main-chain assistant line. Any other turn needs a blocked summary whose `summarizes_uuid` is that line, so a stale summary never lands on a later turn. The request is a `sourceOnly` user action keyed `claude-reply-wait:<assistant line uuid>#<n>` with the call's `ask` or the summary's `needs_action`, dated when the reply came out and accepted by a completed turn ([turn rules](../reduction.md#turn)). The `claude-reply-wait:` prefix is what sets it apart from an MCP form or URL request, which names the main turn and is refused once that turn completed. A blocked summary written later for the same line is the same wait.
- **Choices.** Desktop's `mcp__ccd_turn__wrap_up` tool turns its `actions` into buttons under its `ask`. `ClaudeTranscriptParser` reads each such call, and the turn's last one decides whether the turn offers choices. Choices without an `ask` wait only through a blocked summary. A prompt that follows the completion under the same turn ID, as older Claude Code wrote a reply, starts over: the earlier choices no longer count. The device cannot press them and offers Open on Mac.
- **Seen.** A reply the user has seen stops waiting, with or without choices, and its card is IDLE rather than READY. It resolves as `seen`, and [only a later reply](../reduction.md#how-a-turn-ends) waits again. Anything unreadable is not seen; a `replyWait.unseen` log line says why. Three things count:

| Seen | Read from |
|---|---|
| Opened on the Mac since the turn ended | `lastFocusedAt` later than `lastTurnEdgeAt`, in an entry whose `lastAssistantUuid` is the reply's line |
| In front | Read when the transcript first shows the completion, also once after an app restart, and again while the reply waits each time Claude becomes the frontmost app: the screen is neither locked nor asleep and Claude is frontmost with its Accessibility focus in this conversation's page. The newest `lastFocusedAt` does not say this: Desktop keeps it when the user goes to another page. |
| Opened on the device | The card's detail page shows the reply request on a Screen snapshot the device applied on this connection. After the READY hold, only that request is seen. The hold of a request on the snapshot the detail was opened on runs on after the user leaves. A request applied to a detail already open starts its own hold then, seen only while that detail stays open and goes on showing it. Another request covering the reply on the card drops that hold, and shown again the reply starts a full new one. That hold does not run while the Mac's displays are asleep, which blanks the device, and starts over when they wake. |

Only the Mac stamp is persisted, in Desktop's file. The other two are kept in memory, so after an app restart that reply can wait again, until its conversation is found in front.

- **End.** Besides being seen, a new main turn replaces it. Whatever rules out every wait, archive and an open turn included, resolves it at source, and so does a reply under the same turn ID. A wait from a summary also resolves when the summary stops being current. A missing list entry is unknown, not an end. A session end does not end a reply wait, and resuming the conversation or switching monitoring off and on keeps it, seen or not ([rules](../reduction.md#how-a-turn-ends)). A restarted tail resends the placed wait after its replay shows the turn's end.

#### JumpAnchor

A hook can supply the application or terminal. At discovery prefer the live registry's terminal via its TTY and parents, then a matching Desktop entry. A held session may have no jump target. Later Desktop membership can fill that gap. A later terminal attachment does not replace a target.

Resolve the CLI ID to the GUI session ID before opening `claude://resume`. Using the CLI ID can import a duplicate. If unresolved, activate Desktop without a deep link.

### Write-back

Answer via the blocking hook. For `AskUserQuestion`, merge answers into the original tool input including `questions`. Claude rejects answers alone.

## What runs while enabled

Follow [shared consent](../mechanisms.md#startup-pause-and-exit). Disabling Claude also stops quota polling.

### Side channels

Count only the main prompts the user sent: a [turn start](#record-reading) whose `origin` is human or unspecified, and a prompt a desktop rewind copied. Count usage from observed transcript lines.

#### Quota observation (Claude statusLine)

Preserve the user's original command, streams and exit status. Restore it on uninstall only if the managed wrapper still owns it. Forward only `session_id` and [rate limits](https://code.claude.com/docs/en/statusline#rate-limit-usage). Context occupancy cannot measure quota.

- Read `used_percentage` (0–100) and Unix `resets_at` for five-hour and seven-day windows. Invalid or reset windows are unavailable. Missing `rate_limits` preserves the prior observation. An empty object reports unavailable. Malformed JSON supplies nothing.
- Prefer a complete push from the past 120 seconds. Otherwise read only a validated, bounded official Desktop cache response. Third-party login has no official cache. Never fetch quota over the network or inspect credentials, cookies or conversations.
- Keep only unexpired quota keyed by data directory and organization, without session IDs or credentials. Reject corrupt or unknown cache versions. A transient read failure preserves unexpired values.

### Resources

| Recurring source | Purpose |
|---|---|
| Claude process and Desktop, `~/.claude/sessions/<pid>.json` | Presence and terminal ownership |
| `~/Library/Application Support/Claude*/claude-code-sessions/**/local_*.json` | List, return target and reply wait |
| `~/.claude/projects/**/*.jsonl` | Turns and usage |
| Settings, `state/claude-code.sock` and `state/claude-quota.sock` | Hook health and separate event and quota channels |
| `state/claude-quota-cache.json` (0600, 16 KiB), Desktop `Cache/Cache_Data/*_0` and `plan-usage-history.json` | Restore and reconcile quota |
