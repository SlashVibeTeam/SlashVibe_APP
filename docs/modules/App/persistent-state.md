---
kind: reference
---

# Persistent state

Deleting the app can leave settings, recordings, plugins and third-party hooks behind. For a clean onboarding run start with [the reset procedure](#reset-for-a-first-launch-test). For a migration, identify the affected defaults, files and external tools below.

SlashVibe does not use App Sandbox, LaunchAgents or privileged helpers. Release builds register a standard Login Item once, guarded by `app.launchAtLogin.defaultApplied`. The Keychain holds login sessions and legacy speech keys.

Preference keys are declared in [AppPreferenceKeys.swift](../../../Sources/SlashVibeApp/Stores/AppPreferenceKeys.swift); Infrastructure storage keys in [InfrastructureStorageKeys.swift](../../../Sources/SlashVibeInfrastructure/Storage/InfrastructureStorageKeys.swift). For TCC permission semantics see [System permissions inventory](permissions.md).

## UserDefaults and Keychain

Install the first `ai.slashvibe.desktop` build manually after quitting the old app. The updater rejects a change of bundle identifier. The new app leaves the `com.slashvibe.desktop` preferences and session items untouched. Sign in and grant permissions again as needed. Both builds share `~/Library/Application Support/SlashVibe`, including recordings and databases. Avoid running them together or resetting this directory during the switch.

> The defaults domain is `ai.slashvibe.desktop`. A machine that ran an earlier self-signed build may still hold a `com.slashvibe.desktop.local` domain; it is only a leftover, and `reset_first_launch.sh` cleans it up.

| Key | Purpose |
|----|------|
| `onboarding.completed` / `onboarding.pendingStep` | Onboarding completion flag / resume-from-step marker; **first-launch gate** |
| `onboarding.accessibilityPrompted` / `onboarding.tutorial` / `onboarding.outcome` | One-time accessibility-permission prompt flag during onboarding / device tutorial checkpoint snapshot (JSON) / first-launch determination and outcome (`completed` / `skipped`) |
| `onboarding.accountSkipped` | The account page was passed signed out; kept across the Screen Recording relaunch, cleared on completion and rerun |
| `permissions.accessibility.promptRequested` | One-time accessibility-permission prompt flag; if not cleared, the prompt is not shown again |
| `slashvibe.auth.username` / `slashvibe.auth.displayName` | Cached profile, cleared when the active backend changes (`slashvibe.auth.origin`) |
| `agentIntegration.enabledProviders` | Set of agents whose hooks are switched on (string array). A new install stores it empty on first launch. Missing on a completed install means the older default, Claude Code and Codex. |
| `agentIntegration.grokBotEnabled` | Grok Bot read-only source switch. A new install stores false on first launch. A missing, corrupted or wrong-type value is treated as true. |
| `device.firmware.versionRecord.v1` | [Completed installs](../Device/update-distribution.md) for background update planning. Live probes never write this record. Discard corrupt JSON. |
| Other UI / settings keys (language, audio device, voice config, etc.) | See [AppPreferenceKeys.swift](../../../Sources/SlashVibeApp/Stores/AppPreferenceKeys.swift) (each key carries a doc comment) |

Keychain (login keychain, generic password items):

| service / account | Purpose |
|----|------|
| `ai.slashvibe.desktop.session` / auth origin | Access and refresh tokens together. Sign out to revoke the session. |
| `com.slashvibe.desktop` / `speech.custom.<protocol>.apiKey` | API keys written by speech-recognition adapters and removed platform protocols (`local-command`, `openai-compatible`, `elevenlabs-scribe`, `deepgram`). The app does not read them and does not delete them proactively (the recognition plugin's key lives in the plugin-managed config); `reset_first_launch.sh` clears them |

Deleting defaults leaves Keychain sessions in place. Isolated Debug suites keep tokens in memory. A Debug build opens another domain instead when `SLASHVIBE_DEBUG_PREFERENCES_DOMAIN` names one: the end-to-end run uses `ai.slashvibe.desktop.e2e` for that and deletes it when it is done.

### Known dead keys

These keys have no code references and exist only on machines that ran earlier builds:
`recording.shortcut.keyCode` / `recording.shortcut.modifiers`, `asr.lab.settings.configuration`, `app.previewLocale`,
`agentInbox.userEnabled`, `agentIsland.autoPresents`, `agentIsland.enabled`, `agentIsland.peekSize.width`, `agentIsland.peekSize.height`, `agentIsland.showTasks`,
`next.mock.plan` / `next.mock.billing` / `next.mock.creditsOut` (subscription mock state),
`settings.selectedCategory` (settings-panel memory key; the continuous settings page does not use it),
`next.dev.mode` (unused developer-mode key; the active key is `developer.mode`). Inspect residue with
`defaults read ai.slashvibe.desktop`; a reset clears the whole domain.

## On-disk state (Application Support / WebKit / `~/.slashvibe`)

| Path | Content |
|------|------|
| `~/Library/Application Support/SlashVibe/slashvibe.sqlite` (+`-wal`/`-shm`) | The only business database: dictation records (with the source context frozen at capture time), dictionary entries and rejected auto-learned words, voice and token statistics, local usage counters |
| `…/SlashVibe/DictationRecords/` | Dictation WAV audio |
| `…/SlashVibe/hook-relay` + `hook-manifest.json` | Deployed `agent-hook-bridge` binary + hook installation self-record |
| `…/SlashVibe/AgentMonitor/state/` | Per-agent Unix sockets (`claude-code.sock`, `codex-cli.sock`, `opencode.sock`, `claude-quota.sock`), `claude-quota-cache.json`, `opencode-viewers/` |
| `…/SlashVibe/Runtime/` | Single-instance lock `app-runtime.lock`, `screen-ota.sock`/`.lock`, `screen-debug.sock`/`.lock` |
| `…/SlashVibe/FirmwareUpdate/` | OTA activation journals (`screen-activation.json`, `mic-activation.json`) and `Archived/` |
| `…/SlashVibe/keymap.json` | User keymap bindings |
| `…/SlashVibe/software-update-state.json` | Software update check state |
| `~/.slashvibe/plugins/<folder>/` | Third-party plugin install directory: dropped in manually by the user, scanned read-only by the app (a missing directory is just an empty state); opening the folder from the app creates it when missing. Preserved on reset, since user content is not app state |
| `~/.slashvibe/plugin-configs/<plugin-id>.json` | Third-party plugin managed config (effective values: user values merged with manifest defaults; secrets in the same file). Keep the directory at 0700 and files at 0600. |
| `~/.slashvibe/plugin-state.json` | Third-party plugin enablement state: records only disabled plugin ids (`{"disabled": […]}`); a missing file means everything is enabled. Enable and disable write it, and uninstall removes the id; install and same-id replacement do not write it. Every SlashVibe build run by the same macOS user shares the file, so each write rereads it and changes only that plugin's record ([Enablement state](../Plugins/plugin-package-v1.md#enablement-state)). After a reset, all installed plugins are launched automatically on next start |
| `~/.slashvibe/plugin-data/<plugin-id>/` | Plugin private data directory (created by the host, 0700; not deleted on uninstall, contents are managed by the plugin) |
| `~/.slashvibe/.import-staging/` | Plugin package unpack staging (dot directory, not in the scan surface); removed with the root after a successful import, and any abandoned staging is cleared entirely at the next import. Reset does not clear it |
| `…/SlashVibe/Updates/` | Staging for app update packages and device firmware images: files are content-addressed by the manifest's sha256, `<sha256>.part` is a resumable-download fragment, `<sha256>.txrx-manifest.json` is the device firmware sidecar, and `manual/` holds the `.app` copied out when the install location is not writable, guiding a manual drag. Installed packages are removed per package; the directory itself is not guaranteed empty, and reset deletes it with the `SlashVibe` directory |
| `~/Library/Caches/ai.slashvibe.desktop/WebsiteFavicons/` | On-disk favicon cache for dictation source websites, named by host hash, expires after 7 days |
| `~/Library/WebKit/ai.slashvibe.desktop` and the same-named directory under `~/Library/Caches/` | WKWebView default persistent storage (plugin pages; small, but the directory gets created) |

Note: the current implementation does not write `~/Library/Application Support/StartUpSpeechBar/`; a directory with that name left on disk is cleaned up by `reset_first_launch.sh`.

## Configuration written into third-party tools

Hook installation writes a SlashVibe section into other tools' config files. **This is the only state that survives after the app is deleted and makes external tools keep calling `hook-relay`.** Next to each of the three files of Claude Code and Codex it can leave `<file>.slashvibe-backup` (before the latest change) and `<file>.slashvibe-original` (before the first one, never removed), which call nothing ([Hook installation](../AgentMonitoring/design/mechanisms.md#hook-installation)):

| File | Content written | Marker / restore |
|------|----------|-------------|
| `~/.claude/settings.json` | slashvibe-managed hook group + a managed `statusLine` command (the original command is encoded in that command's comment) | Hook marker `slashvibe-claude-managed`; statusLine marker `# slashvibe-claude-statusline-v1:`, restored on uninstall from that comment. Copies `settings.json.slashvibe-backup` and `.slashvibe-original` |
| `~/.codex/hooks.json` | codex hooks group | Copies `hooks.json.slashvibe-backup` and `.slashvibe-original` |
| `~/.codex/config.toml` | `hooks = true` feature flag + hook trust sub-table `[hooks.state."<key>"]` (`trusted_hash = "sha256:<hex>"`; there is no official installer API, so it is written in Codex's own format) | Copies `config.toml.slashvibe-backup` and `.slashvibe-original`, preserve unrelated settings |
| `~/.config/opencode/plugins/slashvibe/` | `server.js` and `tui.js` OpenCode plugin files | Marker-checked files; uninstalled via the in-app OpenCode switch or deleted by hand |

The self-record is `hook-manifest.json`.

## Not needed / must not touch

| Item | Conclusion |
|----|------|
| `com.apple.TCC` permission database | Managed by the system; the app cannot modify it directly. On the app side, only delete `permissions.accessibility.promptRequested` so the prompt is sent again. Reset the system permissions themselves with `tccutil reset` |
| LaunchAgents / privileged helpers | Not used (Release builds register a standard Login Item via `SMAppService.mainApp` once on first launch; manage in Settings or System Settings › Login Items) |
| Unified logging (subsystem `ai.slashvibe.desktop.v2`) | No effect on first-launch behavior, can be ignored |
| Read-only consumed directories such as `~/.claude/projects`, `~/.codex/sessions` | Read-only; must not be touched during a reset |

## Reset for a first-launch test

- The only entry point is `Scripts/dev/reset_first_launch.sh` (usage in [Scripts/README](../../../Scripts/README.md)): it requires the app to quit first (a running app writes defaults back on exit and holds the Runtime lock), then clears defaults, on-disk state and session and legacy Keychain entries. `--snapshot` exports defaults first for upgrade-path replay, `--tcc` also resets the four TCC permissions scoped to the bundle id, and `--dry-run` prints the actions only.
- Cleared: the defaults domain (including the legacy `.local`), `~/Library/Application Support/SlashVibe` and `StartUpSpeechBar`, `~/.slashvibe/plugin-configs` and `plugin-state.json`, WebKit / Caches / Saved Application State / HTTPStorages, the hook configs in the section above, session items and the old `speech.custom.*` Keychain entries.
- Preserved: the user-dropped `~/.slashvibe/plugins/` directory and the plugin private data `~/.slashvibe/plugin-data/` (contents are managed by the plugin). `~/.slashvibe/.import-staging/` is not cleared; the next import clears it entirely.
- The reset leaves each `.slashvibe-original` and `.slashvibe-backup` beside its [hook configuration file](#configuration-written-into-third-party-tools).
- Two invariants: delete defaults with `defaults delete` so it goes through cfprefsd — do not `rm` the plist (the cfprefsd cache may write the old values back); clean hook configs by marker namespace, leave only the inert `hooks = true` and trust entries in `~/.codex/config.toml`, and treat the in-app per-agent switch as the authoritative uninstall entry.
- TCC resets are scoped to the bundle id: `tccutil reset <service>` without a bundle id revokes authorization for all apps. A bare-binary run leaves a TCC entry shown under the executable name (for example "SlashVibeApp"), which a bundle-id reset cannot match and which is harmless. A local ad-hoc build changes the CDHash and triggers re-authorization; a team-signed build's DR does not change across rebuilds (see [System permissions inventory](permissions.md)).
- Test matrix: first launch (onboarding / permissions / login) → second launch (onboarding stays closed, state is kept) → existing-user upgrade (launch the new version with old defaults preserved). For distribution, test the `Scripts/build/build_dmg.sh` artifact (with quarantine) rather than running from Xcode.

## Related

- Related: [[modules/App/permissions]]
