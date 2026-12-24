# 0014 Choose isolation by the owner of each decision

A recording, a device action or a monitoring session has one owner even when several windows and the Screen observe it.

## Context

The [Mac owns business state](0001-macos-app-as-business-source.md). A window can disappear while an upload finishes or permission changes. A serial executor can run a cancellation while an earlier operation is waiting. Neither the lifetime of a view nor the executor of a callback establishes authority to commit.

## Decision

Keep one writer per business decision. Choose its isolation from the lifetime, call sites and ordering that decision needs. Independent services with concurrent callers can own an actor. A helper used exclusively by one owner can share its isolation.

- **Business transitions run and can be tested without scheduling UI work.** A state machine can decide what to do with a key press even when a window cannot update. Reserve main-actor work for presentation, platform requirements and synchronous sequences such as capturing a target before activating another app.
- **Each system resource has one lifecycle owner.** The owner acquires it, controls retries and releases it on every exit. Stopping also prevents pending work from acquiring it again.
- **Ordering belongs to the operation that needs it.** Specify which actions must stay together, which can overlap and what cancels them. A C# implementation must be able to preserve that behavior without recreating Swift's main actor as a global scheduler for business logic.

At an external wait, identify what can invalidate the result. Check that authority again at the point of effect. The [flow contract](../architecture/state-and-data-flow.md) covers observation and [layer guidance](../architecture/layer-guidance.md#6-concurrency-and-task-lifecycle) covers cancellation and order.

## Consequences

Putting every decision on the main actor would couple unrelated progress to layout and still permit re-entry during suspension. Giving every helper an actor would add waits inside single decisions and require extra ordering across them. Choosing by owner keeps synchronous decisions together, at the cost of explicitly defining what may overlap and how observers catch up.

The [device runtime](0009-device-runtime-process-isolation.md) retains exclusive serial writes. Crossing the [host and device boundary](0010-host-device-contract-separation.md) still requires a contract and valid connection authority.
