# From an agent request to a confirmed answer

An approval can reach the Mac both through a live hook and through a record on disk. Reconcile the two before publishing one update. Even then, seeing a request and having permission to answer it are separate facts.

## What the two sources can establish

| Source | Evidence and limits |
|---|---|
| Live hook | Validate identity before matching the [tool](reduction.md#activity). Release rejected or unanswerable connections. A relay waits at most 24 hours and exits without a decision on timeout. |
| [Codex rollout](agents/codex.md) or [Claude transcript](agents/claude.md) | Supplies the history of the turn, including [late corrections](reduction.md#how-a-turn-ends). File contents alone cannot prove presence. |

For the same field, the newer fact wins. At equal times prefer the live event. Health, heartbeat, quota and usage never create a session.

## What a user action changes

Only the route for the pending request can deliver a decision. The source determines what counts as completion.

- A lost route removes the reply capability in the same update. See [request settlement](reduction.md#how-writeback-works) and [available actions](../support-status.md).
- [A shared Codex terminal](agents/codex-contracts.md) can retain an approval after delivery until its own list confirms removal, and [OpenCode](agents/opencode.md#write-back) until its events do. [Claude](agents/claude.md#write-back) needs the original question input with the answers.
- [Jump targets](perception.md#returning-to-the-session-jumpanchor) identify the original terminal or desktop context.
- Completion notifications flow one way. Remove a notification when another main turn replaces it or a terminal session leaves the visible set.

## Quota and usage observation (side channel)

An unavailable quota must not interrupt monitoring. The account's own windows determine reset times and labels.

Keep the newest observation per account provider. A failed read leaves observation running.

| Source | On missing windows |
|---|---|
| [Codex](agents/codex.md#side-channels) | Show unavailable on Mac. The device retains the previous value marked stale until recovery. |
| [Claude](agents/claude.md#side-channels) | Keep unexpired cached windows. A windowless result means unavailable on the device too. Without a five-hour window, or after it resets and before it is used again, the device shows the seven-day window alone. |

### The two top slots

The two device slots follow consent and running programs. With both running, show both quotas. With one running, show its quota and monthly usage. With neither running, show monthly usages and hide brand icons. A consent change removes the affected agent immediately and invalidates outstanding probes. Reading local usage never starts session collection.

## Related

- [Design map](../design.md)
- [Surface capabilities](../support-status.md#display-surfaces)
