# Grok Build

How Grok Build fills in the twelve steps of [the process](../process.md). Grok Build is xAI's terminal agent, the `grok` command; it is a different product from Grok Bot, and the two share no session identity. Like Claude and Codex it has two sources: hooks that report live, and session files that are followed. Its data root is `$GROK_HOME` when that is set and non-empty, else `~/.grok`.

The formats follow the Grok Build 1.0.44 user guide (`~/.grok/docs/user-guide/10-hooks.md`) and the open-source repository `xai-org/grok-build` at revision `559751f`. No sample of a 2.0.x session exists; the synthetic fixtures in `Tests/Fixtures/AgentMonitor/grok-build/` are written from those sources. The mapping is in `GrokBuildObservationAdapter` and `Sources/SlashVibeInfrastructure/AgentMonitoring/ReadLayer/GrokBuild/`.

## Facts in

### Hook installation

- **Configuration.** One file of its own, `$GROK_HOME/hooks/slashvibe.json`, written from `GrokBuildHookTemplate`. Grok Build trusts every `*.json` in that directory, so the directory is shared with other tools.
- **Events.** Nine, all fire-and-forget: `SessionStart`, `SessionEnd`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PostToolUseFailure`, `Stop`, `StopFailure`, `StopCancelled`. None waits for an answer. Each handler carries a 5-second timeout, because the default of `Stop` and `PostToolUse` is a 600-second gate.
- **Driver.** The installer's plugin-file form with a shared directory: a file of the same name without the marker is refused, uninstall removes only our file and leaves the directory. No `$GROK_HOME` means Grok Build was never run: the install waits until the directory appears, and the health patrol installs it then.
- **Relay.** `--source grokbuild` on `state/grok-build.sock`.

### Perception

- **One channel: the live-session registry.** `$GROK_HOME/active_sessions.json` lists `{session_id, pid, cwd, opened_at}` per open TUI. A clean exit removes the entry; a crash leaves it behind. An entry is held only while its process is alive and started no later than the session was opened, with 2 seconds of slack, so a reused pid does not hold it.
- **One probe per round.** `GrokBuildReachabilityDetector` reads the registry once and asks the process table once per entry ([Process probes](../mechanisms.md#process-probes)). Discovery, the admission and eviction gates, the record reading and the liveness evidence read the same memo.
- **Channel probe.** The detector is also the channel probe: held is `alive` (`authoritative`, a CLI window), an entry that is gone or no longer held is `absent` (`authoritative`). A registry that cannot be read, or a process whose state cannot be read, leaves the channel `silent`.
- **Executor.** The relay's parent process, as for every agent with hooks. That this is the `grok` process is not verified on a real machine.

### Discovery

- **Index.** The registry. Discovery needs a held entry and the session's `summary.json`; a TUI that has not been sent a prompt has none yet, and the next round decides again. A session marked hidden, such as a subagent fork, builds no card.
- **Admission gate.** A TUI holds some session. A session must be inside the discovery window; its activity is `last_active_at` from `summary.json`, else `opened_at`, and a session with neither is admitted.
- **Title and working directory.** `generated_title`, else `session_summary`; `info.cwd`, else the registry's `cwd`.
- **Session directory.** `sessions/<cwd, URL-encoded>/<session-id>/`. A cwd whose encoding is longer than 255 bytes lives in a hashed group directory, which is found by looking one level into the group directories for the session id.
- **Anchor at discovery.** From the holding pid: its tty and the terminal above it in the process tree, the same parts the Claude and Codex resolvers use; without one the claim is "held without an anchor". The surface is `.cli`.
- **Eviction.** Over-age eviction every 10 seconds through the shared `PersistedSessionOwner` implementation ([unified read layer](../read-layer.md#unified-admission-and-lifecycle)); nothing is evicted while no TUI holds a session.

### Record reading

`updates.jsonl` in the session directory is followed through the tail pool from the start of its last user message line, the current turn. Reading stops when no TUI holds the session; when a TUI holds it again, the current turn is read again from its start. A process whose state cannot be read neither stops nor restarts the reading.

| Grok record | Observation |
|---|---|
| `_meta.promptId` of a line | The turn key, the same value as the hook's `promptId`. A user message line without a key holds its prompt until the next line with a new key opens the turn |
| `user_message_chunk` | The prompt of the next turn |
| `agent_message_chunk` | Progress |
| `turn_completed { prompt_id, stop_reason, agent_result }` | `end_turn` completed, `cancelled` aborted, anything else failed |
| A key not yet seen while a turn runs | Nothing: a late line of an older turn |

- **Drift.** An unreadable registry means no discovery that round, and the tracked sessions stay. An unreadable `summary.json` skips that session. A JSON line without `update.sessionUpdate` stops reading that session; a torn line is skipped. Each is logged as `grok_build_format_mismatch`, once per reason ([Drift Contract for Private-Contract Resources](../read-layer.md#drift-contract-for-private-contract-resources)).

### Live events

| Hook event | Observation |
|---|---|
| `SessionStart` | Session started, surface `.cli`, working directory, terminal anchor from the relay context |
| `UserPromptSubmit` | New turn: key `promptId`, prompt `prompt`; the anchor is pushed again |
| `PreToolUse`, `PostToolUse`, `PostToolUseFailure` | Tool activity keyed by `toolUseId`; `run_terminal_command` shows as a shell command |
| `Stop` with `reason` `end_turn` or none; `StopFailure`; `StopCancelled` | Completed; failed; aborted |
| `SessionEnd` | Session ended |
| `permissionMode` on any frame | Approval level: `default` asks always, `auto` asks for exceptions, `bypassPermissions` runs everything, others unknown |

- `hookEventName` (snake_case) and `hook_event_name` (PascalCase) are both accepted.
- A frame that carries `subagentType` produces nothing: a subagent has its own session, and it is not hung under the parent turn. A terminal event without `promptId`, such as the `Stop` a closing session sends, produces nothing; `SessionEnd` ends the session.
- A frame without `sessionId`, without its turn or tool id, or with an unknown event name is rejected as a whole.
- **Yield rule and pairings.** None: no event waits for an answer.
- **Foreign hosts.** Grok Build also runs the hooks in `~/.claude/settings.json` and `~/.cursor/hooks.json`, and the Grok Build desktop app, built on Cursor, runs those in `~/.claude/settings.json`. The relay drops a frame whose hook runner set both `GROK_HOOK_EVENT` and `GROK_SESSION_ID` unless its source is `grokbuild`, and a frame with a `CURSOR_VERSION` variable and a `cursor_version` field always. A dropped frame writes no stdout, exits 0 and is logged as `foreign_host_hook_dropped`; it is not redirected, since the host's own hooks report the same event.

## State

### Reduction

Session = `SessionID(.grokBuild, session_id)`. Turn key = `promptId`, the same in hook frames and in `updates.jsonl`; tool key = `toolUseId`.

### Judgment

- **Executor.** The relay's parent process (see [Perception](#perception)).
- **Abort.** `StopCancelled` live, and `turn_completed` with `cancelled` on disk.

## Action

### Presentation

- **Device screen.** Grok Build sessions show on the dashboard. The firmware has no Grok Build provider code yet, so its cards borrow the Grok Bot code and icon ([task providers](../../../Device/links/SV-cdc-display-downlink.md#snapshot-downlink-and-acknowledgement)) until one is assigned.
- **Island.** Labelled "Grok Build". The prompt is shown as it is: no wrapper format is known.

### User actions

| Request | Capability |
|---|---|
| Approval, question, plan approval | None produced |

**JumpAnchor.** Pushed by `SessionStart` and `UserPromptSubmit` from the relay context, and inferred at discovery from the holding pid (see [Discovery](#discovery)).

### Write-back

None. A Grok Build hook cannot approve for the user (an `allow` only means "no objection"), so nothing is written back.

## Runtime

### Side channels

None: no quota, no viewed signal, no token usage.

### Start, pause and exit

- **The switch** is the "Grok Build" row of Settings › Agent Connection, off by default: the user's consent to install and remove the hook file, stored as `grokbuild` in the consent set. The home page prompt does not turn it on. A conflicting file of the same name is reported on the row.
- Nothing beyond the plane: the registry reads, the ingress and the tail form one plane.

## Resources

One row per resident read.

| Category | Resource | Supported feature | Integration | Driver |
|---|---|---|---|---|
| Config | `$GROK_HOME/hooks/slashvibe.json` | Hook installation | ProviderSpec plugin-file form, shared directory (`GrokBuildHookTemplate`) | Startup self-check installs what is missing; 60s health patrol repairs by byte comparison |
| socket | `state/grok-build.sock` | Live events | `HookTransport` → `GrokBuildObservationAdapter` | Resident listener |
| File | `$GROK_HOME/active_sessions.json` | Discovery, holding, liveness, anchor at discovery | `GrokBuildReachabilityDetector` | `grokbuild.sessions` 3s; `grokbuild.liveness` 3s; over-age eviction 10s |
| File | `sessions/<cwd>/<id>/summary.json` | Title, activity time, hidden sessions | `GrokBuildIngress`, read again when its mtime changes | With `grokbuild.sessions` |
| File | `sessions/<cwd>/<id>/updates.jsonl` | Turn start, progress and end; recovery after a restart | `FileTailPool` → `GrokBuildIngress` | `grokbuild.tail` 3s |

Not read: `auth.json`, `agent_id` and the other credential files, `chat_history.jsonl`, the search index. Nothing under `$GROK_HOME` is written except the hook file.

Limits:

- No 2.0.x sample: the formats rest on the 1.0.44 guide and the open-source code, and may differ from what 2.0.x writes.
- A `GROK_HOME` set only in a shell is invisible to SlashVibe: the hook file goes to `~/.grok/hooks/` and the sessions are not found.
- No "needs you" state: a hook cannot carry an approval, and Domain has no type for "needs a person but has no specific question".
- No subagent turns; no token usage, quota or viewed signal.
- Of the shared hook scenarios Grok Build runs those that need neither approvals nor subagents (`ConformanceHarness.HookFeature`).

## Related

- Related: [[modules/AgentMonitoring/design]]
- Implemented by: `Sources/SlashVibeInfrastructure/AgentMonitoring/ReadLayer/GrokBuild/`
- Implemented by: `Sources/SlashVibeInfrastructure/AgentMonitoring/Providers/GrokBuild/`
- Implemented by: `Sources/SlashVibeApp/Composition/GrokBuildComposition.swift`
