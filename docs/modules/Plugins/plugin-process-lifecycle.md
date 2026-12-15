# How a device plugin starts, runs and stops

Suppose a user disables a running plugin and immediately enables it again. The switch can change twice before the old process exits. The host must wait for that exit before launching a replacement. **One plugin ID can have at most one running process.**

This lifecycle applies to resident device plugins. [Speech plugins](../VoiceInput/custom-speech.md) run on demand.

## From installation to readiness

The [enabled setting](plugin-package-v1.md#enablement-state) records what the user wants across launches. New installations default to enabled. At startup the host scans real directories, ignoring symlinks. Manual changes on disk become visible on the next launch.

### Phases

| What the user sees | What the host knows |
|---|---|
| Launching | The host is starting the plugin or waiting for its predecessor to exit. |
| Waiting for connection | A process exists but has no active connection. |
| Initializing | The [handshake](plugin-link-v1.md#connection-and-handshake) succeeded. The plugin is preparing to work. |
| Running | Activation completed and the plugin sent `ready`. Business messages are allowed and the crash count resets. |

A running plugin can reconnect without a restart. A lost connection affects [device access](third-party-sdk-architecture.md#when-access-ends). It cannot establish that the process died.

## Stopping and restarting

A stop request begins cleanup. **Only exit completes it.** The host observes even immediate exits exactly once and ignores late exits from a previous process.

Stopping usually takes only tens of milliseconds, so a separate “Stopping” phase would flash briefly. To avoid that flicker, the UI shows Disabled or Launching immediately, even when the old process takes several seconds to exit.

### Transition table

| User action | What changes now | What happens after exit |
|---|---|---|
| Enable | Clear retries. Start if no process or launch is pending. | If already stopping, start one replacement when enabled. |
| Disable | Show Disabled, cancel queued launches and request a stop. If still disabled when launch finishes, stop that process too. | Stay stopped while disabled. |
| Restart | Ignore while disabled. Otherwise reset retries and show Launching. | Start the replacement if still enabled. |
| Quit SlashVibe | Stop plugins without a separate confirmation. | Shut down the device runtime after plugins can release the Screen. |

### If the plugin does not exit

Send `shutdown` to a connected plugin and ignore further business messages. Its `deactivate()` must clean up child processes, files and network resources. The host can stop only the process it launched directly.

Allow two seconds for cleanup before SIGTERM. If already disconnected, send SIGTERM immediately. Escalate to SIGKILL five seconds from the original stop request. Continue tracking until exit.

### Replacement and removal

During either operation suspend automatic launches. Wait for exit before changing installed files or revoking the token.

- **Replace the same ID.** Preserve enablement. If enabled, launch the new version on success or the old version after rollback, with retries reset.
- **Uninstall.** Remove managed configuration and enablement but preserve private data. A later reinstall counts as a new installation.

## Recovering from an unexpected failure

An unexpected exit can trigger recovery. A deliberate stop follows the user's latest choice. Neither a failed launch nor a retry changes that choice.

| Failure | What happens next |
|---|---|
| Unresponsive process or unexpected exit | Kill a process that missed the heartbeat deadline. After exit, show Restarting and retry with increasing delays while enabled. Stop after five consecutive crashes without readiness. |
| No readiness within 15 seconds of launch | Stop the plugin and show Launch failed. Allow manual retry. |
| Runtime, permission or entry point missing | Show Launch failed. Fix the cause and restart the plugin or host. Launch diagnostics are in `./Scripts/dev/dev_log.sh devicePlugin`, outside the plugin's own output. |
| Enablement unreadable | Report the error and skip automatic launches for this host run. |
| Connection server unavailable | All plugins show launch failure. Reject enable and restart until the host restarts. |

When diagnosing repeated heartbeat failures, check whether process output is still being read. A full pipe can stall a healthy plugin even when nobody is viewing its logs.
