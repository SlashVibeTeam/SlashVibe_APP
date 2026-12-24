# What screen context can leave the Mac?

Cloud dictation shares nearby text only after explicit consent for each source. Plugin preferences, scene rules and style choices do not authorize cloud uploads. The Mac classifies the foreground app locally for history without reading browser URLs for cloud sessions.

## Privacy boundary

| Destination | What may go there | When |
|---|---|---|
| [Cloud recognition](speech-websocket-protocol.md) | Audio, recognition options, eligible dictionary words and optional nearby text | Signed-in cloud session |
| [Recognition plugin](custom-speech.md) | At most one text snapshot | Both global and plugin switches permit the source and the Mac has permission |
| [Local history](dictation-source-context.md) | Derived app and coarse scene | Captured once. The label excludes raw lines and full URLs. |
| Client diagnostics | Reason, counts and timing | Never log captured text. |

Check [permissions](../App/permissions.md) before each capture.

## Cloud window text

Both cloud switches default off, including on upgrade. For supported languages the Mac may provide text from the focused input region to SlashVibe Cloud and its speech recognition provider. Both sources need Accessibility to identify the input. OCR also needs Screen Recording. Skip secure input, unknown targets, tutorials, Screen Other and manual retries. Images and geometry stay on the Mac. Filter common password and verification code labels across the [baseline languages](language-support.md), regardless of the spoken language. This line filter can miss unlabeled values, separate labels and OCR errors. Nearby text can still contain private information.

Allow up to 800 ms from key-down for window text. Start the WebSocket upgrade as soon as the request parameters are ready. Stop waiting for text when the socket opens, input ends or the budget expires, whichever happens first. After microphone permission is granted, start the microphone, freeze the target, load capabilities and fetch dictionary words in parallel. With a selected language and source consent, collect AX and local OCR concurrently for the same region while capabilities are pending. Auto skips both sources. Only attach text to the first frame if the server supports the resolved language and the current settings still permit it. A slow microphone cannot reset the budget or discard an on-time result. Let Vision detect the language of the visible text independently of the dictation language, including on cropped rereads. A cold language model may miss the deadline. Prefer nearby AX text, keep distinct OCR lines and send at most six lines in the [initial request](speech-websocket-protocol.md#sessionstart). Never resend late results or reuse them for another session.

## What the Mac captures

For plugin context, freeze the destination and window together when recording starts. Begin AX reading before classification and OCR after it. Neither may hold up recognition. Disabled or failed sources finish empty.

### AX screen context

Read static text and button labels within the bounded walk. Use partial results on timeout. Exclude placeholder text, shortcuts, timestamps and fragments without letters. With reliable geometry, take body text above the composer and deduplicated sidebar hints, preferring static text. Otherwise use preceding static text in document order. Default limits are the first 1,600 and last 3,200 body characters plus 50 hints, subject to the rules above.

### Scene determination

Match lowercased bundle ID and, for configured browsers only, URL substrings. Priority is AI, email, work chat, personal chat, then other. Avoid overlapping patterns across categories. For product names a URL match beats the browser bundle. An empty bundle contributes no match.

Reading a URL requires AX context and Accessibility trust. Prefer the window or web area's document URL, then the address bar. Do not enter page content for classification or prompt for Automation. A missing URL does not discard the app identity.

#### Where the scene rules come from

Start with bundled `scene-rules.json`. A missing or invalid bundle breaks the build contract. After sign-in refresh from `GET /app/v1/speech/scene-rules`. Serve the last valid rules during background refresh after 24 hours. An ETag match renews that lifetime. Reject network, status and decode failures and version zero. Ignore unknown keys. Rules supply product names, scene patterns, browser readers and optional AX limits.

### Window freezing and OCR

Read app identity, focus and window from the same capture. Discard late results after the target has been replaced or the required permission revoked. Use one frame of the original focused window only. Keep candidates from the original process matching the key-down frame within two points. Only OCR may wait for a center hit to distinguish overlapping candidates. Recheck the original window, geometry and required permissions before taking the screenshot. If binding fails, log the reason and omit visual context. Never substitute another window or the desktop. Keep the image in memory only.

OCR requires Screen Recording. Revocation skips capture while preserving the switch. A new grant requires relaunch. Bound screenshot and recognition separately to eight seconds each. For full-window plugin OCR, prioritize Simplified Chinese before US English regardless of dictation language. Reversing the order loses Chinese text.

Group adjacent text by column, read top to bottom then rightward and preserve line order within each block. Keep first-pass text if a cropped reread finds nothing usable. Exclude noise, timestamps and numeric-only lines.

### Cross-source dedup

Drop only overlapping OCR sub-lines. Keep unmatched lines in order. Compare trimmed text, geometry in shared screen coordinates and long whitespace-insensitive substrings with intact identifier boundaries. Without usable geometry rely on text alone. Never send rectangles or truncation markers.

## Plugin delivery window

Send nonempty AX lines without waiting for OCR, only while input is open. If AX finishes empty or is cancelled at stop, use nonempty OCR only within 2.5 seconds of OCR start. That fallback can arrive **after** input ends. Never send both.
