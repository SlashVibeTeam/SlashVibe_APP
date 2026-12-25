# Which sessions belong on screen?

A session belongs on screen while the user can still reach it in the agent's desktop app or terminal and its work is recent. One that waits for an answer [stays](#unanswered-requests) even when neither shows it. The agent can finish a turn without closing the session. SlashVibe can lose the exact jump target without losing the session.

## From a discovered session to a visible card

Suppose the Mac finds yesterday's transcript, but the terminal that wrote it has closed. The transcript can supply the latest answer. Something else must show that a terminal or desktop app still holds the session, or that work has resumed.

### Display formula

A card needs **both presence and freshness**. For example, repeatedly finding a month-old idle session in a desktop list cannot make its work recent. Replaying today's transcript cannot prove its terminal is still open.

### Three-layer adjudication

| Question | Evidence | Consequence |
|---|---|---|
| Is there a candidate? | A start notice, discovery or work record | Keep enough context for later evidence. A start and end alone never flash a card. |
| Is it present? | An unexpired hold or live activity, with no later source end | A missing jump target disables only the jump. |
| Is it fresh? | Real turn activity within the [scan window](mechanisms.md#parameters), or no activity time yet | File modification and process checks cannot refresh old content. |

When all programs for an agent have exited, show nothing for that agent. With consent, observation continues so a return can be detected. [Discovery](read-layer.md#unified-admission-and-lifecycle) limits reading. Eviction from that window sends no end event.

## Derivation rules

While the card is visible, a probe periodically checks whether a program still holds the session. A missed check, unreadable source and explicit end have different consequences.

### Bookkeeping

| Evidence | What changes |
|---|---|
| Persisted work | Merge history only. Neither replay nor a file that stops growing establishes liveness or death. |
| Live turn or activity | Update contact only for a later fact. A start declaration, approval policy or surface alone supplies no contact. |
| Probe finds a holder | Renew the hold for that session. Rebind a restarted desktop host at once. A different CLI window takes the binding only once the bound window's hold has lapsed, even during a freeze. |
| Absent or omitted from a batch | Let existing contact age, unless an [unanswered request](#unanswered-requests) holds the session. Retain an unconfirmed candidate until it ages out or explicitly ends. |
| No holder and incomplete coverage | Freeze the hold clock at the first inconclusive check. Resume on a definite result or at the freeze limit. Activity and freshness still age. |
| Source reports end, archive, disappearance or a conversation moving to another ID | Discard a never-confirmed candidate. Otherwise seal the session if the end is newer than its latest contact. Repetition is harmless. |

### Unanswered requests

A session with a pending request stays on screen until the request is over. When a probe finds no holder, the process that ran the asking turn holds the session, on the main turn or a running subagent turn. It is a best-effort hold, renewed by each probe.

- The turn needs a recorded [executor](reduction.md#sender-process-ancestor-chain), verified by PID and launch time. A turn replayed from disk has none. A missing or reused PID, or a failed query, holds nothing.
- A session its source ended stays ended, although the process may run on.
- Freshness still applies, and probes reach only the sessions a reader tracks.
- The executor is no window. A terminal that shows the session takes the binding back at once.

### End and presence contact

**Fact time orders events. Arrival time bounds how long to trust them.** Keep full local precision even when hooks report whole seconds.

- Age a hold by the provider's own probe ticks. Date a check at the local start of collection so a slow delivery cannot make an earlier contact look recent. An empty batch leaves the clock unchanged. If the batch covers other sessions of this provider, an omitted session's hold continues to age. Traffic from another agent cannot expire it during a slow read. Allow one extra interval beyond tolerated absences to absorb jitter. [Probe reliability](mechanisms.md#liveness-evidence-source-protocol) determines the allowance independently of process identity.
- Age live activity and freshness by the latest local observation or check. Activity bridges brief probe gaps at the cost of briefly retaining a crashed terminal's card.
- Without an explicit end, presence lapses once both windows expire. Do not persist a guessed end. A source can explicitly leave an ID even when that conversation's files remain after moving to another ID.

### Revoking an end

Use evidence for this session alone. A process launch cannot revive all its sessions.

| After an end | Outcome |
|---|---|
| Holder seen again | Keep content and recheck the executor. Ignore probes begun before the latest accepted check, explicit end or direct reopen. They cannot revive the session or bind it to an old terminal. Freshness still applies. |
| Direct start or work at or after expiry | Rebuild from that input, discarding stale content but keeping the session's title and directory when the input carries none. A start alone returns to candidate. Live work restores presence immediately. |
| Disk replay, absent probe or older direct event | Keep the session closed. |

For direct reopening, use the explicit end when present, otherwise the later of the two contact expiries.

After a pause or revocation, fresh evidence can bring a card back with its history. Pending questions and approvals whose reply routes were closed remain read-only. Answering requires a new route from the agent.

## When work finishes, fails or aborts

The card belongs to the session. The outcome belongs to one turn. Closing a terminal may remove the card without telling us whether that turn finished. Conversely, a surviving desktop app may hold a session whose executor has died.

| Observation | What it establishes |
|---|---|
| The agent reports success or failure | Settle that turn. The same session can accept another prompt. |
| Hook silence, an approval denial or a missing session | None proves interruption. SlashVibe observes the agent and cannot stop the work itself. |
| [Claude](agents/claude.md#judgment), [Codex](agents/codex.md#judgment) or [OpenCode](agents/opencode.md#judgment) reports interruption | Apply the [turn outcome rules](reduction.md#how-a-turn-ends), including a late correction. |
| The executor is confirmed dead | End the working turn without inferring what the user intended. |

### Zombie-turn check

A crash can leave the last turn looking busy forever. On first binding, revival or rebinding, check the [executor](reduction.md#sender-process-ancestor-chain) of the main turn and of every subagent turn still working. The desktop host and the executor can be different processes.

A missing PID or reused PID with a different launch time proves death. Abort once without attributing intent. An unavailable query, missing executor or silent file proves nothing. A new main turn can still replace an unverified main turn. It never replaces a subagent turn, whose requests would otherwise keep the card waiting until the session ends.

### What the user is told

Notify the user only if the session is visible after completion and either was already visible or arrived through a live event. Restoring hidden history or finding an old executor dead during revival must not alert the user. Withdraw the completion on main-turn replacement or when the terminal session leaves the display. Route cleanup is independent of visibility.

## Returning to the session (JumpAnchor)

A session has one return target. Accept a hook-supplied target or reconstruct it from native evidence so opening SlashVibe second works too. Discovery must declare a target or explicitly acknowledge a holder without one. A later discovery can supply or refresh it. Use session start time for the descriptor and discovery time for the target and known surface.

Prefer a terminal over an application link, then newer evidence, then a direct event on ties. Missing data clears nothing. An inferred target alone cannot show a card. A vanished target or unselectable pane can fail at execution. A successful app activation or AppleScript exit cannot guarantee the correct session was selected.
