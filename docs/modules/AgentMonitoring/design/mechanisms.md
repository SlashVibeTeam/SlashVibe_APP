# How monitoring starts, pauses and judges evidence

Collection begins only for enabled integrations. A failed check on one agent must not disrupt another or turn an unreadable source into proof that a session ended.

## Hook installation

- Only events needing a response may block the agent. Replace the bundled relay atomically at launch. Update configuration atomically.
- Before editing a provider, check every affected configuration and work out every change. Back up each changed file to one overwritten `<config>.slashvibe-backup`, with the file's own permissions; a backup that cannot be written fails the change. Leave unreadable or ambiguous settings untouched: an unreadable file is never treated as absent. Respect an explicit Codex opt-out even on repair. If a later write fails, restore previous contents unless another writer changed them. Keep backups for manual recovery. Store backups of generated OpenCode scripts beside the relay, outside the directory watched by OpenCode.
- A configuration path that is a symbolic link stays one: the file it leads to is changed, or created when it is missing, while the copies and the Codex trust keys keep the link's own path. A generated plugin script must not be a link.
- The rolling backup answers what a file held before the latest change; `<config>.slashvibe-original` answers what it held before the first, so SlashVibe never overwrites or removes it. It is taken before a change writes anything, from each file as it is while the hooks file holds no `# slashvibe-` entry, checked on the raw bytes; `config.toml` carries no marker and follows the hooks file, so when SlashVibe created it, or an earlier version changed it, its original can hold the `hooks = true` that a disconnect leaves. A connection made by an earlier version already has entries: the hooks file's rolling backup becomes its original if it holds none, otherwise no original is claimed until the connection after a disconnect. A missing file has none. An original that cannot be written, or a rolling backup that may hold it and cannot be read, fails the change before anything is written.
- Match the `# slashvibe-` namespace across generations. Remove only our managed entries. Refuse a same-name plugin file without our marker. Another tool's denial can override an approval during testing.
- For consented agents, repair missing entries at startup and check for drift every minute. When a repair fails and the agent is still not in place, the reason shows on its Settings row and in one notice each time it changes; a refusal to reapply entries that are in place is only logged. A newer notice for an agent replaces its older one, and a fix or a new switch operation withdraws it. After two consecutive unhealthy checks, turn off only the affected integration. Its Settings row and the notice then give the reason of the last failed repair first, and a file that cannot be read is left as it is. Hooks the user turned off in Codex's `config.toml`, all of them by the flag or one of ours from `/hooks`, and a file that leaves this in doubt are drift that does not count: the switch stays on, nothing is written, and the check after the user settles it there is healthy again. An absent CLI is normal. Wait for its configuration directory before installing.
- Changing any integration invalidates pending repairs for the shared manifest. An uninstall follows any repair already writing. Failed removal preserves consent. A new consent starts with no previous repair failures.

## Startup, pause and exit

One runtime serves the machine. A second launch activates the first. Consumers must be ready before producers advance file offsets or a title or jump target can be lost permanently.

| Transition | Required behavior |
|---|---|
| Start or resume | Subscribe before producing. Resume the same session registry, and end the sessions of an integration that is off, including one revoked during the pause. Repeated activation is harmless. |
| Pause | Hide presentation, stop producers before readers, then stop scheduling and hooks. Release routes and leave pending actions read-only. Finish persisted batches already delivered. Drop new probes and hook frames. |
| Revoke one integration | Stop its usage accounting and collection, end its shown sessions and clear reply routes even for hidden sessions. Other agents continue. |
| Quit | Pause, reject new subscriptions, finish upstream streams, drain buffered work, then close consumers and outputs. A stale pause cannot stop a newer activation. |

## Liveness evidence source protocol

Each agent has a staggered three-second schedule on a monotonic clock that includes sleep. Keep the original phase across short delays. After a late wake, check once and skip missed beats. File scans, quota checks and other maintenance keep their delay after each run.

Only one check may be in flight per agent. When the app becomes active, ask all enabled agents for a fresh sample. A busy agent keeps one pending refresh and skips periodic requests. At six seconds, cancel the check, discard its result and reserve the same single refresh. Wait for the read to return before starting another, even if cancellation takes time. Other agents continue independently.

Pause and revocation invalidate the whole activation, including reads in progress, queued batches and batches already handed to the consumer. A quick restart cannot make old evidence valid again. A timeout or skipped beat contributes no evidence.

Debug logs correlate scheduling delay, collection time, queue time, reduction and screen reception by agent and round. Screen reception measures the handoff to the screen coordinator. It cannot confirm when the device rendered the card. Keep session content, file paths and credentials out of these timings.

Each agent supplies channels in priority order. Combine them once per tracked session. Host identity (PID, start time and kind) and confidence are independent.

| Evidence in this round | Verdict |
|---|---|
| Any channel holds the session | Alive, using the first holder's identity and confidence |
| All looked and found nothing | Absent, with the longest applicable grace period |
| No holder and a channel could not look | Frozen |
| Session omitted from the round | No update. Existing evidence continues to age. |

A file the agent has never written holds nothing. A file unreadable or not yet checked leaves that channel silent. Log failures once per reason. [The onboarding check](../../../../Scripts/checks/check_agent_onboarding.sh) keeps that distinction in one place. For effects on cards see [presence](perception.md#end-and-presence-contact).

### Process probes

Share one result per agent across discovery, presence, jumps and widgets for up to one second. Bypass the cache on an immediate refresh and on the first check with targets after reactivation. An event requiring current process membership can take one fresh sample per reconciliation. A tool that fails to launch or exits unexpectedly logs the reason and returns no match. The holding window absorbs brief misses.

### Parameters

| Limit | Meaning |
|---|---|
| 3 seconds | Probe interval |
| 6 / 9 seconds | Hold after authoritative / best-effort evidence. An idle terminal can maintain its hold. |
| 5 minutes | Grace after live turn activity |
| 24 hours, 7 days in Debug | Inclusive freshness and discovery window, also the limit on a continuous freeze |
| 24 entries | Default list bound. Each agent documents exceptions. |

## File read abstraction (two layers)

The agent identifies turn boundaries. Shared file reading locates the latest start by searching backwards, then delivers complete lines in order. Use the same boundary to identify the interrupted turn. Buffer partial lines and restart on truncation.

### Disk write amplification control

Avoid rereading unchanged contents, which can trigger filesystem metadata writes. Check size first, read only growth and bound the list before delivery.

### Persistence: disk is the source of truth

SlashVibe keeps no second session database. On restart use the native index and replay the latest turn where available. A live-only source must await new events. [Usage totals](../../App/usage-stats-system.md) and quota caches have separate persistence rules.
