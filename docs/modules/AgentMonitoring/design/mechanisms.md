# How monitoring starts, pauses and judges evidence

Collection begins only for enabled integrations. A failed check on one agent must not disrupt another or turn an unreadable source into proof that a session ended.

## Hook installation

- Only events needing a response may block the agent. Replace the bundled relay atomically at launch. Update configuration atomically.
- Copy each configuration file to one overwritten `<config>.slashvibe-backup` before every change by install, repair or uninstall. A second file an install changes, such as Codex `config.toml`, gets its own backup once per install. A backup that cannot be written fails the change. The backup takes the file's own permissions, as the original does. An existing file that cannot be read or merged into (no permission, a `config.toml` that is not UTF-8 or sets `features` outside a `[features]` table) is never treated as absent: the change fails with `configUnreadable` and leaves it byte for byte. One that cannot be written fails with `configUnwritable`. A `hooks.json` that is not valid JSON is backed up and replaced. A configuration path that is a symbolic link stays one: the file it leads to is changed, or created when it is missing, while the backup, the original and the Codex trust keys keep the link's own path. Install and uninstall work out every change before their first write. Plugin files are ours: uninstall removes them without a backup, and one it cannot remove fails the uninstall.
- The rolling backup answers what a file held before the latest change; `<config>.slashvibe-original` answers what it held before the first, so SlashVibe never overwrites or removes it. It is taken before a change writes anything, from each file as it is while the hooks file holds no `# slashvibe-` entry, checked on the raw bytes; `config.toml` carries no marker and follows the hooks file, so when SlashVibe created it, or an earlier version changed it, its original can hold the `hooks = true` that a disconnect leaves. A connection made by an earlier version already has entries: the hooks file's rolling backup becomes its original if it holds none, otherwise no original is claimed until the connection after a disconnect. A missing or empty file has none. An original that cannot be written, or a rolling backup that may hold it and cannot be read, fails the change with `backupFailed` before anything is written.
- Match the `# slashvibe-` namespace across generations. Remove only our managed entries. Refuse a same-name plugin file without our marker. Another tool's denial can override an approval during testing.
- For consented agents, repair missing entries at startup and check for drift every minute. A `hooks = false` the user wrote in Codex `config.toml` counts as drift even with every entry in place: the repair fails with that reason and leaves the file, the switch stays on, and the next check after the line is removed connects again. The reason of a failed install shows on the agent's Settings row and in one notice each time it changes; a newer notice for an agent replaces its older one, and a fix or a new switch operation withdraws it. A check that finds an agent with nothing to repair counts as a fix. After two consecutive unhealthy checks for any other reason, turn off only the affected integration. Its Settings row and the notice then give the reason of the last failed repair first, and a file that cannot be read is left as it is. An absent CLI is normal. Wait for its configuration directory before installing.

## Startup, pause and exit

One runtime serves the machine. A second launch activates the first. Consumers must be ready before producers advance file offsets or a title or jump target can be lost permanently.

| Transition | Required behavior |
|---|---|
| Start or resume | Subscribe before producing. Resume the same session registry, and end the sessions of an integration that is off, including one revoked during the pause. Repeated activation is harmless. |
| Pause | Hide presentation, stop producers before readers, then stop scheduling and hooks. Release routes and leave pending actions read-only. Finish persisted batches already delivered. Drop new probes and hook frames. |
| Revoke one integration | Stop its usage accounting and collection, end its shown sessions and clear reply routes. Other agents continue. |
| Quit | Pause, reject new subscriptions, finish upstream streams, drain buffered work, then close consumers and outputs. A stale pause cannot stop a newer activation. |

## Liveness evidence source protocol

Each agent supplies channels in priority order. Combine them once per tracked session. Host identity (PID, start time and kind) and confidence are independent.

| Evidence in this round | Verdict |
|---|---|
| Any channel holds the session | Alive, using the first holder's identity and confidence |
| All looked and found nothing | Absent, with the longest applicable grace period |
| No holder and a channel could not look | Frozen |
| Session omitted from the round | No update. Existing evidence continues to age. |

A file the agent has never written holds nothing. A file unreadable or not yet checked leaves that channel silent. Log failures once per reason. [The onboarding check](../../../../Scripts/checks/check_agent_onboarding.sh) keeps that distinction in one place. For effects on cards see [presence](perception.md#end-and-presence-contact).

### Process probes

Share one result per agent across discovery, presence, jumps and widgets for up to one second. An event requiring current process membership can take one fresh sample per reconciliation. Unlike unreadable files, a tool that fails to launch or exits unexpectedly logs the reason and returns no match. The holding window absorbs brief misses.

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
