---
kind: reference
---

# macOS permissions

Denying a permission disables only dependent actions. Recheck on return from System Settings. Rebuilds with a stable team-signed identity usually retain grants. A changed team, certificate class, bundle ID or ad-hoc signature can require authorization again. See [signing and permission resets](../../pitfalls/local-signing-and-permissions.md).

## What requires permission

| Permission | Affected work | If unavailable |
|---|---|---|
| Accessibility | Focused input and browser context, paste, window switching, global controls and simulated input | [Copy instead of pasting](../VoiceInput/text-delivery.md). Keep mappings editable. Skip and report only steps requiring access. Buttons settings identifies affected positions. |
| Microphone | Mac and device microphones, plus the physical speaker on the same USB audio device | Report a privacy error. Switching microphones cannot bypass the denial. |
| Input Monitoring (`ListenEvent`) | Some global key capture paths | Affected shortcuts are unavailable. |
| Screen Recording | Focused-window OCR | Continue dictation without visual context. |

## Screen Recording

For speech plugins the OCR preference defaults on. Cloud OCR requires separate opt-in and Accessibility to locate the target. Revocation preserves the preference. Check permission at each capture. When access is missing, never try another capture method.

The single-window image stays in memory. Only extracted text can go to the authorized recognizer. See [what can be sent](../VoiceInput/scene-routing.md#privacy-boundary).

## Context switches

Turning on a global plugin switch or a cloud switch for focused input or OCR in Voice settings while a permission it needs is missing saves nothing and opens System Settings for the first missing one, Accessibility before Screen Recording. A later grant does not turn the switch on. The user turns it on again. Turning a switch off needs no permission. While a Screen Recording grant still waits for a restart, the screen text switches in Voice settings show off, cannot be changed and say a restart is needed. The saved preference stays as it was.

Per-plugin switches in Voice settings and on the Plugins page follow their global switch and never request permission. Both pages recheck Screen Recording on return from System Settings. The screen text switch preserves its saved value while the check is pending. If a restart is needed, it shows off, stays disabled and explains why.

## Shortcut recorder

- While the Buttons recorder is open, SlashVibe is in front and Accessibility is granted, take keys ahead of other apps' hotkeys and macOS shortcuts. Remove the interception the moment the recorder closes, SlashVibe leaves the front, or the window is minimized or changes Space.
- Never intercept while VoiceOver or secure input is on, and remove the interception the moment VoiceOver comes on during recording. When keys cannot be held back, say why, keep recording the keys that still arrive, and offer Open System Settings when access is missing.
- Let macOS default Accessibility shortcuts (zoom, invert colors, contrast, VoiceOver, the Accessibility Shortcuts panel) through. One that is on in System Settings is not recorded: the recorder says macOS handles it, as it does for volume, brightness and media keys, and does not record the modifiers held for it. One the user switched off reaches SlashVibe and is recorded like any other key.

## Recovery and onboarding

- Screen Recording takes effect on the next launch. A new grant only updates permission status and offers Restart SlashVibe in setup and Settings. Returning from System Settings must never trigger a restart. When the user chooses Restart SlashVibe, preserve unfinished setup and reopen the same bundle after exit.
- If the old process still sees stale access, a read-only check by the same signed executable may confirm the grant. It cannot take screenshots, prompt or start business services. Log a failed check and retry once. If both attempts fail, keep access unverified across pages. After a confirmed grant, keep Restart SlashVibe available to check again. Otherwise direct the user to System Settings and suggest restarting if access is already on. A confirmed denial or revocation clears the restart offer.
- Finish cleanup before native termination to avoid blocking the old process from exiting.
- Accessibility changes take effect without restart. Retry global keyboard capture. Keep onboarding at normal window level during permission dialogs. After the microphone prompt, restore focus once only if the window is still visible, unminimized and unfocused.
- Every in-app path to System Settings for a missing permission shows the permission guide beside that window. A granted permission gets none. The guide leaves when the grant is seen, when the user closes it, when they leave the page, the setup permission page or the Settings chapter, and when they close the window.
- A dismissed dashboard warning returns for a newly missing permission, including one granted and later revoked.
