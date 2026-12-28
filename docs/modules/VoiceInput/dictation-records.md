# Dictation records

Records are local history on this Mac. The latest 100 entries survive in Release and 1,000 in Debug. A manual retry sends the selected recording to the currently configured recognizer. History is never uploaded as a collection.

## Which attempts enter history?

Skip history for cancelled attempts, tutorial practice, Screen answers and failures with no recording. A too-short take keeps its entry but discards audio. An audio write failure invalidates only that file. Log persistence failures and let recognition continue.

## Five states

| What the user sees | What survives | Available actions |
|---|---|---|
| Too short | An entry with no text or audio | Review why the attempt was discarded |
| Failed | Audio without text | Play and retry |
| Empty | A header alone, confirmed silence or no usable text | Play if audio exists and check the microphone. No retry. |
| Interrupted | Full recording and any partial text. Nothing is pasted. | Play and retry |
| Transcribed | Text and audio, including the original if polish failed | Reuse, copy or play |

[Settlement](capture-settlement.md#settlement-rules) determines the outcome. Search or filter by source, status and date. Only non-transcribed cards need status badges. Playback requires more than a WAV header. Deleting a playing record stops playback.

## Manual retry

Only playable failed or interrupted takes can retry. Replay at the recorded rate with the current settings and [dictionary](dictionary.md). Bound the attempt by `maxSession + finalizeSettle`. Never target another app or paste automatically.

- Success updates the same record, replacing partial text, session ID and second-pass result. Clear interruption and retain the original date, [source](dictation-source-context.md) and audio. Confirm copying only if the clipboard accepts the text. A rejected copy leaves the successful transcript available and reports the copy failure.
- Failure increments the attempt count. Keep status, session ID and previous result intact and offer another try later.
- Check the recognition language first, as [live dictation does](voice-session-state.md#choosing-the-failure-message). If it is not offered, open no session, count a failed attempt and ask the user to choose another language in Settings.

## Retention and storage compatibility

At launch and when the user changes retention, remove recordings strictly older than the selected number of 24-hour days. Zero keeps all records. If cleanup stops partway through, show the rows that survived.

Export the recording selected before the save panel opened. Check that it still exists after confirmation. Reject the original file as a destination, including aliases to that file. A failed export leaves the previous destination intact.

Interpret existing records in order. Non-interrupted text wins, then absent audio (too short), then no speech (`no_speech=1`) or a header alone (`audio_bytes` ≤ 44), then interruption (`interrupted=1`), and finally retryable failure. A missing byte count in older data cannot establish that a file is empty.

- Keep local rows in `dictation_records` and mono s16le WAV files in `~/Library/Application Support/SlashVibe/DictationRecords/dictation-<uuid>.wav`. Use the recording rate. Prefer measured audio duration, then capture duration, then elapsed settlement time.
- Clearing history removes only audio owned by the deleted rows. Protect a recording still waiting to enter history. On append remove overflow rows before their audio. The next append reconciles differing build limits. Preserve legacy `variant` values across retries. New rows leave it unset. Schema v7 introduced `interrupted`. See [migration rules](../App/usage-stats-system.md#migration-framework).
- The server supplies `server_session_id` at open for tracing. Never synthesize one. Keep `second_pass` from the final response when present.
