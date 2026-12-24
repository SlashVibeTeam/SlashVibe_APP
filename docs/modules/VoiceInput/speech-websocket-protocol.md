# Cloud speech WebSocket protocol

The cloud service accepts a single recording per connection. [Recognition plugins](../Plugins/speech-adapter-protocol-v1.md) have an independent protocol.

## Full sequence

1. Read `GET /app/v1/speech/capabilities` with [backend authentication](../Auth/backend-auth.md). The response contains `asrProviders` and `timeouts`. Each service lists its routes, languages, sample rates, session duration and hot-word limits. Treat `name` and `models` as opaque service and route identifiers. Only the server selects the underlying recognizer. Missing capabilities, empty provider lists and unusable language lists leave recognition unavailable.
2. Connect to `/app/v1/speech/ws` with a Bearer access token in the upgrade request. The WebSocket transport negotiates `permessage-deflate`. Send `session.start` as the first message.
3. Wait for `opened`. Keep its `sessionId` for diagnostics. Drain buffered audio and continue streaming mono signed 16-bit little-endian PCM at the selected rate (currently 16 kHz). Leave compression to the transport.
4. During capture, `speechStarted` indicates voice activity. Each `partial` carries the full current text. Replace the visible preview, allowing revisions and skipped updates. No preview is guaranteed.
5. Stop capture, drain audio, then send `{"type":"session.finalize"}`. A `final` carries the only confirmed transcript. A successful session sends at most one, followed by `utteranceEnded` and `closed`. An empty session can omit `final`. Follow [settlement rules](capture-settlement.md) for interruption or early close.

## Client upstream

### `session.start`

```json
{
  "type": "session.start",
  "model": "<route from capabilities>",
  "language": "zh",
  "sampleRate": 16000,
  "smartCleanup": true,
  "hotWords": ["SlashVibe"]
}
```

The default cloud language follows the primary subtag of the first macOS preferred language, independently of the app interface language. Fall back to `en` only when the selected provider lacks that system language. Reject an unsupported manual selection locally. Keep manual choices across launches and use the same rules for [retry](dictation-records.md).

| Choice | Recognition | Dictionary |
|---|---|---|
| Chinese or English | Shared real-time Chinese and English recognition. The selection cannot force monolingual output. | [Apply provider limits](dictionary.md) |
| Another supported language | Request that language. Results can wait for a sentence boundary. | Apply provider limits |
| Automatic | Omit `language`. The server enables language detection. | Empty list |

`smartCleanup` requests removal of fillers and repetitions during recognition. [Cloud recognition](language-support.md) currently supports this feature for Chinese and English. Punctuation and number formatting remain enabled. The cloud connection carries no separate polish, scene or term extraction request.

Only send optional `asrContext` text in `session.start` when the provider accepts the resolved language, advertises its primary BCP 47 subtag in `contextLanguages` and returns a positive `maxContextChars`. Real-time preview and context eligibility are independent. Limit text to the smaller of that value and 240 Unicode scalars. Automatic detection, missing capabilities or unavailable [window text](scene-routing.md#cloud-window-text) omit the field. Hot words and cleanup remain independent. A second configuration frame can terminate the session.

## Errors and timeouts

A fatal `error` ends the connection. A transport failure before the confirmed result cannot turn the preview into a transcript. Use the advertised timeouts and [client deadlines](capture-settlement.md#timeout-budget).

| Code | Action |
|---|---|
| `QUOTA_EXHAUSTED` | Show the [account limit](../Account/account-api.md) and keep eligible audio for manual retry. |
| `WS_SESSION_BUSY`, `WS_SERVER_BUSY`, `WS_RATE_LIMITED` | Stop this attempt. Avoid immediate reconnect loops. |
| `WS_REFRESH_CAPABILITIES` | The model or language is no longer offered. Report the rejected request and [read the capabilities again](capture-settlement.md#timeout-budget) at the next attempt. |
| `WS_CONFIG_INVALID`, `WS_UNKNOWN_TYPE`, `WS_ORDER`, `WS_BAD_AUDIO` | Report the rejected request. Check capabilities, frame order and audio format. |
| `WS_HANDSHAKE_TIMEOUT`, `WS_FIRST_AUDIO_TIMEOUT`, `WS_SESSION_TOO_LONG` | End this attempt and apply the recording recovery rules. |
| `WS_NO_SPEECH` | Stop immediately. Only the real-time route uses the first speech timeout. |
| `WS_AUDIO_IDLE` | Nonfatal. Wait for server settlement. |
| `WS_ASR_UPSTREAM` | Recognition failed. Keep eligible audio for manual retry. |
