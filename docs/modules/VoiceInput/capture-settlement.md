# When does dictation stop and what can be recovered?

Network trouble must not cut a speaker off or paste half a sentence. [ADR 0006](../../adr/0006-dictation-capture-line-and-settlement.md) explains the separation. The [state matrix](voice-session-state.md) covers individual transitions and failure messages.

Capture follows the user. The client duration limit and server-confirmed sustained silence are the two automatic stops during normal capture. A broken capture source can still fail immediately. Preserve audio locally through recognition failure and leave [retry](dictation-records.md#manual-retry) to the user.

## Recording until the user stops (capture line component)

The capture line owns the audio from microphone start to the stop request, even if the network never connects. Prepare the route again before the single start retry. If the user releases while permission or startup is pending, stop as soon as capture opens. A cancelled start that opens late must release the microphone before the next recording uses it.

Once the app receives an ordinary dictation gesture, microphone start, the hold decision and stop must progress even when the UI cannot refresh. Platform delivery of a hotkey and the permission prompt can still depend on macOS. Tutorial admission and the Screen’s Other row must validate their destination before opening a microphone.

Read the microphone once. For attempts that keep audio, pass each chunk to the local recorder before queuing it for recognition. Start reading before the handshake. A slow upload must leave local recording free to continue. The upload can hold up to 4 MiB of PCM including the current write, with up to 4,096 queued chunks. Exceeding either limit or failing a write makes the transcript incomplete. Continue recording locally and report the interruption at settlement.

Only a recording that actually opened the Screen microphone sends the device's start and stop cues. Signal stop before showing the result. Fallback microphones and starts cancelled before opening send neither. Queue both cues in order without waiting for the UI or device writes. A new connection must never replay old cues.

### Tutorial practice

If the user stops before the handshake completes, tutorial practice delays microphone stop. Stopping immediately used to lose almost every one- or two-second practice take. Ordinary dictation stops promptly. A failed handshake ends this wait. Practice delivers a preview to the tutorial without writing the clipboard or a recording file.

## Settlement rules

| Event | While speaking | After stop |
|---|---|---|
| User stops or duration cap reached | Stop capture promptly, even during handshake, except in [tutorial practice](#tutorial-practice) | Drain buffered speech, then finalize. Never finalize ahead of audio. |
| `WS_NO_SPEECH` | Stop and settle immediately | Report no speech |
| Server `closed` | Mark recognition interrupted. Continue recording silently until stop. | A close while audio is still draining is an interruption. Once finalize is requested, decide whether to deliver. |
| Fatal recognition error or broken stream | Remember the failure. Keep recording without interrupting the user. | Settle immediately. Do not send a final request over a dead connection. |

On interruption, drain the local recording through the last captured chunk without waiting for a stalled upload. A premature `closed` also preserves any confirmed text. Exclude provisional previews. Paste nothing. Report a saved recording only after history confirms a playable file. Cancellation, very short input, empty input and Screen answers have [distinct record outcomes](dictation-records.md#five-states).

Keep the take reserved through recognition, delivery and microphone cleanup. Once those finish, accept the next press even if the previous result is still waiting to appear. History and usage can persist independently of the UI. A late save may update history but cannot replace the new take’s status.

### Which text can be delivered?

For a normal close, apply these checks in order.

1. Discard takes shorter than 500 ms without a prompt. Measure capture start to stop intent, falling back to elapsed session time only if the capture duration is missing.
2. Require a letter or digit in the **original** transcript. Treat punctuation or noise symbols alone as empty, offer a microphone hint and keep available audio for playback.
3. [Deliver](text-delivery.md) the final transcript. Cloud cleanup is part of recognition. The Screen's Other row receives the original directly without a paste.

## Failure classification

- **Class A, immediate.** Check local cloud credentials when needed, confirmed offline status and microphone access before capture. Unknown network status passes. A missing capture stream, failed start after retry or unexpected loss of the audio pump also fails immediately.
- **Class B, deferred during speech.** Capability lookup, transport, handshake, remote authentication and recognition failures become visible at settlement. Rejected credentials remain a server failure. Silence is handled separately above.

### Timeout budget

Keep [server limits](speech-websocket-protocol.md) distinct from client deadlines. Cloud recognition has no separate polish budget. A client deadline aborts the attempt.

| Boundary | Consequence |
|---|---|
| Capabilities cache miss (3 s), connect (2.5 s) or readiness (cloud handshake limit, plugin 10 s) | Defer the failure while the user speaks. |
| Capture reaches `maxSession − finalizeSettle` | Begin normal wrap-up before the server limit. |
| Sending finalize exceeds 5 s | Treat as connection failure. The socket can otherwise wait indefinitely. |
| Finalizing exceeds `finalizeSettle + polish + 5 s` | Include draining, sending and waiting. Report connection failure before finalize delivery and recognition timeout afterwards. Use 8 s and 12 s until capabilities arrive. [Plugin budget](custom-speech.md#failures-and-error-codes) |
| Two consecutive one-second offline checks during finalization | Report offline early. A healthy local path cannot exclude an upstream outage, so keep the deadlines. |

Cloud capabilities are cached for 15 minutes. When the server rejects a session start with `WS_REFRESH_CAPABILITIES` or `WS_CONFIG_INVALID`, drop the cache so the next dictation or retry reads them again. Do not reconnect on the user's behalf.

## Related

- [Microphone choice](audio-capture.md) and [text delivery](text-delivery.md)
- [Cloud protocol](speech-websocket-protocol.md) and [plugin failures](custom-speech.md#failures-and-error-codes)
