# Codex

A shared terminal and Screen can answer the same native approval. A direct CLI session uses the blocking hook for manual approval. Desktop approvals can use a pending permission hook. A rollout can show what Codex asked without giving SlashVibe authority to answer. See [supported actions](../../support-status.md#capability-by-agent) and [external contracts](codex-contracts.md).

## Where the evidence comes from

The thread list tells SlashVibe what exists. A rollout supplies the history. The active surface determines which approval path to use.

### Hook installation

Manage `~/.codex/hooks.json` and the corresponding `trusted_hash` entries in `config.toml`. Codex 0.129+ skips untrusted handlers. If the format changes, compare a manual `/hooks` result. A version gate that defers trust verification must not count as failed repair. Resume verification when trust can be asserted.

Connecting adds `hooks = true` under `[features]` and keeps unrelated TOML as written. It is refused, and repair and the health check report it, when the user turned hooks off or one of ours is disabled (where it stands in `hooks.json` or where the write would move it); another tool's disabled handler is not ours to report. An opt-out counts in any TOML spelling, inline tables included. When a line, a value or a cut-off file leaves the answer in doubt, the same checks report it as unknown, never as connected or turned off. It is also refused when `features` or `hooks` content is ambiguous, when a hook state value is an array, an inline table or runs past its line other than as a multi-line string, or where a value ends cannot be told. Disconnecting removes only our trust entries. It is refused, with nothing changed, when `config.toml` is cut off inside a multi-line value, one of our trust tables holds a line that cannot be read or such a hook state value (an unclosed one takes in the user's lines after it), or a broken `hooks.json` still names our entries.

Trust tables and `trusted_hash` keys are matched by their decoded names, so any TOML spelling of a `[hooks.state."<key>"]` table counts, and a stale hash is replaced without rewriting the rest of its line. Trust written inline or as dotted keys, and an inline `features` table, are not edited and refuse a connect; an inline `features` written after connecting leaves the connection standing unless it turns hooks off. Disconnecting a table that holds only hook state also takes the blank line before it, the one connecting writes.

Codex identifies a handler by event, group position and position within the group. Repair updates a dedicated SlashVibe group in place. If removing our hooks shifts other handlers, their trust and disabled state move with them in the same edit. An ambiguous move, such as a destination still holding unrelated settings or affected state without its own table header, leaves both files untouched.

Only `PermissionRequest` blocks. Omit `SessionEnd` because Desktop also fires it on session switches.

### Perception

Running Desktop holds unarchived threads authoritatively. Terminal ownership takes precedence for the approval surface. A direct CLI process holds a rollout with a TTY. A [shared terminal](codex-contracts.md#daemon-write-back) requires an active TUI thread on the daemon holding that rollout. A cached file alone proves nothing. A shared terminal has no tab jump target.

### Discovery

Use the highest-versioned threads database. WAL compatibility may require opening it for writing. Issue only reads.

- Inspect the newest 24 entries **before** excluding archived threads, subagents and guardian reviews. No paging. End tracked archives. Require `name` in the schema, with `title` as fallback for an empty value. Read the working directory from `cwd`.
- Admit recent threads using `recency_at_ms` or, when zero, `recency_at` in seconds. Skip missing activity. Without Desktop, follow only threads with direct or shared terminal evidence. Apply the [shared window](../read-layer.md#unified-admission-and-lifecycle).
- Age by the later of listing activity and real turn boundaries. Reopening or changing settings cannot refresh a thread. A very long turn may age out until the next turn starts.
- A compressed `.jsonl.zst` may leave a nonexistent plain path in the listing. Skip record and usage reads until the file returns. Follow a renamed rollout under the same thread. A gap during compaction may briefly hide a card.
- Resume and compact continue the thread. Fork, new and clear leave the original thread listed. They never prove that the old thread ended.

### Record reading

Replay from the last `task_started` or `turn_started`. Accept older `event_msg` messages and newer `item_completed` items. See the [event catalog](codex-contracts.md#monitoring-point-catalog) for formats.

| Evidence | What it can establish |
|---|---|
| Session metadata or reasoning | Metadata alone creates no session. Ignore reasoning. |
| User message | A prompt, unless it is the asynchronous reply envelope. |
| Agent message | Progress, or questions when delivery is asynchronous and questions are present. |
| Tool call or output | Tool activity, plan updates, sync questions and answers, or a child turn. Legacy tool and approval events are unsupported. |
| Proposed plan | A read-only confirmation with no options. |
| Main turn context or changed thread settings | Approval policy. Child reviewer settings do not express user choice. |

Use rollout policy even when the hook supplies a mode. `untrusted` asks, `on-request` and `on-failure` allow exceptions, and only `never` implies automatic decisions. Other policies remain unknown.

### Live events

Ignore frames without `transcript_path`, including ambient suggestions. A command requesting escalation alone creates no approval.

#### Yield rule

[Yield](../reduction.md#hook-lane-yielding) immediately for shared terminals, unidentified sessions, automatic decisions or uncertain policies. Direct terminals and Desktop use the same rule. Only a known manual policy with the user as reviewer and a ready Screen with input support may hold a blocking permission request. The native prompt waits for the hook.

Release the connection without a decision if the Screen disconnects, the policy becomes ineligible or the 60-second window expires. A submission already in progress takes precedence. Reconnecting cannot reclaim a released hook. A malformed or unwritable blocking request returns no decision.

## How events become turns

Use native session, turn and tool IDs. A tool item uses its item ID. Pair a permission missing its tool ID with the same turn's preceding tool. A child rollout contributes a turn keyed by its thread ID under the parent.

Preserve the JSON-RPC ID type. A numeric ID sent as text can appear successful yet never reach the agent. One tool can have several approvals. An asynchronous question uses the message item ID and question index.

### Judgment

`turn_aborted` proves interruption regardless of reason. A completion with an error object, even `{}`, is a failure. A hook identifies the executor by ancestry. Only a confirmed missing process proves exit. A replayed turn lacks executor evidence, so a dead process cannot settle it after restart. A reopened Desktop may rebind.

## What the user can do

For display only, strip the attachment wrapper through the first `## My request:` or `## My request for Codex:` marker. Preserve unrecognized text.

### User actions

Infer the target at discovery from the rollout holder, TTY and parent terminal. A hook cannot supply this target. A later terminal attachment does not replace it. Terminal and iTerm can target a tab or session. Other supported terminals open the application. No tmux pane targeting or VS Code integrated terminal anchor. Without a terminal holder use a running Desktop deep link. See [invalid targets](../perception.md#returning-to-the-session-jumpanchor).

### Write-back

ChatGPT.app does not expose a verified external answer handle for its questions. Use Open on Mac for desktop and direct terminal questions and for all synchronous questions. SlashVibe does not use Accessibility to press controls in a user's session.

Use only the [existing shared terminal daemon](codex-contracts.md#daemon-write-back). Never start a daemon or take over a thread.

- Subscribe to native approvals only while Codex reports a pending approval. Respond on the connection that received the request. A terminal decision retires the Screen request. On disconnect revoke the route. Never replay a submitted decision.
- A pending asynchronous question in the current main turn can accept input. [Check the turn and unanswered questions](codex-contracts.md#asynchronous-delivery-constraints) before submitting. Losing terminal ownership or completing the turn removes write-back.

## What runs while enabled

Follow [shared lifecycle rules](../mechanisms.md#startup-pause-and-exit). A suspended connection cannot restore revoked routes.

### Side channels

Count nonempty user messages including async replies. Exclude injected mirrors and start events. Count only observed rollout usage.

### Resources

| Recurring source under `~/.codex` unless noted | Purpose |
|---|---|
| Desktop and CLI processes, `state_<N>.sqlite`, `sessions/**/rollout-*.jsonl` | Presence, listing, turns and usage |
| Hook and trust files, SlashVibe's `state/codex-cli.sock` | Installation health and live events |
| `app-server-control/app-server-control.sock` | Shared terminal ownership, native approvals and active-turn replies |
| App-server `account/rateLimits/read` | [Quota](../system.md#quota-and-usage-observation-side-channel) |
