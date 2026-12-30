---
kind: reference
---

# AgentMonitoring support status

First check what the agent allows, then [which display can offer it](#display-surfaces). A pending request can lose its reply channel while the card remains visible.

## Capability by agent

| | Tool approval | Sync question | Async question | Plan confirmation | MCP form / identity check | MCP sign-in |
|---|---|---|---|---|---|---|
| Claude Code (CLI and desktop share one core) | Actionable | Actionable | — | Actionable | Read-only | Read-only |
| Codex CLI, shared terminal | Native command and file approvals | Read-only | Actionable during the original turn | Read-only | Not integrated | Not integrated |
| Codex CLI, direct terminal | Manual hook approvals for up to 60 seconds | Read-only | Read-only | Read-only | Not integrated | Not integrated |
| Codex desktop (ChatGPT.app 26.1212.42035) | Manual hook approvals for up to 60 seconds | Read-only | Read-only | Read-only | Unavailable | Not integrated |
| OpenCode (TUI, `opencode run` and desktop App, one background service) | Actionable | Read-only | — | — | Not integrated | Unverified |
| Grok Bot (desktop App, read-only cache) | — | Read-only | — | — | — | — |

Actionable means the card can submit a response while a route exists. Read-only directs the user back to the source. Not integrated means no handling path. Unavailable means the source does not expose the request to SlashVibe. Unverified means upstream support is also unknown. A dash marks a previously absent feature that has not been rechecked.

## Cell notes

- [Claude](design/agents/claude.md#plan-approval) requires a blocking hook to decide a plan. Nonblocking elicitation only offers a reminder and jump.
- A Claude Desktop turn that ends with next-step choices, or asking in plain text, keeps a read-only [reply wait](design/agents/claude.md#reply-wait) with the ask until the user has seen it, the next turn or archive. Seen means opened on the Mac or on the device, or in front as the reply came out or when Claude next comes to the front; the card is then idle. A plain-text ask also ends when its summary changes. A session end ends neither. A terminal session shows a completed card.
- In a [shared Codex terminal](design/agents/codex-contracts.md#daemon-write-back) on CLI 0.177.4, Screen and the terminal can both answer a native approval. If the model asks an asynchronous question, reply on either surface while the same turn runs. Avoid answering simultaneously on both.
- [Direct Codex terminals and ChatGPT](design/agents/codex.md#live-events) require a trusted hook, a known manual policy with a human reviewer, and a connected Screen with input support. The hook delays the native approval prompt for at most 60 seconds. Disconnecting releases it immediately. Automatic or uncertain decisions stay with Codex. For questions use Open on Mac. [Plan confirmation](design/agents/codex-contracts.md#plan-confirmation-and-the-option-picker) has no external submit method.
- [OpenCode](design/agents/opencode.md#write-back) accepts the first approval response. Denial interrupts the turn and ends every pending approval in that session.
- [Grok Bot](design/agents/grok-bot.md) shows prompts for human input as end-of-turn text. Return to the bot to continue.

## Display surfaces

| Surface | What the user can do | Limits |
|---|---|---|
| Screen | Answer supported choices, revisit skipped questions on Screen, allow once or deny a supported tool request, and view quota. | [Waiting V2](../Device/links/controller-input-interface.md#p4-semantic-action-reporting-interface) requires a writable route. Synchronous groups must fit in full. Plans open on Mac. Up to 20 cards with main turns. OpenCode and Grok Bot need [compatible firmware](../Device/links/SV-cdc-display-downlink.md#task-providers). |
| Simulated device | Stand in for a missing Screen or mirror a connected one read-only. | Same limits. Bundled V6 rendering cannot verify physical firmware. |

Simulation is a developer option, off by default. Screen tracks its own unread state.
