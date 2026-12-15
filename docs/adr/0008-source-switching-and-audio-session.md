# 0008 Display Source Switching and Microphone Subscription

Display, device input, and speaker output share one exclusive occupation surface arbitrated by the host; the microphone is a shared subscription service that runs in parallel with official dictation.

## Context

[0007](0007-third-party-integration-sdk.md) established the plugin integration surface, packaging, and process lifecycle. Running multiple resident plugins against one physical device still requires clear arbitration rules for screen, keys, speaker, and microphone—especially because plugins should switch cleanly like monitor inputs while background audio listeners coexist with official dictation.

[PluginLink](../modules/Plugins/plugin-link-v1.md) defines the wire behavior. [Device services](../modules/Plugins/third-party-sdk-architecture.md) defines access and recovery.

## Decision

- Route controls and speaker audio to the plugin whose picture the user sees on the device. The host arbitrates switching and can reclaim the slot for system work. A preview cannot claim input or speaker output.
- Let multiple listeners subscribe independently of that slot. Show who is listening. Dictation retains its own microphone policy.
- Release access on a true disconnect. A replacement connection for the same plugin can continue its session under the protocol's renewal rules.
- Use one active endpoint. A physical device takes priority over simulation. Reclaim services before enabling the next endpoint.
- Keep the SDK thin. Transport, lifecycle and configuration helpers must leave the protocol usable from other languages.

## Consequences

- **Positive**: Background listening works naturally alongside official dictation without preemption conflicts.
- **Positive**: Stopping or crashing a plugin automatically reclaims display and microphone state via connection teardown.
- **Positive**: Plugin preview is non-destructive, and the simulated device exercises the same display and input paths as real hardware.
- **Negative**: Only one plugin can occupy the device screen at a time, and switching currently has only device KEY4 as an entry (no in-app switch button yet).
- **Negative**: While a plugin holds the screen, KEY1–KEY3 and the joystick go exclusively to that plugin.
- **Negative**: `systemMic` accesses the Mac's default input under the host's microphone permission; per-plugin microphone authorization and a one-click stop-all are not yet built.
- **Negative**: Web playback inside a plugin's embedded `page` routes to the Mac's default audio output rather than the device speaker (WebKit has no per-page output device API).

## Alternatives Considered

- **Single active source wrapping screen, input, and audio**: Rejected. Prevents background audio plugins and breaks independent voice lifecycles.
- **Four independent authorizations (screen, input, microphone, speaker)**: Rejected. Forces users to manage four separate concepts instead of one display switch plus shared mic listening.
- **Exclusive microphone session**: Rejected. Preemption silently breaks background listeners, while busy rejection breaks dictation.
- **Shared plugin runtime host (e.g., bundled Electron)**: Rejected. Turns runtime upgrades, signing, and packaging into a host maintenance burden.
- **Device-side multi-slot plugin switching**: Rejected. The device only renders the host's streaming channel; keeping switching in the host avoids firmware slot state.
- **Switch macOS default output to the device speaker while a plugin is on screen**: Rejected. Hijacks audio for all other macOS apps.

## Related

- Depends on: [[adr/0007-third-party-integration-sdk]]
- Depends on: [[adr/0001-macos-app-as-business-source]]
- Related: [[modules/Device/overview]]
- Related: [[modules/Plugins/third-party-sdk-architecture]]
- Related: [[modules/Plugins/plugin-link-v1]]
