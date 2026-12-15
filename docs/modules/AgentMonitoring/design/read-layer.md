# Unified read layer for native sessions

Read each physical resource once and let consumers share the result. Adding a widget or reporting usage must not start another session scan.

## Star Structure

The owner reads the native resource. Its stream carries shared facts such as identity, activity time and complete lines. Consumers interpret those facts for their feature. A filesystem notification triggers a reread. The notification itself carries no session data.

### Four kinds of shared streams

| Resource | What subscribers receive |
|---|---|
| Native index | Latest entry per session. Omission alone carries no deletion marker. |
| Append-only record | Complete lines from the requested offset. Catch up a lagging subscriber, wait for an ahead cursor or join at the current end. [File rules](mechanisms.md#file-read-abstraction-two-layers) |
| Probe | One [verdict](mechanisms.md#liveness-evidence-source-protocol) per covered session |
| Resident connection | Pushes, broadcasts and replies |

### Owner Vocabulary (Naming)

An owner holds a resource and does I/O. A source derives facts from existing streams. Extend the existing owner when another consumer needs the same resource. See [naming](../../../architecture/naming.md).

## Which sessions to follow

Use the agent's own desktop list or terminal index. Never reconstruct history by walking a directory tree. Filter child threads at their source. Follow the parent's card. Each [agent profile](../agent-matrix.md#discovery) identifies the available sources.

### Unified Admission and Lifecycle

Use real turn activity for discovery, continued reading and [freshness](perception.md#display-formula). Deliver the most recent entries first and log truncation at the source bound. There is no second cap on followed records.

| Situation | Action |
|---|---|
| New entry, agent running | Apply the integration's discovery condition and [inclusive window](mechanisms.md#parameters). Missing activity follows the agent's own admission rule. |
| New entry, program absent | Wait for reconciliation. A later launch or missed file event must recover without resetting SlashVibe. |
| Already tracked | Refresh title, activity and path regardless of program state. A missing activity time alone never evicts it. |
| Older than the window while running | Drop tracking even if no record file exists. Send no session end. An explicit archive, disappearance or left ID follows [different rules](perception.md#bookkeeping). |
| All programs exited or integration paused | Do not evict on a stopped program. Paused readers expose no tracked work to probes. |

## What a reader can learn from an update

A rename, a viewed signal and a usage increment all come from the same sources. Each has a different lifetime.

### Title rules

A manual rename reaches an existing card on the next file change or periodic reconciliation. Refresh the tracked entry even after the agent exits. Otherwise its final rename can be lost.

### Viewed state

A change in native viewed state can clear the Island's unread dot. Fan out the one-time signal from a single subscription. Neither cache nor replay it. If lost, the dot may persist until another signal, a jump or removal of the card. A local CLI without viewed evidence relies on a jump. The physical device tracks read state independently.

### Unified Tick Engine and Read Scope

Stagger periodic reads on one schedule. Event-driven and scheduled reads publish the same facts. Only the owning agent's [consent and lifecycle](mechanisms.md#startup-pause-and-exit) authorize collection.

- Count usage only while observing. On launch and after re-enabling, start at the end. Stop accounting before releasing the subscription on revocation.
- Add increments directly. For cumulative counters, use the first reading per session as baseline, then count differences. Group totals by provider and month. Apply [Claude](agents/claude.md#side-channels) and [Codex](agents/codex.md#side-channels) prompt semantics before aggregation.
- A gap during file replacement can lose lines. In-place truncation can replay increments and overcount. See [usage statistics](../../App/usage-stats-system.md).

## Adding a reader

First check whether another feature already reads this resource. If a new read is necessary, document its scope and how to recognize incompatible source data.

### Resident read ledger

Record each recurring read and any exemption in its agent's Resources section. On-demand jumps are outside the ledger. Evidence and inferred jumps reuse indexed snapshots. Usage consumes existing lines. Device quota slots read shared run signals.

### Drift Contract for Private-Contract Resources

Classify each source as public, de facto stable or private. For private paths, tables and event formats, record the local version and at least one other verified version on integration.

Require only what identifies the session and its work. Missing optional values remain unknown. Log the degradation once and continue. If the table or a required field is missing, log the cause and stop that manifest stream. See [changed event envelopes](agents/codex.md#record-reading) and [missing columns](agents/opencode.md#discovery).
