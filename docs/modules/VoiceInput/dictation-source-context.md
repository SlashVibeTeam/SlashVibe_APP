# Which app gets credit for a dictation?

Records and Dashboard use the same source, frozen when recording starts. Switching apps or retrying never changes it. [Text delivery](text-delivery.md) tracks the paste target separately. Clipboard-only delivery, an invalid bundle ID or failed identification leaves the source unknown without losing audio or text.

## What the user sees

Prefer a recognized product such as Gmail, then a website host without path, query or fragment, or the native app's display name. Show the [coarse scene](scene-routing.md#scene-determination) or Other. Never infer a subject, project or conversation.

### How the app chooses an icon

Use the Mac icon for a native app and bundled icons for supported Google products. Other recognized sites can request `https://<host>/favicon.ico` on demand in an ephemeral session. Limit the request to 5 seconds, total to 8 seconds, size to 512 KB and disk cache to 7 days. On failure show text alone.

## Capture rules

Reuse the original app identity even when polish is off. A browser URL requires AX context and Accessibility. Missing URL access still permits bundle identification. Ignore late answers from a previous recording.

## Storage and boundary

Store only `source_bundle_identifier`, `source_app_name`, `source_scene` and `source_match_source` (bundle, URL or fallback) in the local record. Leave absent values null. Never backfill. Delete with the record. The label adds no upload and contains no raw URL, title, tokens, screen text or conversation ID.
