# Which device contract changes?

A key press can cross two boundaries. The Screen reports it over USB to a helper. The helper sends the resulting event to the Mac app. A change to the local event alone need not change what firmware sends.

## Choose the boundary

| Participants | Agreement |
|---|---|
| Screen and device helper | [USB framing, connection and board transactions](links/SV-cdc-display-downlink.md) and [input semantics](links/controller-input-interface.md) |
| Device helper and host | [Local IPC frames and capability negotiation](runtime/device-runtime-ipc-v1.md) |
| Mac and devices during maintenance | [Installation and recovery](device-firmware-update.md), [settings](device-settings.md) and [initialization](device-initialization.md) |
| Mac and a device plugin | [PluginLink](../Plugins/plugin-link-v1.md) |

The host encodes snapshots and tracks pending and confirmed content. Only the [device helper](overview.md#device-bridge) owns serial I/O. Shared codecs describe values. Keep helpers internal unless both sides need the operation. Never put local paths, command lines or credentials in normal Screen payloads. [ADR 0010](../../adr/0010-host-device-contract-separation.md) explains why these responsibilities are separate.

## Wire format and shared test vectors

- **Protocol ownership.** This module implements `usb-pw-hdlc-v1` on Mac. [SlashVibe Screen main](https://github.com/SlashVibeTeam/SlashVibe_Screen/tree/main) owns the firmware side. See the [Screen V6 cross-device protocol](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md) for task snapshots, speaker volume, firmware admission and rollback, and UAC2.
- **Lockstep changes.** Any wire format change lands on both ends together and updates the shared vector files registered in [Tests/Fixtures/DeviceProtocols](../../../Tests/Fixtures/DeviceProtocols/README.md) (`usb-pw-hdlc-v1-vectors.json`, `usb-pw-hdlc-v1-screen-v6-vectors.json`, `host-display-state-v1-vectors.json`, `waiting-protocol.json`). Both the Mac Swift contract tests and the Screen SDK's `tools/verify_sdk.sh` host suite pass before merge. Host policies above the wire (send timing, retries, deduplication, arbitration) live in the owning documents under `docs/modules/Device/`.

## Local screen debugging

`slashvibe-device-bridge` injects input or reads diagnostics through the device subprocess's `screen-debug.sock`, reusing the app-owned CDC connection (for version, health, and shipping commands, see [Device firmware update](device-firmware-update.md#shipping-mode-and-device-inspection)):

```sh
slashvibe-device-bridge debug screen input switchBoardNext
slashvibe-device-bridge debug screen inspect
```

While an OTA maintenance session holds CDC, the runtime rejects debug input. `screen-debug.sock` checks caller UID, enforces `0700` directory mode and `0600` socket/lock permissions, and caps requests at 4 KiB with bounded read and write timeouts.

## Related

- Related: [[adr/0010-host-device-contract-separation]]
- Related: [[modules/Device/overview]]
