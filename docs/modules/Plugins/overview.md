# Plugins

A user installs a plugin once. What happens next depends on its kind. A device plugin can run in the background while another plugin shows a picture. A recognition plugin waits for a dictation.

## Responsibilities

| Kind | What enabling it does | Where the work happens |
|---|---|---|
| Device | Starts a supervised process with the host | A sidebar page, the Screen, controls, speaker or a microphone subscription |
| Speech recognition | Makes a recognizer available in Voice settings | A separate adapter runs for the selected dictation or retry |

Official and third-party plugins follow the same [package rules](plugin-package-v1.md). Install, upgrade and remove them separately from the Mac app. The user supplies any required runtime.

## Core Contract

Follow the plugin from installation to its first use. A device plugin can be enabled before its process starts, and running before it controls any hardware.

### Plugin management page

New installs start enabled. The host saves configuration changes immediately. The plugin decides when to reload them. Replacing a plugin with the same ID preserves settings and enablement. Uninstalling removes the installation and managed settings but preserves private data.

For a device plugin, distinguish the enabled switch, the running process and the currently connected client. Disabling can update the switch before the process exits. The [process lifecycle](plugin-process-lifecycle.md) explains when it is safe to restart or replace the plugin.

In the detail only the open tab's content scrolls; the header, Screen preview and tab bar stay in place. The Output tab shows this run's [output buffer](../../../sdk/docs/process.md#23-standard-streams) in a log box that opens on the newest line and stays there unless the user scrolls back. “View full log” opens the same buffer in a larger dialog.

While the page is visible it samples CPU and resident memory every two seconds. [CPU measurement](../../pitfalls/proc-pid-rusage-mach-tick-units.md) needs a baseline. Missing measurements and absent processes display “—”.

### When a device plugin is ready

The Screen has one holder. Its picture, controls and speaker move together. KEY4 stays with the host. A read-only preview can show another plugin without handing it control.

Microphones have independent listeners. For example, switching from a plugin's picture back to the built-in dashboard can leave the plugin listening alongside dictation. The Plugins page identifies subscribers and sources. See [device access and disconnection](third-party-sdk-architecture.md).

### When a recognizer is selected

A speech plugin has no device slot, resident process or restart action. Follow [recognition through a plugin](../VoiceInput/custom-speech.md) from recording to the returned transcript.

## Building or changing a plugin

- **Authors** can start with the [SDK and templates](../../../sdk/README.md) or [recognition examples](../VoiceInput/custom-speech-guide.md). Use the [SDK guide for agents](../../../sdk/AGENTS.md) when changing the libraries. Package a source directory with `Scripts/build/package_plugin.sh`.
- **Host maintainers** use [PluginLink](plugin-link-v1.md) for a resident device plugin and the [adapter protocol](speech-adapter-protocol-v1.md) for a recognizer. Keep SDK examples and tests consistent with these contracts.
