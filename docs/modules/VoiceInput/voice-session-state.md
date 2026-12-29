# Voice session transitions

The same stop can arrive before microphone permission, during connection or after speech has streamed. It must be honored once. [Settlement](capture-settlement.md) defines deadlines, automatic stops and the tutorial exception.

## States and events

The overlay checkmark finishes capture and the cross cancels it. During Screen recording KEY2 does nothing and KEY3 cancels. See [idle controls](../Device/links/controller-input-interface.md#from-input-to-mac-action).

Right Command and the global recording shortcut each request a toggle. When idle, the first press starts recording. Only the shortcut that started a recording can toggle it off. A press during finalization has no effect and never opens the microphone later. After cancellation, automatic stop or finalization, the next eligible press starts a new recording.

Only Screen KEY1 latches. A release inside the 400 ms decision window is a tap and leaves capture running until the next press. A hold or Mac press-to-talk ends on release. If the Screen release is lost, pressing again can end the recording.

Measure a Screen gesture from its original press. Key mapping and destination checks cannot restart the decision window. A short tap can still start recording after validation. A hold released before admission expires without opening the microphone.

## Transition matrix

| State | Input | Result |
|---|---|---|
| Idle | Press | Prepare. Start the Screen decision window if applicable. Ignore other events. |
| Preparing | Preflight and capture pass, capabilities arrive | Connect unless already finalizing. A capability failure while speaking stays deferred. |
| Connecting | Handshake succeeds | Record and stream. If stopped early, drain directly while finalizing. A missing stream fails immediately. |
| Preparing or connecting | Stop | Enter finalizing and finish the handshake in the background. Tutorial practice can briefly enter recording first. |
| Recording | Stop or duration limit | Finalize, or settle any previously recorded failure directly. |
| Recording | Nonfatal warning | Continue. Only audio idle shows a hint. |
| Recording | Cloud preview | Replace the overlay text. Clear it on stop or cancellation. Exclude it from history, delivery and retry. |
| Recording or finalizing | Final text or polish | Append final segments with spaces. The latest polish replaces the earlier one. Neither completes the session. |
| Finalizing | Server closes normally | Decide delivery and return to idle. Fatal errors and an unexpected stream end fail immediately. Ignore repeated stop, press, release, latch and duration events. |
| Failed | New press | Begin again immediately. Cancel or timeout returns to idle. Release and stop have no effect. |

Cancel at any active stage, including finalization, discards the take and emits one cancellation. Device interruption during preparation, connection or recording is a device failure. See [what a close during recording means](capture-settlement.md#settlement-rules).

### What every transition must preserve

- Bind each press and its early commands to one attempt. A tap released during admission must reach that attempt before a second press can stop it. Starting the same attempt twice cannot count as a second key press. A late release cannot stop another owner. For ordinary Screen input and practice, recheck the device grant and apply any queued cancellation before starting. An accepted Other answer already owns its recording.
- A rejected press has no completion. Dismissing a reserved take in the same host input turn or losing its grant before startup cancels it once without opening the microphone. Closing the input gate cancels an active take even before its first overlay update. Leave an already finalizing take to settle.
- Starting, cancelling or failing invalidates earlier work. Recheck the session and permitted state after each suspension. Release capture, recognition, pending timers, context collection and the saved focus target on teardown.
- Finalization starts its own deadline immediately. Drain audio before sending finalize. No single blocked send may defeat the deadline.
- Each accepted attempt completes exactly once. Release the reservation before notifying the owner, then deliver the completion to the UI. The next take can start while the UI is busy. Leaving practice waits for its completion callback before returning to ordinary dictation. Cancelling a failure notice cannot complete a take again.

## Choosing the failure message

Report the first supported cause below.

1. Microphone access denied — ask for permission.
2. No local Cloud login — offer sign-in or a recognition plugin before capture. Rejected credentials, or a session [the backend has ended](../Auth/backend-auth.md#when-sign-in-expires) — request sign-in again.
   Recognition language not offered by the provider that would take the session — fail before connecting and ask the user to change the language in Settings. Never pick another language for them. Keep speech already captured for [manual retry](dictation-records.md#manual-retry).
3. `QUOTA_EXHAUSTED` — explain the limit and [refresh the account summary](../Account/account-api.md#speech-quota-gate), including during the tutorial.
4. Recognition plugin failure — use the [plugin-specific explanation](custom-speech.md#failures-and-error-codes).
5. Device interruption or unexpected audio loss — report disconnection.
6. Confirmed offline — report network unavailability. A dropped connection, DNS error or timeout alone cannot establish this.
7. `WS_NO_SPEECH` — report no speech. An empty take cannot override another failure.
8. Otherwise report whether the recording was saved or recognition failed.

[Normal completion](capture-settlement.md#settlement-rules) and [copy failure](text-delivery.md) have separate outcomes.

### Confirming that recovery is possible (failure retrieval seam)

Settle [history](dictation-records.md) before promising recovery. Verify that the record contains playable audio and the file still exists. Tutorial practice and inline Screen answers bypass history.
