# Agent Monitor

A user can see which coding sessions need attention, respond where the agent permits it, and jump back to the original work. The agent owns the session. SlashVibe must distinguish what it observed from what it can change.

For example, a terminal may ask to run a command. The user can see the request, yet still need to return to the terminal to respond. Even if the command finishes, the conversation can remain on screen for the next prompt.

## Responsibilities

- **See.** Combine live events, persisted history and process evidence into one card per visible session. Subagents belong to their main session. A session can remain visible after its current turn finishes.
- **Act.** Offer only the actions both the agent and the display surface support. A request may be fully actionable, decline-only or read-only. [Capabilities and firmware conditions](support-status.md)
- **Return.** Use the session's [jump target](design/perception.md#returning-to-the-session-jumpanchor) to reach the terminal or desktop app. A jump does not answer a request.

## Core Contract

Track the session, the turn and the request separately. A session is the conversation, a turn is one round of work, and a request is a decision that may need the user.

### When a session appears

A list entry or a file alone cannot put a session on screen. Presence needs live activity or evidence that the agent still holds the session. Freshness limits how far back to look. Losing visibility does not erase history.

| Observation | What it means |
|---|---|
| A source is unreadable | Uncertainty can temporarily freeze the presence judgment. An empty authoritative result has a different meaning. |
| A session ends or its evidence expires | It leaves the visible set. Replaying history alone cannot revive it. |
| A request is still unanswered | The session [stays](design/perception.md#unanswered-requests) while the process that asked is verified running, even with no app or terminal showing it. |
| A working turn's executor is confirmed dead | The turn can be aborted even if the session survives. A failed process query cannot prove death. |

[Presence and revival](design/perception.md) defines the clocks, expiry, and conflicting evidence. [Mechanisms](design/mechanisms.md) gives timing limits.

### Requests and replies

Pending requests come from unresolved activity in the turn. A failed reply leaves the request pending. Losing the route removes the ability to reply. When the agent owns confirmation, successful delivery alone cannot close the card. Yielding an approval to the native flow sends no decision. See [request handling](design/reduction.md) and [delivery](design/system.md).

### Consent and usage

Consent controls collection per agent. Re-enabling observation does not backfill token usage from a gap. Quota and usage have their own freshness and availability rules and cannot establish a live session. See [collection](design/data-plane.md) and [usage](design/read-layer.md#unified-tick-engine-and-read-scope).

## Follow an approval or add an agent

- [Find the rule or the agent](design.md) when changing a behavior.
- [Integration process](design/process.md) and [comparison](agent-matrix.md) when adding an agent.
- [End-to-end testing](end-to-end-testing.md) for behavior across a real agent and SlashVibe.
