# What changes when a user enables an agent?

One switch controls a provider's collection, including its files, process evidence, replies, quota and usage. Readers can be wired while disabled but must not collect. For pause, revocation and termination see [lifecycle](mechanisms.md#startup-pause-and-exit).

## Data-plane bundle

Register each product and provider ID exactly once. Duplicate identities break the build-time contract. A read-only integration can have its own switch outside hook consent. The [read layer](read-layer.md) owns shared resources. Start persisted input and the scanner before manifest delivery, then evidence and optional services. Stop in reverse. A single owner serving multiple consumers must tolerate repeated activation.

### Liveness evidence owner

Provide the sessions in scope and the agent's channel facts for each. Immediate checks and scheduled checks follow the same [merge rules](mechanisms.md#liveness-evidence-source-protocol). The program holding a session may differ from the process executing the turn.

### Hook lane declarations

An integration supplies event translation, [yield policy](reduction.md#hook-lane-yielding) per surface and the pairings it needs. Without a yield policy every approval stays on its hook. Tool matching is shared. Form batches stay scoped to the agent, session and turn.

A rejected or unanswerable blocking frame must release the relay without a decision. If two connections claim the same request, the original live route keeps it. Release the duplicate. Stop the old reader before its descriptor can be reused by a new connection.

### Ordering stream

Compare facts on the same timeline. An approval policy read from a file can be older than a live tool event and still be the newest policy. Order it only against prior policy facts. Unlabelled facts share the session clock.

## Where an agent is registered

A compiler can catch an omitted product case but cannot establish that the user can actually enable, see and answer the agent.

| Check | Failure it prevents |
|---|---|
| Enable the integration and revoke consent | Hooks waiting for consent the user has no way to give |
| Exercise a real relay invocation for the source name and reply format | Standalone helper rejecting the source before it connects |
| Check the [Screen provider code](../../Device/links/SV-cdc-display-downlink.md#task-providers) on supported firmware | Missing or incorrect task icon. Open an issue before introducing a new encoding. |
| Declare whether a conversation can leave a native ID | Stale duplicate cards after the conversation moves |
| Run [shared scenarios](process.md#how-to-add-an-agent) | An integration that compiles but silently skips an evidence or reply path |

### Onboarding criterion

Adding another integration of the same shape must leave shared monitoring rules intact. [The check](../../../../Scripts/checks/check_agent_onboarding.sh) rejects product and provider comparisons in Application monitoring outside Writeback. Tool binding and surface-specific presentation have distinct responsibilities.
