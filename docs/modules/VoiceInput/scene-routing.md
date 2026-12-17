# What screen context can leave the Mac?

Cloud dictation skips AX text, browser URLs and OCR. The Mac still classifies the foreground app locally for history. Scene rules and style preferences do not authorize uploads.

## Privacy boundary

| Destination | What may go there | When |
|---|---|---|
| [Cloud recognition](speech-websocket-protocol.md) | Audio, recognition options and eligible dictionary words | Signed-in cloud session |
| [Recognition plugin](custom-speech.md) | At most one text snapshot | Both global and plugin switches permit the source and the Mac has permission |
| [Local history](dictation-source-context.md) | Derived app and coarse scene | Captured once. The label excludes raw lines and full URLs. |
| Client diagnostics | Reason, counts and timing | Never log captured text. |

Check [permissions](../App/permissions.md) before each capture.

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

Use one frame of the original focused window only. Match the same process and frame within two points per edge, then try its center hit within that same process. If binding fails, log the reason and omit visual context. Never substitute another window or the desktop. Keep the image in memory only.

OCR requires Screen Recording. Revocation skips capture while preserving the switch. A new grant requires relaunch. Bound screenshot and recognition separately to eight seconds each. Prioritize Simplified Chinese before US English regardless of dictation language. Reversing the order loses Chinese text.

Group adjacent text by column, read top to bottom then rightward and preserve line order within each block. Keep first-pass text if a cropped reread finds nothing usable. Exclude noise, timestamps and numeric-only lines.

### Cross-source dedup

Drop only overlapping OCR sub-lines. Keep unmatched lines in order. Compare trimmed text, geometry in shared screen coordinates and long whitespace-insensitive substrings with intact identifier boundaries. Without usable geometry rely on text alone. Never send rectangles or truncation markers.

## When text can leave the Mac

Send nonempty AX lines without waiting for OCR, only while input is open. If AX finishes empty or is cancelled at stop, use nonempty OCR only within 2.5 seconds of OCR start. That fallback can arrive **after** input ends. Never send both.
