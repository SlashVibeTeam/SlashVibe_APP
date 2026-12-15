# Codex

The CLI can answer manual approvals through a blocking hook. Desktop approvals and synchronous answers require a live connection to the native request. A connected Screen can also answer an eligible asynchronous question through its own tool result. A rollout can show what Codex asked without giving SlashVibe authority to answer. See [supported actions](../../support-status.md#capability-by-agent) and [external contracts](codex-contracts.md).

## Where the evidence comes from

The thread list tells SlashVibe what exists. A rollout supplies the history. The active surface determines which approval path to use.

### Hook installation

Manage `~/.codex/hooks.json` and the corresponding `trusted_hash` entries in `config.toml`. Codex 0.129+ skips untrusted handlers. If the format changes, compare a manual `/hooks` result. A version gate that defers trust verification must not count as failed repair. Resume verification when trust can be asserted.

Only `PermissionRequest` is registered as blocking. The relay can also wait on one [asynchronous question](codex-contracts.md#lifecycle-and-write-back-of-the-async-question) inside the existing `PostToolUse` hook. Omit `SessionEnd` because Desktop also fires it on session switches.

### Perception

Running Desktop holds unarchived threads authoritatively. Without Desktop, require a CLI process holding the rollout with a TTY. A background app-server can hold files without a terminal. This evidence is best effort. Even with Desktop open, terminal ownership determines a CLI surface and can supply its jump target.

### Discovery

Use the highest-versioned threads database. WAL compatibility may require opening it for writing. Issue only reads.

- Inspect the newest 24 entries **before** excluding archived threads, subagents and guardian reviews. No paging. End tracked archives. Require `name` in the schema, with `title` as fallback for an empty value. Read the working directory from `cwd`.
- Admit recent threads using `recency_at_ms` or, when zero, `recency_at` in seconds. Skip missing activity. Without Desktop, follow only threads held by a terminal. Apply the [shared window](../read-layer.md#unified-admission-and-lifecycle).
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

[Yield](../reduction.md#hook-lane-yielding) to Desktop for GUI or unknown surfaces and to automatic decisions on CLI. A switch to automatic releases unsubmitted CLI approvals. A switch back affects future requests. A malformed or unwritable blocking request returns no decision. Desktop failure never restores a blocking approval hook.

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

Follow the existing Desktop socket. Never create or take it over. [Response correlation](codex-contracts.md#cross-channel-correlation-and-response) determines the route.

- For a sync question, require an exact question-key match with the native request. A mismatch stays read-only. For an async question, prefer desktop steering. If the socket is unavailable, an eligible question can instead use its own pending tool result. Track each answer independently until all are answered or the turn ends.
- For approvals and forms, accept a full snapshot or contiguous patches from the same owner. Only absence from a complete list proves resolution. A missing patch, parse failure or disconnect cannot close a card.
- On loss of synchronization revoke the route and resubscribe. Restore only unsubmitted requests on the new connection. Reject stale replies. Never replay a decision. Allow one outstanding submission per request. Dispatch alone cannot prove resolution. A known transport failure may permit manual retry. A lost route leaves the request pending and read-only.

## What runs while enabled

Follow [shared lifecycle rules](../mechanisms.md#startup-pause-and-exit). A suspended connection cannot restore revoked routes.

### Side channels

Count nonempty user messages including async replies. Exclude injected mirrors and start events. Count only observed rollout usage. A thread leaving the persisted unread set after baseline counts as viewed at observation time. A missing file supplies no viewed events.

### Resources

| Recurring source under `~/.codex` unless noted | Purpose |
|---|---|
| Desktop and CLI processes, `state_<N>.sqlite`, `sessions/**/rollout-*.jsonl` | Presence, listing, turns and usage |
| `.codex-global-state.json` → `electron-thread-read-state-v1.unreadByIdentity` | Viewed changes |
| Hook and trust files, SlashVibe's `state/codex-cli.sock` | Installation health and live events |
| `ipc/ipc.sock` | Desktop requests and replies |
| App-server `account/rateLimits/read` | [Quota](../system.md#quota-and-usage-observation-side-channel) |
