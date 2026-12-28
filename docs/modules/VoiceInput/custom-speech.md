# Recognition through a plugin

Both builds default to SlashVibe Cloud, which requires sign-in. Settings › Voice also offers enabled [recognition plugins](custom-speech-guide.md) without a SlashVibe account. Each dictation or retry chooses its recognizer once. Changes to the selection, language and sample rate apply to the next attempt. Disabling, uninstalling or replacing the selected plugin stops further writes. Enabling it again applies only to new attempts. Preserve recoverable audio when recognition fails.

## Choosing a recognizer

A recognition plugin runs on demand, without a device page, live preview or restart action. Settings and Plugins edit the same configuration. The app supplies local capabilities and does not contact SlashVibe Cloud to polish a plugin result. The adapter may implement its own processing and use permitted [recognition context](scene-routing.md#privacy-boundary). Cloud scene polish and second pass are unavailable here.

### Configuration and API key

A recognition plugin declares `apiKey` as a secret. The adapter receives it only through `SLASHVIBE_API_KEY` under the [configuration contract](../Plugins/speech-adapter-protocol-v1.md#5-key-and-configuration).

- It is stored together with the plugin's other config in the plugin managed config `~/.slashvibe/plugin-configs/<id>.json` (directory 0700, file 0600); plugin management and the settings page read and write the same copy.
- Leading and trailing whitespace is trimmed before saving, and a Key containing invisible or non-ASCII characters is rejected (`SpeechAPIKeyFormat`, e.g. the `ß` typed by accidentally pressing Option+S in a masked input box).
- When the managed file cannot be read, the form marks the read failure, `CUSTOM_ASR_KEY_UNREADABLE` is reported when the session opens, and **it is not treated as an empty Key and used anyway**.
- Keychain entries under the account `speech.custom.*.apiKey` are not read by the App and not actively deleted; `Scripts/dev/reset_first_launch.sh` clears them.

### Older preferences

- A `speechEngineID` value that does not name a plugin (removed platform protocols, empty strings) decodes to the cloud engine.
- The `customSpeechConfigs` and `customSpeechSegmentedUpload` keys are ignored on decoding.

## From recording to a transcript

Start recording without waiting for the adapter's readiness. Buffer audio in order and keep writes off the capture path. Fail a backlog over ten seconds. An early exit must never terminate the host. Join segments under the [adapter protocol](../Plugins/speech-adapter-protocol-v1.md) before delivery so the normal segment separator does not introduce spaces into Chinese.

Recheck dictionary and screen consent at delivery. An added grant waits for the next attempt. Omit queued optional data if the recognizer selection changed or the source lost consent. The plugin output panel can show adapter details. System diagnostics omit its command line, stderr and free-form errors.

### Pause hint

Send buffered audio before a pause hint. Require observed speech, at least four seconds of context and 700 ms of silence. Shorter hesitations must not cut a sentence. Never split continuous speech to enforce a segment duration.

## Failures and error codes

The app never retries automatically. An adapter may retry before reporting a fatal failure. If it fails while the user is speaking, keep the full recording and report the failure after release. [Manual retry](dictation-records.md#manual-retry) uses the current recognizer.

The adapter has 120 seconds to return `done`. The app allows another ten seconds for wrap-up. See [adapter errors](../Plugins/speech-adapter-protocol-v1.md#4-errors) for individual codes. The host also handles these cases.

| Situation | Error code | What the user sees (`Voice.xcstrings`) |
|------|--------|----------|
| Exit without replying `done`, output is not JSON, no `done` within the protocol's deadline, write backlog, `failed` or an unknown `code` | `CUSTOM_ASR_COMMAND_FAILED` | "Recognition plugin failed" (+ "Recording saved" when saved) |
| Recognition result is empty | None | Reuse "No speech detected" |
