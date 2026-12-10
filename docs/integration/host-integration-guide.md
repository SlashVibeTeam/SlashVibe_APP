# Connect to SlashVibe Screen without the SlashVibe app

SlashVibe Screen is a standard USB device. Any system that can access USB devices can drive it using the protocol described here. Everything in this guide runs locally over USB, with no network or account.

This guide gives the order of steps and links to the byte-level reference for each one. A runnable Python example is in [`Examples/host-minimal/`](../../Examples/host-minimal/).

Only one program can own the device at a time. Quit the SlashVibe app before connecting your own.

## References

| Topic | Where |
| --- | --- |
| Byte-level protocol: HDLC, addresses 1, 2 and 5, Vendor JPEG, UAC2, wire examples | [Screen cross-device protocol](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md) |
| How the SlashVibe app uses the CDC link: handshake, retries, snapshots, input | [CDC display downlink](../modules/Device/links/SV-cdc-display-downlink.md) |
| Keys, joystick and audio from the app's side | [Screen input, audio and host app feedback](../modules/Device/links/controller-input-interface.md) |
| Shared test vectors for checking your codec | [`Tests/Fixtures/DeviceProtocols/`](../../Tests/Fixtures/DeviceProtocols/) and [wire protocols](../modules/Device/wire-protocols.md) |

## 1. Find the device

Look for USB VID:PID `303A:40A2`. The normal firmware's product name is `SlashVibe V1`. One device exposes three things you may use:

- a CDC serial port, for control, the device session and input;
- a Vendor bulk interface (interface 5, endpoint `0x04`), for full-screen JPEG;
- UAC2 audio (interfaces 2–4), a microphone and a speaker.

If several devices are attached, pair the CDC port, Vendor interface and audio device that belong to the same physical USB device. Open the CDC port and raise DTR and RTS. [Transport topology](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md#transport-topology) · [Port discovery](../modules/Device/links/SV-cdc-display-downlink.md#port-discovery-and-opening)

Every message on the CDC port is an HDLC frame with an address. Implement framing first and check it against the shared vectors. [USB CDC and HDLC](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md#usb-cdc-and-hdlc)

## 2. Say hello

Send `sys.protocol.hello` as CTL1 JSON on address 2. The firmware may not be ready right after the port appears, so resend the same request every 500 ms until it replies. Check `mode` in the reply: normal firmware reports `application`. [Address 2 CTL1](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md#address-2-ctl1) · [Handshake](../modules/Device/links/SV-cdc-display-downlink.md#handshake-and-display-mode-recovery)

## 3. Bind a session and pick a display mode

Send `0x01` with a random nonzero session ID on address 1. The device answers `0x02` with the same ID and its task capacity. [Address 1 device messages](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md#address-1-device-messages)

Then choose one way to draw, with CTL1 `display.mode.set`:

- **`agent_monitor`:** the device draws task cards. Send a task snapshot as `0x18` fragments, and wait for `0x7E` (committed) or `0x7F` (rejected). [Task snapshots](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md#task-snapshots) · [Snapshot downlink](../modules/Device/links/SV-cdc-display-downlink.md#snapshot-downlink-and-acknowledgement)
- **`streaming`:** you draw the whole screen. Send one Baseline JPEG at a time to the Vendor interface. Closing the CDC port does not leave streaming mode, so switch back to `agent_monitor` when you are done. [Vendor JPEG](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md#vendor-jpeg)

## 4. Read keys and the joystick

The device sends `0x19` on address 1 with the state of KEY1–KEY4 and the joystick (center, left, right, up or down). The first report after binding is a baseline. Reports come only when something changes, and there is no acknowledgment. [Input reports](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md#address-1-device-messages) · [Input and navigation](../modules/Device/links/SV-cdc-display-downlink.md#input-and-navigation)

## 5. Use the microphone and speaker

Audio is standard USB Audio Class 2. Use your system's audio API: no private protocol is needed. The microphone is mono S16LE at 32 kHz. The speaker is mono S16LE at 48 kHz by default, with 44.1 kHz selectable. [UAC2](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md#uac2)

The device's own speaker volume is a CTL1 setting. [Device speaker volume](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md#device-speaker-volume)

## Revision history

- 2026-12-10: first version.
