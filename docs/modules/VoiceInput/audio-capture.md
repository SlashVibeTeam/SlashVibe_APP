# Audio capture

Dictation selects one microphone per recording. [Plugin subscriptions](../Plugins/plugin-link-v1.md#audio-channel) are independent and use the device or system default at 16 kHz.

## Which microphone

Choose once at capture start using Settings › Voice › Input source. [ADR 0013](../../adr/0013-dictation-microphone-policy.md) explains why the trigger matters.

| Policy | Screen KEY1 | Mac trigger |
|---|---|---|
| Automatic (default) | Device | Mac |
| Device microphone first | Device | Device if present, otherwise Mac |
| Mac microphone only | Mac | Mac |

- A required device route from KEY1 fails if capture cannot start. A Mac trigger using device-first can fall back to the Mac with a notice. An absent device needs no notice. **Permission denial never permits fallback.**
- The Mac route uses the input selected in developer mode, or the system default if none was selected. A selected but missing input fails the start.
- Preserve existing choices under `audio.input.selectedDeviceUID`. Missing and legacy “macOS default” mean automatic. Legacy “automatic” and “SlashVibe USB microphone” mean device-first. Move a stored device identifier to `audio.input.macDeviceUID` on first read.

Diagnostics show the actual route and any fallback reason.

## Capture chain

Follow the Mac default without rebinding it. Bind a specific input only when needed. The device must supply 32 kHz mono. Capture at the native rate, then convert in order to signed 16-bit little-endian mono. Keep conversion and waveform updates off the live capture path. See [macOS audio pitfalls](../../pitfalls/mac-audio-capture.md).

Stop the source and drain the final converted blocks before ending the recording stream. A full PCM queue interrupts capture explicitly. A slow waveform display can skip samples independently.

### Sample rate

The declared session rate must match the converted audio. If the stored rate is unsupported, the request can declare the first supported rate while capture still converts at the stored rate. Check both when a recording produces no recognition.

Once the microphone opens, follow [the recording through a stop or interruption](capture-settlement.md).
