# Reply digest (unofficial feature)

Reply digest rewrites an agent's long final reply into one to three bullet points for the device's small screen. It works for every agent the board shows, and is marked as an unofficial feature.

The model call and its settings live in a separate Reply digest plugin (plugin id `reply-digest`, not included in this repository); the App only decides which replies to digest and how they go on screen. The interface is [plugin-link-v1 "Reply digest"](../Plugins/plugin-link-v1.md), so any plugin that implements it can provide summaries.

## Division of work

| App (host) | Plugin |
| --- | --- |
| Which replies to digest (the final reply of the latest turn of each card on the board; nothing while a session is working), at most 3 at a time in board order, results kept in memory only, the original text shown before the rewrite and on failure, retry 60 seconds after a temporary failure, stop on a settings-level failure, text replacement in the board projection | The model call: system prompt, `<task>` / `<reply>` truncation, turning off reasoning per service host, reading the output limit from the model list, 30-second timeout, 64 KiB response limit, no redirects, failure categories; plus its settings (key, service address, model, output limit) and the privacy note |

## Behavior

- Settings › Device › Reply digest (unofficial): shows state only. With no plugin providing digests it shows "Off", explaining that a Reply digest plugin must be installed and enabled with a key filled in its settings; once the plugin is ready it shows "Provided by plugin · N rewritten", and on failure the reason goes on the next line (the plugin's `message`; "no response" and "content unusable", which the host decides itself, use App copy). The key, service address and model are changed in the plugin's settings.
- The feature turns on when a plugin sends `replyDigestReady`; only the first ready plugin is used at a time, and when it becomes unavailable, disconnects or is disabled the next ready plugin takes over; with none, the board goes back to the original text.
- Once on, for every session card visible on the device board, this turn's final reply (`TaskCardSnapshot.replyText`) is handed to the plugin and rewritten into one to three bullet points (one per line, prefixed with `- `); before the rewrite and on failure the original text is shown. Progress text on the card gets shorter too when it is taken from the final reply.
- It goes through the board projection (`AgentMonitorDisplayProjection`) and does not depend on the source: Claude Code, Codex and Grok Bot all get it. A working session has no final reply yet and is not rewritten.
- What gets digested is **the latest turn of each card on the board**, whether it ended before or after the plugin became ready: when the plugin becomes ready after the turn (the App just started, the plugin was just enabled, the key was just filled in or the address fixed), that turn is digested once it is ready. Earlier turns are not on the board and are not digested. Only this turn's task and original final reply are sent, not the session's other turns.
- The same reply is rewritten only once: results stay in an in-memory table, and another `replyDigestReady` from the plugin (settings changed, reconnect) does not resend replies already digested; ones that were not digested (including those stopped by "settings need changing") are retried right after the new ready.
- The result table holds at most 200 entries, ten times the 20 cards the board can show. When it is full, a new result evicts the oldest entry whose reply is not on the board at the latest rebuild, so a rewritten card on the board keeps its short text and is not sent again.
- Requests go out in board order, at most 3 at a time; results stay in memory only (after a restart, visible replies are rewritten again).
- The original reply text goes through the plugin to the model service the user configured in the plugin; the plugin's settings note says so.

## Prompt

The system prompt and the shape of the user message live in the plugin. The reader is the developer who gave the task; the result comes first, a failure states its reason, and when the agent is waiting on the user the summary ends with that; concrete names and numbers are kept; only facts from the reply are used, in the reply's language; one to three `- ` bullets, at most 60 Chinese characters or 30 English words in total; the reply and the task are both treated as data. `<task>` is at most 1000 characters, and a `<reply>` over 8000 characters keeps its first 5000 and last 3000.

## Failure handling

| Case | Behavior |
| --- | --- |
| The plugin answers `replyDigestFailed` with `kind=settings` (address is not https, key rejected, insufficient balance, no such model, and so on) | Stop sending requests and show the reason in Settings; start again after the plugin sends `replyDigestReady` |
| The plugin answers `kind=transient` (cannot connect, rate limited, service error, unusable response), answers with blank text, or does not answer within 60 seconds | This reply keeps its original text and is retried when the board registers it again after 60 seconds; Settings shows the latest reason |
| The plugin becomes unavailable, disconnects or the provider changes during a request | This result is discarded and the work starts over in the new state |

Every failure logs a fixed category `Reply digest failed category=…` (the category comes from the plugin, or the host's `noResponse` / `emptyResult` / `unavailable`; no reply content and no keys).

## Related code

- `Sources/SlashVibeDomain/Host/AgentMonitoring/ReplyDigest/AgentReplyDigester.swift`
- `Sources/SlashVibeApplication/Display/AgentReplyDigestCoordinator.swift` (which replies, concurrency, cache, retry, stop)
- `Sources/SlashVibeApplication/Display/DevicePluginAgentReplyDigester.swift` (provider selection, request/answer pairing, timeout)
- `Sources/SlashVibeDeviceProtocols/DevicePlugins/PluginLinkReplyDigest.swift`, `Sources/SlashVibeInfrastructure/DevicePlugins/DevicePluginLinkServer.swift`
- `Sources/SlashVibeApp/Features/Settings/Device/SessionReplyDigestSection.swift`

## Known limits

- After startup, and after the plugin goes from unavailable to ready (the result table is empty then), up to 20 finished replies on the board each send one request, using the user's own quota.
- Model-side details such as the output limit and turning off reasoning per host are documented with the plugin.
- Not verified on a real device; end-to-end testing between plugin and host is still to do.
