# Grok Build fixtures

Hand-written synthetic data for the Grok Build terminal agent; no real session content. No
Grok Build 2.x session sample was available when these were written, so the shapes follow
these sources:

- Hook payloads: the Grok Build 1.0.44 user guide, `~/.grok/docs/user-guide/10-hooks.md`
  ("Writing Hook Scripts", "Stop Decision Control").
- `active_sessions.json`: `crates/codegen/xai-grok-active-sessions/src/lib.rs` in the open
  source repository `xai-org/grok-build` (revision `559751f`).
- `summary.json`: `struct Summary` in `crates/codegen/xai-grok-shell/src/session/persistence.rs`
  of the same repository.
- `updates.jsonl`: `SessionUpdateEnvelope` in `session/storage/mod.rs`, `_meta.promptId` in
  `acp_session_impl/updates.rs` and `turn_completed` in `extensions/notification.rs` of the
  same repository.

When real 2.x samples exist, correct the shapes here to match them and add a `home-2.0/`
for the second format.

| File | Content |
|---|---|
| `hook-turn.payloads.jsonl` / `.contexts.jsonl` | One session's frames: 0 SessionStart, 1 UserPromptSubmit (p1), 2 PreToolUse (run_terminal_command), 3 PostToolUse, 4 PreToolUse (search_replace), 5 PostToolUseFailure, 6 Stop (end_turn), 7 a subagent's UserPromptSubmit, 8 StopCancelled (p2), 9 StopFailure (p3, with only `hookEventName`), 10 the Stop at session end (channel_closed, no promptId), 11 SessionEnd |
| `home-1.0/` | One `GROK_HOME`: `active_sessions.json` with two entries (4242 held, 4343 left over); the session directory with `summary.json` and `updates.jsonl` (p1 one full turn; p2's user message carries no promptId, the next line does) |
