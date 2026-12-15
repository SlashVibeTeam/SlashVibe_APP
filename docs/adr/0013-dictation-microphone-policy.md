# 0013 Which microphone a dictation captures from

Let the trigger express the user's likely intent by default. Offer an explicit preference when the person speaks into a different microphone.

## Context

Two entries in the old developer picker behaved identically. A fresh install already followed the trigger in practice. Someone pressing a device key is likely speaking into the device. Silently changing microphones after a failed start could capture silence. Headset users need a way to override that assumption.

## Decision

Expose automatic, device-first and Mac-only policies in Voice settings. Keep the choice of a particular Mac input separate. Preserve the behavior of stored preferences during migration. A plugin subscription remains independent of dictation.

[Audio capture](../modules/VoiceInput/audio-capture.md#which-microphone) owns the routing table, failure exceptions and migration. [ADR 0008](0008-source-switching-and-audio-session.md) explains shared subscriptions.

## Consequences

- Positive: the default behavior did not change — automatic is what a fresh install already did — and the UI now says so. A user whose device microphone is broken, or who dictates into a headset on the Mac while pressing the device key, can say so in one place.
- Positive: the two options that behaved the same are one. The Device chapter keeps only what is needed for troubleshooting: the Mac input device and the route diagnostics.
- Negative: under Mac-only, a key on the device records from the Mac; the hint under the setting says so.
- Negative: the stored key `audio.input.selectedDeviceUID` now holds a policy and keeps its old name, because a renamed key would read as missing on every installed Mac.
- Verified by: `DictationMicrophonePolicyTests` (the stored values and the policy table), `AudioInputSettingsStoreTests` (the move of a stored device identifier, a device that is unplugged), `SwitchableAudioInputSourceTests` (the forced route and its override).
