# What screen context can leave the Mac?

Turning off polish alone does **not** turn off recognition context. Accessibility (AX) and screen recognition (OCR) each have their own switch and system permission. Their text can help recognition in any scene. The screenshot and AX tree stay on the Mac. The app does not send the full URL as a scene identifier.

## Privacy boundary

| Destination | What may go there | When |
|---|---|---|
| Recognition | Text from one source, at most once | AX first, otherwise eligible OCR. Independent of polish. A [speech plugin](custom-speech.md) can also receive context. |
| Cloud polish | Scene, app name and one combined text snapshot | Polish and scene awareness enabled. The initial request also requires advertised templates. See the timing exception below. |
| [Local history](dictation-source-context.md) | Derived app and coarse scene | Captured once, independently of polish. The source label excludes raw lines, URLs and server traces. |
| Client diagnostics | Reason, counts, timing and rendering path | Never raw captured text. Use the server session ID for cross-service investigation. |

Review any new destination explicitly. Turning off a source prevents using its text for either purpose. Check [permissions](../App/permissions.md) before each capture.

## What the Mac captures

Freeze the destination and window together when recording starts. Begin AX reading before classification and OCR after it. Neither may hold up recognition. Disabled or failed sources finish empty.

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

Recognition needs one useful source as early as possible. Polish can wait for a combined snapshot. The two requests therefore handle the same late result differently.

### Delivery window semantics (single-snapshot invariant)

- **Recognition.** Declare capture intent when either source is enabled, even if permission later fails. Send nonempty AX lines without waiting for OCR, only while input is open. If AX finishes empty or is cancelled at stop, use nonempty OCR only within 2.5 seconds of OCR start. That fallback can arrive **after** input ends. Never send both.
- **Polish.** Wait for both sources to finish. Put AX first, then remaining OCR lines, without source labels. If ready at handshake, include the snapshot in `session.start`. When the server advertises no templates the request builder drops it and the client does not retry that snapshot.
- **Late polish.** After `opened` and before input ends, a late snapshot can replace the whole context via `context.polish`. Keep the original app, scene and style. This path does **not** recheck the template list. The server can ignore an update even though text has left the Mac. See [wire semantics](speech-websocket-protocol.md).

### Output style tier (per scene)

Keep one preference per scene. Omit the default formal tier. Without a capabilities matrix send the user's other choice. With a matrix omit unsupported choices. The initial request fixes the style for the session.

## How the server uses spelling evidence

Treat screen text as untrusted spelling evidence. Only recognition context starts term extraction, once, alongside first-pass recognition. The first configured extraction provider is the default. Invalid JSON, missing terms or trailing content fail extraction. Keep only exact, case-sensitive spans at word boundaries. An extracted term cannot come from inside a longer identifier.

Successful extraction can supply a second pass with hot words and terms (3,000 runes). On entering polish, wait only for the remaining extraction budget. On failure keep lines without inferred terms. The AI prompt receives only numbered screen lines. The prompt and rewrite check share the same frozen, whole-line 20,000-rune budget. Recognition input is bounded separately.

### Server-side EDITS rewrite guard

A replacement needs an actual source span in the base text, a target visible at word boundaries in terms or screen lines, and a target skeleton no longer than twice the source. There is no sound-alignment veto. Unrequested spellings in the base output are diagnostic only. Server debug traces can contain lines, rejection reasons and rewrite audits. The Mac does not consume them.
