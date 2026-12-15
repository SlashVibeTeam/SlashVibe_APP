# 0007 Third-Party Plugin SDK, Packaging, and Process Lifecycle

Manage plugin installation and configuration in one place. Run device extensions as supervised local processes. [Speech recognition plugins](../modules/Plugins/overview.md) share packaging but run per dictation.

## Context

The SlashVibe device (480×800 screen, KEY1–KEY4, joystick, no touch) connects over a single USB link held exclusively by the host app. To let developers extend the device without exposing USB transport or requiring per-platform integration code, the SDK needs one cross-platform integration surface (macOS today, portable to Windows/Linux), a native configuration UI in the host, and predictable process management for resident plugins.

Display arbitration and microphone subscription are decided in [0008](0008-source-switching-and-audio-session.md). Detailed wire, disk, and state-machine contracts live in [plugin-link-v1](../modules/Plugins/plugin-link-v1.md), [plugin-package-v1](../modules/Plugins/plugin-package-v1.md), and [plugin-process-lifecycle](../modules/Plugins/plugin-process-lifecycle.md).

## Decision

- **Transport.** Give each managed device plugin a local WebSocket endpoint and token at launch. Standard clients provide framing across languages without platform-specific identity checks. Reserve USB ownership and source switching for the host.
- **Presentation.** Plugins supply pixels or a component tree and receive device events without synthesizing Mac input. A read-only inspection surface lets users preview a plugin without displacing the active one.
- **Packaging.** Use a manifest, host-rendered configuration and a common package layout for official and external plugins. Static declarations allow configuration before launch. The user supplies the runtime. The host must explain an unavailable engine.
- **Lifecycle.** Start enabled resident plugins with the host. Require activation, deactivation and heartbeat. Wait for process exit before replacement to avoid duplicate processes and allow cleanup. Restart crashes with backoff.

## Consequences

- **Positive**: Low integration barrier with one cross-platform protocol and no port/discovery setup for plugin authors.
- **Positive**: Config, secrets, enablement, and install/uninstall cleanup converge under one host-managed root (`~/.slashvibe/`).
- **Positive**: Confirmed-exit stopping prevents duplicate processes and gives compliant plugins a chance to clean up child processes via `deactivate`.
- **Negative**: The host must maintain a dedicated loopback WebSocket server, token auth, and process supervision (memory, crash backoff, and up to a 5-second stop wait on host exit).
- **Negative**: Form expressiveness is bounded by the manifest schema, and startup cost grows with the number of enabled plugins.
- **Negative**: Newly imported device plugins are enabled by default and run immediately; microphone authorization and one-click stop-all are deferred (see [0008](0008-source-switching-and-audio-session.md)).
- **Negative**: The install directory is scanned only at host startup; manual disk edits take effect on the next launch.

## Alternatives Considered

- **Webview configuration page** (Stream Deck / VS Code style): Rejected for config forms. Forces every plugin to ship front-end UI and widens host web-container maintenance; the optional `page` is for plugin UI, not config.
- **Dynamic discovery (unmanaged processes)**: Rejected for now. Forces plugin authors to solve ports/discovery and prevents auto-start and pre-run configuration.
- **Unix domain sockets**: Rejected for the external SDK. Process-identity checks differ on Windows; internal OTA/debug channels stay on Unix sockets.
- **Direct device connections**: Rejected. Breaks single-host USB ownership and unified scheduling.
- **Signal-only stop or optional `deactivate`**: Rejected. Signal-only stop races with restarts and leaks child processes because plugins own their own runtimes.
- **Manual per-plugin start/stop, activation events, or directory watching**: Rejected for now. Resident plugins should start with the host; deferred activation and filesystem watching can be added later if needed.

## Related

- Depends on: [[adr/0001-macos-app-as-business-source]]
- Related: [[adr/0008-source-switching-and-audio-session]]
- Related: [[modules/Device/overview]]
- Related: [[modules/Plugins/third-party-sdk-architecture]]
- Related: [[modules/Plugins/plugin-link-v1]]
- Related: [[modules/Plugins/plugin-package-v1]]
- Related: [[modules/Plugins/plugin-process-lifecycle]]
