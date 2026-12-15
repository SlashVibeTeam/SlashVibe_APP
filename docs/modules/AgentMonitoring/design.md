# Following a session through Agent Monitor

When a tool asks for permission, SlashVibe must answer three separate questions. Does the session belong on screen? Is this a new request or another report of the same one? Can this surface send a decision? Start with the [user's view](overview.md) and [supported actions](support-status.md).

## Follow one approval

1. **Find the session.** The [read layer](design/read-layer.md) finds work in the agent's own index. [Visibility](design/perception.md) combines that history with evidence that the session is still present.
2. **Identify the work.** A [turn](design/reduction.md#turn) groups work started by a prompt. A tool call and a permission request can arrive separately. [Request matching](design/reduction.md#requests) keeps a replay from creating a second decision.
3. **Choose an action.** An [approval policy](design/reduction.md#hook-lane-yielding) can leave the decision to the agent. Otherwise a usable route determines whether SlashVibe can answer.
4. **Observe what changed.** [Delivery](design/system.md) and confirmation can happen at different times. A request can remain pending after its answer was sent. [Turn outcomes](design/reduction.md#how-a-turn-ends) explain what happens if work stops first.

## Find the evidence for one agent

Use the [comparison](agent-matrix.md) to identify the source. Each profile follows that agent's own inputs through to user actions.

- [Claude](design/agents/claude.md) can show the same session in a terminal and Desktop.
- [Codex](design/agents/codex.md) can reveal a question in a file without supplying a reply route. Check [external message formats](design/agents/codex-contracts.md) only when tracing the protocol.
- [OpenCode](design/agents/opencode.md) separates the service running the work from the terminals displaying it.
- [Grok Bot](design/agents/grok-bot.md) exposes a read-only cache.

## Change an integration

Check [consent and registration](design/data-plane.md) before adding a source. [Runtime rules](design/mechanisms.md) cover startup, pause, evidence limits and file handling. For a new agent use the [integration process](design/process.md) and [end-to-end verification](end-to-end-testing.md).

## Glossary

Use these distinctions when reading a session trace. Exact [timing](design/mechanisms.md) and [presence rules](design/perception.md#display-formula) belong to their contracts.

| Term | Meaning |
|---|---|
| Candidate | Discovered session awaiting its first evidence of presence. Start and end notices alone create no visible card. |
| Present / fresh | Evidence still holds / real activity is recent enough. Display requires both. |
| Contact | A probe finds a holder or the agent sends live activity. A persisted record supplies history only. |
| Frozen | No channel saw a holder and at least one could not judge. Suspend the probe clock within the freeze limit. |
| End / revival | An explicit end differs from expired evidence. A later probe can restore presence while a new live event can rebuild the record. [Revival rules](design/perception.md#revoking-an-end) |
| Zombie turn | Work still shown as running after its executor died. [Process identity](design/perception.md#zombie-turn-check) distinguishes a reused PID from the original process. |
| Surface / anchor | The terminal or desktop context and the target to return to. Discovery must pair the session with a target or declare that no exact target is available. |
| Manifest / tail | The native session list defines what to follow. A tail supplies newly completed lines. Eviction stops reading without declaring an end. |
| Owner / source | A resource owner performs I/O once. Sources derive observations from shared streams. [Naming rules](../../architecture/naming.md) |
| Yield / writeback | Yield leaves the decision to the native flow. Writeback sends an explicit answer through a supported route. |
| Completion / viewed | Finishing a turn can produce a notification. A viewed signal can clear a surface's unread indicator. Neither creates a session. |
| Pause / shutdown | A pause can resume. Shutdown drains consumers and ends collection. |

## Where a new rule belongs

Record source-specific evidence in the profile and supported actions in the capability table. Share a rule when a second source can fail for the same reason. Introduce an abstraction only if a type can enforce the rule, a real consumer exists and it reduces per-agent code and tests. Keep timing obligations in the owning contract. Capture recurring failures in [pitfalls](../../pitfalls/README.md).
