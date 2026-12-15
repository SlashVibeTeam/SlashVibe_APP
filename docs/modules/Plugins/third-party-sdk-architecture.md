# How a device plugin gains and loses access

A running plugin may have a connection, a picture on the Screen, a microphone subscription or some combination of these. To predict what survives a change, identify which of those relationships ended.

## From installation to device access

| Decision | Authority | What the decision establishes |
|---|---|---|
| Is the plugin installed and enabled? | [Package and configuration](plugin-package-v1.md) | Which assets and settings to use and whether to launch |
| Is the process running? | [Process lifecycle](plugin-process-lifecycle.md) | Whether it can start, restart or be replaced |
| Is the client ready? | [PluginLink](plugin-link-v1.md) | One authenticated connection per ID, readiness and heartbeat |
| Who can use the hardware? | Device services | One display holder and a separate set of microphone listeners |

Resolve assets and issue the plugin's access point before launch. The management page combines these facts with logs and preview state. It cannot grant access by itself. [ADR 0007](../../adr/0007-third-party-integration-sdk.md) explains the separation.

## What moves with the picture

Firmware system screens have priority. The built-in view uses snapshots. The device reports which channel is active. Until confirmation, the channel is unknown. Only the current device holder receives the display controls and can send speaker audio. KEY4 always stays with the host.

- A read-only preview does not displace the holder. A preview can yield to a ready device when the slot opens.
- Speaker playback starts with the first PCM block. Drop new blocks beyond ten seconds of queued playback. Release output one second after draining. Audio inside an embedded web page uses the Mac's default output because WebKit cannot select a per-page device.

## What continues in the background

A plugin can subscribe as soon as it is enabled and running, even before it has ever shown a picture. Share one capture per source from first listener to last. Dictation captures independently. A slow listener loses only its own stale frames. Keep at most one in-flight and one latest 20 ms frame per connection.

The Plugins page identifies listeners. There is no separate per-listener authorization, host-wide recording indicator or stop-all action. See [ADR 0008](../../adr/0008-source-switching-and-audio-session.md#consequences) for the access trade-off.

## When access ends

| Change | Consequence |
|---|---|
| User switches pictures | The previous holder receives `displayStopped{switched}` and waits for `displayAvailable`. Microphone subscriptions continue independently. |
| Same plugin replaces its connection | Preserve continuity while it renews its request. |
| Client actually disconnects | Release the display and subscriptions. The process may still be alive. |
| Hardware disappears | Reclaim the picture and affected device microphone. An unexpected return to built-in mode ends the plugin display session as a dependency failure. |
| Mac display sleeps | End the device slot session. Prevent a new picture until wake, then notify the selected source of availability. |

If USB suspends before release arrives, the Screen may retain its last frame. Hardware verification is still needed for that case, KEY1 behavior under a plugin picture and concurrent microphone uplink and pixel downlink. The effect of concurrent startup launches on dictation readiness is also unmeasured.
