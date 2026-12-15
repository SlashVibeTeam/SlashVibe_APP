# Device settings

The Mac is the only production settings surface. Missing capabilities disable only the affected control. A connected Screen alone cannot prove the controller works.

## TX battery and connection status

A ready Screen and a **fresh, valid TX battery sample on the current binding** prove communication through the controller, receiver and Screen. Dashboard, status menu and onboarding use this rule. Simulated devices bypass it on Dashboard and onboarding.

| Evidence | Dashboard |
|---|---|
| Screen offline | Device not connected |
| Maintenance in progress | Checking device |
| Screen online without valid proof | Check control area |
| Valid proof | Show the current battery reading |

Read on connection and Settings entry when supported. While unavailable the visible indicator retries every five seconds. A newer notification wins over a pending read. Samples expire at 15 seconds including reported age and transit time. Expiry, disconnect or rebinding clears percentage and charging state. Never infer full or low voltage.

## Screen configuration sync and board LED

The Mac stores list order and desired brightness (20–100%). Developer mode exposes full settings, audio input, board LED, battery details, [pairing and calibration](device-initialization.md). Screen V6 cannot replay device onboarding.

Screen sync requires both `settings.screen.read` and `settings.screen.apply`. Save only changed fields against the last confirmed revision. Success requires the returned snapshot. The Screen supports eight joystick transforms, brightness, sound effects, startup sound and preset. Write PS5 as 0 and Mac as 1. Also accept 2 as PS5 on read and reject unknown codes.

| Situation | What survives |
|---|---|
| Draft conflicts with the Screen revision | Refresh device truth and keep the user's draft. |
| Timeout, disconnect, busy, apply or persistence failure leaves the outcome unknown | Keep the draft. Read back before further changes. Reconnect adopts the device value without replaying an uncertain write. |
| Brightness changes while offline, saving or editing a draft | Remember the desired value and deliver after reconciliation. Retry a revision conflict once unless a previous write is uncertain. |
| Board LED | Read only while visible and ready. Never show an optimistic toggle. Clear stale state and report failures. |

## Screen speaker volume

The slider converts 0–100% to linear gain using squared position × 10000. With [unified volume](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md#device-speaker-volume), the Screen applies gain to cues, startup and streams. Leave an unset device at its own default (10000) until the first adjustment. Legacy firmware and simulation use Mac gain.

Serialize volume with other settings and queue only the latest target. Write only `speaker_volume_bps` against the current revision. Adopt the device snapshot on success or conflict. Retry a busy or timed-out write once, then return to the confirmed value.
