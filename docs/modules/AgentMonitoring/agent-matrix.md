---
kind: reference
---

# Agent integration comparison

Use this matrix to choose evidence for a [new integration](design/process.md). The linked agent chapters own native identifiers, event formats and exceptions. [Support status](support-status.md) lists available actions per surface.

## Discovery

| Agent | What can place a session on screen | Activity evidence | Missing time |
|---|---|---|---|
| [Claude](design/agents/claude.md) | Live interactive registry entry or unarchived Desktop list member while Desktop runs | Last real transcript turn | Admit |
| [Codex](design/agents/codex.md) | Recent unarchived thread with terminal ownership or a running GUI | Real turn start from the listing | Skip |
| [OpenCode](design/agents/opencode.md) | Recent unarchived session shown by a live TUI, or any with a running GUI | Later busy or idle time | Skip |
| [Grok Bot](design/agents/grok-bot.md) | Visible bot in the running desktop roster | Last activity, then update time | Skip |

## Where actions go

| Agent | Live source | Reply route | Usage and quota |
|---|---|---|---|
| Claude | Managed settings hooks | Blocking hook | Transcript usage, status line and Desktop quota |
| Codex | Managed hooks with explicit trust | [Timed hook](design/agents/codex.md#live-events) for direct CLI and Desktop, native approvals and async replies for shared terminals | Rollout usage, app server quota |
| OpenCode | Service and TUI plugins | Service reply | Neither |
| Grok Bot | Desktop cache only | Read-only | Neither |
