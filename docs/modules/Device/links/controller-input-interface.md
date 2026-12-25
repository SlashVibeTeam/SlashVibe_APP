# Screen input, audio and Mac actions

The Mac talks to the Screen over USB. The Screen handles navigation locally and forwards actions that affect the Mac. The [tutorial](#tutorial-and-diagnostics) takes priority during practice. Key names below are the logical names the Mac receives.

## From input to Mac action

| Default input | Action |
|---|---|
| KEY1 | Tap to start and press again to stop, or hold to speak. Use the [400 ms decision window](../../VoiceInput/voice-session-state.md#states-and-events). The Other row changes the destination. |
| KEY2 | Ignore during Screen recording. While idle, confirm only for focused input or an unconfirmed paste. |
| KEY3 single click | Cancel Screen recording first. While idle, forward cancel unless the detail target is unresolved and no paste is pending. |
| KEY3 double click | Undo once. A second press within 350 ms of the first release cancels the single click. Act on the matching release. A new speech press discards earlier undecided gestures, even before practice or dictation starts recording. |
| KEY4 | Cycle built-in display and enabled [plugin sources](../../Plugins/plugin-link-v1.md). Always reserved for the host. |
| Joystick | Navigate locally. Vertical movement can also scroll the matching Mac conversation after handoff. |

App mappings intercept only customized keys and configured chords. Use the mapping and application from the beginning of a gesture through its release, including when the user edits the mapping mid-press. Mapped gestures use 300 ms for double press and 400 ms for hold. Screen detail protects global speech, confirm and cancel actions. During recording only these actions execute.

Bind each action to the input grant and recording round at key down, including mapped holds and pending clicks. Two clicks with different recipients cannot form a double click. A cancel pressed while dictation is starting belongs to that press even if admission finishes before the click window closes. Deliver a queued confirm, cancel or undo only while the foreground process and recording round still match. An unavailable process identity cannot authorize a keystroke. This check does not distinguish input fields in the same process. A cancellation tied to a Screen recording still reaches that recording.

## Input and navigation via P4

Accept [input and navigation](SV-cdc-display-downlink.md#input-and-navigation) only from the current binding. Silence while a key is held is normal. A new baseline, source switch or lost link interrupts gestures, Screen recording and scrolling. Never synthesize a user release. A delayed reset from an earlier baseline cannot interrupt a new recording.

Any input freezes list reordering for five seconds. Keep the order frozen throughout detail viewing. Page and detail changes mark the displayed detail viewed and stop host scrolling.

After handoff, scroll only the identified chat area in the foreground window. Accessibility must locate it and observe window changes. Never guess coordinates. A tap scrolls a short distance and holding accelerates. Release allows only the remainder of the current motion. If calibration or validation outlasts it, discard the movement. Never replay missed frames. Stop on release, navigation, return, disconnect or selectable options. Options scroll locally until a matching Waiting handoff transfers control. A new applied question revokes the previous takeover even within the same task. Allow local answers immediately and keep the original return identity for a completed jump. Focus loss, window closure, a new handoff or reconnection invalidates the target.

## P4 semantic action reporting interface

Validate each [action](SV-cdc-display-downlink.md#user-actions-and-results) against a unique applied task binding. After recovery, wait for a board sent and applied on this connection. A delayed receipt from before degradation cannot grant control, even when the wire generation and task match. Recheck the current connection, waiting question, options and reply capability before submitting. Tutorial actions must also meet the snapshot floor.

- Opening a session records the previous foreground app. Only a successful takeover gives the host scroll control. For a Claude desktop session, that means an input box of that session has focus. Match a return by task and original operation number. Remember an early return until the jump completes. A stale return must never undo a different handoff. A replacement, a superseding question or a lost connection cancels outstanding jump steps. Drain any already submitted system action before initiating the next jump.
- For blocking question groups, stage answers individually and submit together when the last gap is filled. Keep drafts on failure. Successful answers and previous-question navigation appear in the next snapshot. A stale Other round leaves the question on screen.

For Waiting V2, KEY2 confirms a single choice or toggles multiple choices until Done. Back restores the previous draft. Supported tool approvals offer Allow once or Deny. Plans, read-only approvals and MCP prompts open on Mac. Asynchronous answers can be sent individually. Once the agent acknowledges an answer, a late write failure for that answer cannot reopen a later question for duplicate submission.

KEY3 skips the current question when another question remains unanswered. With no other gap, KEY3 leaves the detail page and keeps the request pending. At the end of a group, Screen returns to the first gap and keeps the other confirmed answers. Right opens the original conversation on Mac. After a handoff, Left returns control to the current Screen question and keeps its selections.

## Screen dictation

Ordinary KEY1 always targets [focused input](../../VoiceInput/text-delivery.md). A displayed session alone cannot redirect speech. Block new capture during an unresolved or failed host handoff to protect the previous app. A later success cannot authorize a press received while the handoff was blocked.

- On a published question's **Other** option, start inline capture. Report start before final UTF-8 bounded text or failure via `0x29`. Stage the text only for the same question, connection and recording round. Reusing an option and round number after reconnect cannot revive an old answer. Never paste it into another app. In Waiting V2, KEY1 starts capture from the focused Other option and a second press stops it.
- Reserve capture ownership before asynchronous work. Reject disabled or busy starts. Match later input to that capture. Disconnection or rebinding may interrupt only the Screen's recording. The overlay can explicitly end or cancel.
- Only a posted paste leaves confirmation pending. Copy alone does not. Clear the flag on confirmation, idle cancel, reset or a new recording. The next completion replaces it.

## Audio

Match V6 UAC2 by USB identity (VID `0x303A`, PID `0x40A2` and SlashVibe product and manufacturer). Never change Mac defaults. Both endpoints share the [microphone permission](../../App/permissions.md).

- **SV Mic** requires native 32 kHz mono and a nonzero frame within two seconds. [Dictation](../../VoiceInput/audio-capture.md) and plugin listeners capture independently. Plugins receive 16 kHz. Send one address-1 `0x2A` cue per actual dictation start and stop with a monotonic round number. No ACK or replay after reconnect. [Cue exceptions](../../VoiceInput/capture-settlement.md#recording-until-the-user-stops-capture-line-component)
- **SV Speaker** plays 32 kHz mono linear16. Follow the [volume owner](../device-settings.md#screen-speaker-volume). Drop and log overflow beyond ten seconds of buffered audio. Release one second after draining so firmware can restore local cues.

## Tutorial and diagnostics

Practice needs input return, permissions, readiness and an acknowledged practice board. The editor must have focus to start. Apply the [same KEY1 timing](../../VoiceInput/voice-session-state.md#states-and-events) while waiting for focus validation. Count only the current take’s displayed draft, a Return received by that editor and a confirmed cancellation requested during recording.

List focus is unavailable, so guide by session name. Judge the route only once a reported detail identifies the task.

Browsing passes with one hold of at least 600 ms or three deflections on one channel. Prefer input events over `SVDBG:UI INPUT` diagnostics. For multiple choice, KEY2 toggles and right submits. Accept any nonempty set from the Screen. Forget mirrored ticks when leaving the detail, changing the question or relaunching.
