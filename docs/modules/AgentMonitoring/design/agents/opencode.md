# OpenCode

OpenCode 2.x runs turns in a shared background service. The desktop App can open any session. A terminal UI (TUI) holds only the one it shows. The service tells SlashVibe what is running. Closing those programs and losing the service have different effects.

## Where the evidence comes from

The service supplies events and the terminal supplies a return target. The session index alone supplies neither.

### Hook installation

Install only managed `server.js` and `tui.js` under `~/.config/opencode/plugins/slashvibe/`. Custom `OPENCODE_CONFIG_DIR` and `XDG_CONFIG_HOME` roots are unsupported. Apply [ownership and repair rules](../mechanisms.md#hook-installation).

### Perception

The terminal starts the service as `opencode serve`, the desktop App as `opencode-cli serve`. Whichever comes second attaches to the running one. An absent service proves absence for every session, even with the desktop App open. With a running service, the open desktop App holds every session authoritatively. A TUI holds only the session it shows, as best-effort evidence, so one on its home page holds none. Of several TUIs showing a session, the one that started first is its holder. Validate PID and start time to exclude reused processes. A missing viewer directory holds nothing. An unreadable directory yields no verdict. Skip and log individual unreadable records.

### Discovery

The running desktop App can open any recent unarchived session across directories, so discovery takes them all. Without it, discovery takes only a session a live TUI shows. Live events introduce sessions either way. The desktop App is no jump target.

With the App closed, a session no TUI shows any longer keeps its card through recent live activity, or while an [unanswered request](../perception.md#unanswered-requests) holds it for the running service. Any TUI that shows it again restores it. Another TUI takes over the [CLI window binding](../perception.md#bookkeeping) once the old hold has lapsed.

Over-age eviction runs while the App or any live TUI runs, whichever page it shows. Once all have closed, their evidence expires and only recent activity or an unanswered request can keep a card visible.

The `session_v2` index supplies at most 200 rows. Require `id` and `parent_id`. Title and directory may be missing. Use the later of busy and idle time. Older 2.0.x versions may supply only `time_idle`. Skip rows with neither. Forks leave the original listed. Reverts keep the same ID.

A session whose row is gone has ended; one past the 200-row limit has not.

### Record reading

Discovery replays the session's last turn once, if it started before monitoring did, so its card has a status and time after a restart. `time_busy` starts the turn and is its live turn key. `time_idle` ends it, with `idle_outcome` `succeeded`, `failed` or `interrupted`. A new turn leaves both from the turn before, so an end earlier than the start means the turn is running.

Replay nothing without `time_busy`, or for a finished turn with an unknown or missing outcome. Read the rows again for the replay: a turn older than the live one would replace it. Prompts, replies and every later change come from live events.

### Live events

Reject frames missing `sessionID` or tool frames missing their name during plugin reload. Preserve event order by accepting each ordinary frame before forwarding the next. Otherwise a fast turn can end before it starts and stay on screen as working. Approvals keep their response connection open without delaying later events.

## How events become turns

Use native session IDs. A child session never creates its own card. Each of its runs is a subagent turn of the parent session that owns its tools, approvals and questions. The `subagent` tool returns at once, so the parent's turn usually ends, and may be replaced, while the child still waits for an approval.

### Judgment

The service executes every turn. Its confirmed death aborts the work. The live event `session.execution.interrupted` also proves interruption.

## What the user can do

OpenCode keeps its own approval prompt. The user can decide in either place, but the session accepts only one answer.

### Presentation

Show prompts unchanged. Screen display requires [compatible firmware](../../../Device/links/SV-cdc-display-downlink.md#task-providers).

### User actions

Jump to the TUI displaying the session or the most recently switched TUI. Re-evaluate at jump time. The service's original terminal may be unrelated. Report a missing target if no TUI has an identifiable terminal. Switching requires `router.current()` and `router.navigate()`. A missing `session.root` leaves a child jump usable by child ID.

### Write-back

Both OpenCode and Screen can answer an approval. First answer wins. `permission.replied` closes the card and pending connection. So does the end of the gated tool call: an interrupted session fails its unfinished tools without replying to their requests. A Screen answer is delivery, not a decision: until OpenCode confirms it, the request stays pending and Screen hands it off to the Mac. Reply through `ctx.permission.reply` inside the service. The service loads one plugin instance per project directory. Each receives every directory's events, but can answer only requests asked in its own. Offer the reply to each loaded instance until one accepts it. If none does, the plugin asks the asking directory's instance for the session's pending requests. Only its list counts: other directories' instances list none. The answer is not sent again.

| The asking directory's list | Result |
|---|---|
| Lacks the request: it ended and its event was missed | The plugin reports it settled and the card closes |
| Has the request | The hand-off stays. SlashVibe logs the kind of the last reply error, without the request or the error message |
| Unknown: no instance of that directory is loaded, or the list fails | The same, even if the request was answered in OpenCode |

**Deny rejects every pending approval in the session and interrupts its turn.** Never offer `always`. Questions and forms have no reply channel. `form.replied` or `form.cancelled` closes a question. So does the end of the tool that raised its form; a form no tool raised waits for its own event. Ignore global forms.

## What runs while enabled

Opt in through Settings → Agent connections. The home Connect prompt excludes OpenCode. There is no quota, viewed state or token usage.

### Resources

Monitor the service and desktop App processes, `<state>/opencode-viewers/<pid>.json`, `~/.local/share/opencode/opencode.db`, managed plugins and `state/opencode.sock`. Leave the password-bearing `service.json` files, SSE feed and database event table untouched.
