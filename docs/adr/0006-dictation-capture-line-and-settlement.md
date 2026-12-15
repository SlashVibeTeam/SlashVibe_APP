# 0006 Dictation Capture Line and Settlement Semantics

Separate recording from online recognition so the user's ability to stop speaking and recover captured audio does not depend on network timing.

## Context

Binding physical microphone capture to the network session state machine caused three user-facing failures:

- Releasing the push-to-talk trigger before handshake completion left the microphone open until the capabilities fetch, WebSocket handshake, and upstream ASR connection all finished.
- Capabilities HTTP and TCP connect waits had no explicit timeout beyond `URLSession`'s ~60-second default.
- Connection-layer errors immediately aborted an in-progress recording.

## Decision

Let the capture lifecycle follow user input and bounded safety stops. Preserve audio locally during network disruption. A known preflight failure can prevent capture. A failure discovered over the network must allow speech in progress to finish.

Defer the final result to [settlement](../modules/VoiceInput/capture-settlement.md). The user chooses when to retry a saved recording. Partial recognition cannot substitute for a complete sentence.

## Consequences

- **Positive**: Releasing the trigger stops the microphone immediately regardless of handshake or network latency.
- **Positive**: A network failure alone does not discard recorded speech. Recovery requires a successful local save.
- **Negative**: Network interruptions remain silent during recording and surface only at settlement.
- **Negative**: Failed sessions require manual retry from dictation records rather than automatic retry or session resume.

## Alternatives Considered

- **Patch only the state-machine guard**: Rejected. Leaves capture decoupling as a convention rather than a structural invariant.
- **Add a short client-side recognition timeout (e.g., 10 seconds)**: Rejected. A client abort cuts off slow but healthy sessions that the server would otherwise degrade and deliver.
- **Retry automatically in the background and paste the result**: Rejected. Focus may have moved to another input field, making delayed paste unsafe.
- **Abort the connection as soon as the microphone stops**: Rejected. Discards speech that was already captured while the session was establishing.
- **Implement disconnect resume now**: Rejected. The WebSocket protocol does not support resuming a session yet.

## Related

- Authority: [[modules/VoiceInput/capture-settlement]]
- Related: [[modules/VoiceInput/voice-session-state]]
- Related: [[modules/VoiceInput/audio-capture]]
- Depends on: [[adr/0001-macos-app-as-business-source]]
