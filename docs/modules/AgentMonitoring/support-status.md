---
kind: reference
---

# AgentMonitoring support status

First check what the agent allows, then [which display can offer it](#display-surfaces). A pending request can lose its reply channel while the card remains visible.

## Capability by agent

| | Tool approval | Sync question | Async question | Plan confirmation | MCP form / identity check | MCP sign-in |
|---|---|---|---|---|---|---|
| Claude Code (CLI and desktop share one core) | Actionable | Actionable | — | Actionable | Read-only | Read-only |
| Codex CLI | Actionable | Read-only | Conditional | Read-only | Not integrated | Not integrated |
| Codex desktop | Actionable | Actionable | Actionable | Read-only | Decline only | Not integrated |
| OpenCode (TUI, `opencode run` and desktop App, one background service) | Actionable | Read-only | — | — | Not integrated | Unverified |
| Grok Bot (desktop App, read-only cache) | — | Read-only | — | — | — | — |

Actionable means the card can submit a response while a route exists. Decline only leaves the main action in the agent. Read-only directs the user back to the source. Not integrated means no handling path. Unverified means upstream support is also unknown. A dash marks a previously absent feature that has not been rechecked.

## Cell notes

- [Claude](design/agents/claude.md#plan-approval) requires a blocking hook to decide a plan. Nonblocking elicitation only offers a reminder and jump.
- [Codex CLI](design/agents/codex.md#live-events) offers manual approvals. Automatic mode leaves the decision to Codex. [Desktop](design/agents/codex.md#write-back) requires a native request for approval or a synchronous answer. Sending an approval alone cannot close the card. Native async answers can be partial. The [Waiting hook](design/agents/codex-contracts.md#lifecycle-and-write-back-of-the-async-question) can return one choice question while a Screen is ready and desktop IPC is unavailable. [Plan confirmation](design/agents/codex-contracts.md#plan-confirmation-and-the-option-picker) has no external submit method.
- [OpenCode](design/agents/opencode.md#write-back) accepts the first approval response. Denial interrupts the turn and ends every pending approval in that session.
- [Grok Bot](design/agents/grok-bot.md) shows prompts for human input as end-of-turn text. Return to the bot to continue.

## Display surfaces

| Surface | What the user can do | Limits |
|---|---|---|
| Screen | Answer synchronous choice questions only when the entire group is supported. Open other requests or sessions on Mac. View quota on the board. | Up to 20 cards with main turns. OpenCode and Grok Bot need [compatible firmware](../Device/links/SV-cdc-display-downlink.md#task-providers). |
| Simulated device | Stand in for a missing Screen or mirror a connected one read-only. | Same limits. Bundled V6 rendering cannot verify physical firmware. |
| Agent Island | Use the actions above, jump back and inspect tools, subtasks, plan, approval level and unread state. | All four agents, no list cap. Quota only for Claude and Codex. |

Paired Waiting firmware also supports [tool approvals and finishing skipped questions on Mac](../Device/links/controller-input-interface.md#p4-semantic-action-reporting-interface).

Simulation and Island are developer options, off by default. A local CLI has no viewed signal. Staying in an already open GUI may produce no new signal. See [when an unread dot clears](design/read-layer.md#star-structure).
