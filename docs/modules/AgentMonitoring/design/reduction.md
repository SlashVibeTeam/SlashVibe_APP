# How session events become actionable work

Each turn has one account of the work and its pending decisions, even when the hook, desktop and transcript report the same action in different orders.

## Model

A session without a main turn is ready. One main turn owns its progress, tasks and activities. Independent subagent turns may outlive it. Pending requests are the unresolved activities, with blocking questions ahead of asynchronous ones.

### Identity and IDs

Scope a native session to its product, a turn to its session, and an activity to its turn and kind. Preserve native keys. Fabricating a UUID or hashing a command loses the connection between a request and its answer.

| Request | Identity |
|---|---|
| Bound hook approval or synchronous question | Tool call key |
| Asynchronous question | Message item and question index |
| Native channel request | Its own typed key. Several requests can refer to one tool. |
| Plan | Gating tool or assistant message key |

For individual questions and options use the native ID, falling back to their text.

## Pipeline and observation

A native event can arrive through both a live connection and a record on disk. Identify the sender and compare the two reports before changing the session.

### Sender process ancestor chain

Use kernel evidence from the connection, never a self-reported PID. The relay's direct parent supplies the executor and its launch time for the [death check](perception.md#zombie-turn-check). If ancestry is unavailable the check cannot infer death.

### Observation

Use the time the fact happened to merge content. On ties prefer live over persisted evidence. Arrival time serves [presence](perception.md#end-and-presence-contact). A probe or lost reply route cannot supply work history. Publish one coherent result after resolving the effects of a change.

Reject a malformed frame, unknown envelope, missing identity or invalid required field with diagnostics. A readable description is valid only when the source offers just prose. Never conceal a parsing failure as free text. A tool's optional input summary may be absent.

## Session

A first work event can precede the start notice. Ignore policy, surface and end for an unknown session. Repeated starts fill missing context without resetting current work. Merge only supplied descriptor fields, independently by fact time. Surface follows the last report. [Return targets](perception.md#returning-to-the-session-jumpanchor) have their own priority.

A session end seals the record. A direct end from the source is final: a session hook, or a live archive or delete event. It closes the pending requests and releases their reply routes, except in a turn run by a known [process](#sender-process-ancestor-chain) other than the known one ending: two processes can hold one session. An end read from persisted records may be temporary and keeps them. Turning the provider off seals the sessions on screen without a report from the source, so their requests stay pending and read-only. A [reply wait](#how-a-turn-ends) stays pending through every end. An end for a session already ended or expired is ignored as stale. Ending a turn separately releases its reply routes. See [when the session can return](perception.md#revoking-an-end).

## Turn

- A different main turn start replaces the previous one regardless of timestamp and retires its completion. A repeated start fills a missing prompt. Keep the latest five nonempty main prompts in start order, once per turn, in memory.
- Ignore work for an unknown turn. Progress follows observation priority and cannot refresh activity or change a terminal turn.
- A newer to-do list replaces the entire list. Empty clears it. Even after termination, accept a newer snapshot dated no later than the end. A new turn starts empty.

### How a turn ends

When a turn ends, close its pending inputs and release their reply routes. A plan awaiting the user's decision is the exception.

| Outcome | Plan approval | Work still in progress |
|---|---|---|
| Completed | May remain until replacement or a direct [session end](#session) | Preserve tool state for late results. |
| Failed | Close it | Preserve tool state for late results. |
| Interrupted | Close it | Force-close running tools and preserve confirmed successes and failures. |

Use [explicit interruption or confirmed executor death](perception.md#when-work-finishes-fails-or-aborts). Reject an interruption for an unknown turn. A persisted interruption dated at or after completion can correct a premature completion. Apply the same cleanup and update the notification in place. No other terminal outcome can be reversed.

A late tool result can refine a forced outcome without reopening the turn. If a crash prevented any result, the forced outcome may remain final.

A completed turn still accepts a reply wait: a user action by which the agent ended its turn waiting for the user's reply, as in Claude's [reply wait](agents/claude.md#reply-wait). A reply wait follows the request's identity and the turn's state. Any other user action on a completed turn is refused, such as an MCP request that arrives late. It ends when the user has seen it, its source resolves it or a new main turn replaces the turn. A session end does not end a reply wait, because the user can still reply after the desktop app ended the process of an idle conversation. While it is pending or once it was seen, a start of the ended or expired session merges instead of rebuilding, so resuming the conversation keeps the wait or the fact that it was seen, and a pending wait's resolution still merges too. A new prompt rebuilds and replaces it.

Seen is a resolution that only a reply wait takes. The completed turn then reads as IDLE rather than READY. A source dates the request at the reply, and a reply wait dated no later than the turn's last seen one is dropped, under any request key. A later reply on the same turn waits again. An MCP form or any other request on a working turn is never ended by being seen.

The wait gives the card no presence or freshness of its own. An ended session shows it again once a probe finds a holder. The running desktop app is such a holder. With nothing holding the session, the card goes with its contact windows. In every case it leaves the display one [scan window](mechanisms.md#parameters) after the turn completed.

## Activity

Preserve first appearance order and merge repeats. Only work on a running turn advances activity time. An activity never ends the turn. Attribute a late subagent stop to its parent by subagent identity even if the main turn has changed.

| Arrival order | Outcome |
|---|---|
| Result before start | Hold until the start, then show the finished activity immediately. Discard unmatched results at turn end. |
| Running after finished | Never reopen. A failure can refine an ended result. |
| Tool result after turn end | Accept for an existing activity only. Reject new starts and results for missing activities. |

## Which requests need the user?

A single activity can generate multiple decisions. Establish identity before offering any response.

### Requests

A tool start alone neither requests nor resolves approval. Pair a hook approval lacking a tool ID with an unpaired tool in the same session and turn by name and operation. Use FIFO only for identical operations. Keep unmatched requests unbound. A tool's end, even one reported after its turn ended, closes every pending request the tool gates: a bound hook or OpenCode approval, and a question or plan anchored to the call. Native approvals wait for their own source. Questions and plans anchored to a message, and user actions, have no gating tool. A source can also report that [no approval dialog is open](agents/claude.md#permission-dialogs): that closes the hook approvals asked before then, in every turn. The report is not activity and does not move the session clock.

- Merge a repeated request's prompt or stronger capability. Reject conflicting operations, question structures or tool references sharing a key. Only explicit route loss can downgrade an action.
- Keep early resolutions until their request arrives or the turn ends or changes. A late request with a known answer appears resolved. Prefer explicit answers over ambiguous closure. Reject a contradictory decision and keep the first.
- Combine nonempty asynchronous answers from receipts and source messages. Partial submissions are allowed. Resolve only after every question has an answer.
- Log every report of a request that reaches the reduction at notice level as `userInput.requested`: shortened keys, kind, source, carried capability and disposition; for a held question also each question's shape and whether the Screen can answer it. Never log question or option text.

### Plan approval

A plan can require approval even when its body is private. Tell the user when the body is unavailable. Keep it separate from tool permissions. The end of a gating tool closes it. Otherwise its lifetime follows the [turn outcome](#how-a-turn-ends).

A read-only plan has no options. For actionable plans the adapter supplies unique option keys and determines exactly which choices require feedback.

### Who decides an approval?

Interpret the agent's approval policy independently of its reviewer. An unrecognized policy stays unknown. Only fully automatic approval or an automatic reviewer counts as auto-decided. A policy that can ask for exceptions alone does not qualify. Order policy changes by their own fact time.

### Hook lane yielding

Yield means releasing the blocking connection without a decision. Immediate yield creates no hook card. A timed handoff revokes the pending response route. Use the discovered surface because replayed hook environments can be stale.

| Surface policy | Manual or unknown | Auto-decided |
|---|---|---|
| Always yield | Yield | Yield |
| Manual window | Keep only for a human reviewer with a known manual policy while Screen can take input, until the deadline | Yield |
| Never or unspecified | Keep request | Keep request |

Apply this only to approvals. On switching to auto, release eligible pending hooks unless submission has already begun. Switching back or losing the native channel cannot recreate them. An unreadable frame or missing answer route also returns no decision. Retain a blocking connection only for an accepted, pending request with write-back capability. If its turn is missing or already ended, hand control back immediately. Process disconnect after earlier frames from that connection.

### Dual-source lifecycle (hook + persisted)

Where both sources report terminal results, either must close the tool or question independently. Both together must produce the same outcome in either order. Discovery-only sources cannot settle work.

## How writeback works

Expose an action only with a usable route matching session, turn, request kind and key. Allow one submission in flight. Preserve all fields of a form or keep it read-only. No partial permission grants, time-limited grants or new prompts are supported. [Capabilities](../support-status.md) distinguish replies, decline-only actions and jumps.

| Result | What the user sees |
|---|---|
| Hook succeeds | Decision recorded |
| Native source owns settlement | Sent, still pending until absent from the source's pending list |
| Submission fails | Still pending |
| Route disappears | Revoke the action immediately and retain the pending request with a jump where available |
