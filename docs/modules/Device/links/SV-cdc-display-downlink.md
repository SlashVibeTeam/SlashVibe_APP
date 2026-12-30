# How the Screen and Mac exchange a board and its actions

One USB CDC link carries the board to the Screen and returns input, acknowledgements and diagnostics. The [device bridge](../overview.md#device-bridge) owns the serial port. This contract describes the Mac side of `usb-pw-hdlc-v1`.

For an ordinary interaction, follow [connection](#discovery-handshake-and-reconnection), [board commit](#snapshot-downlink-and-acknowledgement), [input](#input-and-navigation) and [action results](#user-actions-and-results). Settings and installation use [separate channels](#control-debug-and-maintenance-channels) on the same link.

## Carrier

- **Dispatch by address.** The read loop feeds incoming bytes to `USBHDLCFrameDecoder` and dispatches each decoded frame by its address.
- **Serial layer handles raw bytes only.** `POSIXCDCConnection` owns opening, reading, writing, and closing on dedicated serial read and write queues (closing the link if its 256-chunk receive buffer overflows); framing and validation happen exclusively in `CDCTransport`.
- **Bad frames are dropped.** Frames with a control byte other than `0x03`, invalid escapes, bodies over 2304 bytes, invalid addresses, or failed CRC32 FCS checks are dropped and resynchronized at the next flag byte; each read chunk with dropped frames logs one notice without triggering reconnection.
- **No keep-alive.** Both directions stay silent when idle. Link failures surface only through serial EOF, device removal, terminal I/O errors, or operation failures.

| Address | Contents | Mac-side handling |
| --- | --- | --- |
| 1 Device business | Session binding, snapshot fragments and results, input state and navigation changes, user actions and results, Other dictation results, recording state cues, host display state | `0x02` completes session binding; `0x7e`/`0x7f` route to `snapshotResults` with the active generation; `0x19`/`0x1a` and deduplicated `0x1d` route to `inboundEvents` (or `pluginInputEvents` for streaming input); `0x01`, `0x18`, `0x28`, `0x29`, `0x2a`, and `0x33` are downlink writes |
| 2 Control messages | One JSON object per frame (1024-byte cap) | `CDCControlMessageClient` serializes requests, matches replies by request ID, and dispatches device events synchronously; carries protocol handshake and method listing, Screen settings, firmware identity and OTA inspection, TX battery, and display mode |
| 3 Audio | Reserved real-time audio address | Accepted by the frame decoder and ignored; Screen V6 capture and playback use UAC2 |
| 4 Debug | One newline-free UTF-8 `SVDBG:` command or reply per frame | Simulated keys, input diagnostics, board LED, TXUSB presence check, device inspection, and restart; all lines forward to the maintenance session while maintenance is active |
| 5 Maintenance | Maintenance requests and replies | Forwarded to the active maintenance reservation while held; outside maintenance, matched against lightweight TX (`0x24`) / RX (`0x54`) status queries; unmatched or malformed replies are logged only |

## Discovery, handshake, and reconnection

Finding the USB port identifies a candidate. Establish a session and confirm the display mode before trusting any board or accepting an action.

### Port discovery and opening

IOKit enumerates `IOSerialBSDClient` `/dev/cu.*` paths and walks each node's parent chain to `IOUSBHostDevice`, matching VID/PID `303A:40A2` and prioritizing the normal app (`SlashVibe V1`) ahead of standalone Recovery (`SlashVibe-Recovery`, lexicographically by path within each group). Legacy firmware whose serial filename contains `slashvibe` (case-insensitive) appends as a fallback ([port discovery](../../../../Sources/SlashVibeDeviceRuntimeCore/Transport/CDCPortDiscovery.swift) and [connection](../../../../Sources/SlashVibeDeviceRuntimeCore/Transport/POSIXCDCConnection.swift)).

Port selection prefers an explicitly configured path or a still-present verified path, then rotates across remaining candidates. Opening acquires an advisory cross-process file lock (`fcntl` `F_SETLK` plus an in-process registry) on the canonical path, sets `TIOCEXCL`, configures 115200-baud raw mode, raises DTR and RTS, and flushes input; any failure closes the descriptor and releases the lock. DTR remains high across maintenance handoffs and session rebinding.

### Handshake and display-mode recovery

Each established serial connection allocates a new generation and a nonzero random `sessionID`, then runs a three-step handshake ([handshake implementation](../../../../Sources/SlashVibeDeviceRuntimeCore/Transport/CDCTransport.swift)):

1. **`sys.protocol.hello`.** Uses fixed request ID `1`. Because USB CDC enumerates before Screen control handlers are ready, Mac resends identical bytes every 500 ms (up to 10 attempts) on the same connection. The reply provides `mode`, `board`, and `fw`. When `mode` is `recovery`, Mac skips steps 2 and 3 and publishes `degraded` for read-only inspection and ROM migration guidance.
2. **`sys.protocol.list`.** Pages through registered control methods via `next_cursor` (up to 8 methods per page; cursors must strictly advance) and stores them in `ScreenDeviceInfo.controlMethods`.
3. **Device business binding and display-mode recovery.** Sends `0x01` on address 1 (retrying up to 10 times at 500 ms intervals) until `0x02` echoes the same `sessionID` with Screen role `1`; mismatches are ignored and zero task capacity fails the handshake. Before publishing `ready`, Mac runs display-mode recovery: closing CDC does not leave plugin `streaming` mode (only a USB bus reset does), so if `display.mode.read` is advertised, Mac reads the mode and settles it back to `agent_monitor` when stuck in `streaming` (read or switch errors log without blocking the session), then emits `DisplayChannel` and publishes `ready`.

**Control sessions follow the serial link.** Firmware resets its control message session only when DTR drops or USB disconnects, so maintenance handoffs and session rebinds reuse the same serial connection and cached `hello` reply while request IDs keep incrementing ([control message client](../../../../Sources/SlashVibeDeviceRuntimeCore/Transport/CDCControlMessageClient.swift)).

**Handshake backoff.** On failure, Mac clears the path's verified mark and backs off by 250 ms, 500 ms, 1 s, 2 s, capped at 5 s before reselecting and reopening.

### Reconnection and session reset

When disconnected outside maintenance, a 1-second discovery loop re-scans ports; while connected, Mac performs no polling. Serial EOF, receive buffer overflow, terminal I/O errors, non-fenced write failures, and handshake timeouts trigger reconnection. While a maintenance reservation is active, disconnect or open failures retry the reserved path every 250 ms.

Teardown clears the active session and fails pending waiters (bind, board LED, inspection/restart, TXUSB, and lightweight status), resets the inbound channel, revokes the write permit, resets `USBHDLCFrameDecoder`, and closes the serial port. Once a new serial connection opens, Mac increments `connectionGeneration`, resets `CDCControlMessageClient` (failing any remaining in-flight control requests as disconnected and resetting request IDs to `hello`), and starts a fresh handshake. Old ACKs, retries, and write permits cannot affect the new session ([CDC runtime state ownership](#cdc-runtime-state-ownership)).

### CDC runtime state ownership

- **Fixed lock order:** `ownershipTransitionLock -> short-lived stateLock -> serialized writer`. Handlers never reference each other or nest locks. Inside an `NSLock` critical section, never `await`, call test hooks, invoke external closures, or `yield` a stream — form an immutable decision under lock, unlock, then `yield`.
- **Session reset sequence:** revoke the write permit, advance generation, and clear session inside the runtime lock; after unlocking, settle handshake and sound waiters, invalidate LED and inspection handlers, and reset the inbound channel so old waiters converge cleanly and old retries cannot write to a new connection.
- **Single physical owner:** keep discovery, connection, read loop, writer, and maintenance ownership handoff unified inside `CDCTransport`; never split out a second opener, reader, writer, or session authority to reduce line count.

### Device info

Handshake replies directly populate `ScreenDeviceInfo`: `firmwareVersion`, `board`, and `mode` from `hello`; `taskCapacity` from `0x02`; and `controlMethods` from `list`. Mac keeps no product-level capability-bit model: normal application mode always enables input return and semantic interactions, while settings sync (`supportsConfigSyncV2`) requires both `settings.screen.read` and `settings.screen.apply` in `controlMethods`. Standalone Recovery reports `taskCapacity = 0` and no control method list.

## From a board update to a user action

A board becomes actionable only after the Screen confirms its contents. Input reports describe physical state. A semantic action identifies what the user meant to do with the displayed task. The host also tells the Screen when the Mac display goes to sleep.

### Snapshot downlink and acknowledgement

A snapshot is one address-1 transaction: a 22-byte header (version `6`, full or delta mode, snapshot number, base version, target version, result digest), a list of `(op u8, length u32, body)` operations (add/update/remove task, order, selection, Token metrics, board metadata), and a trailing CRC32.

#### Task providers

Task field 1 uses the [provider codes sent by Mac](../../../../Sources/SlashVibeDeviceProtocols/Screen/Display/ScreenTaskProviderCode.swift). The [Screen task snapshot specification](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md#task-snapshots) defines the field. The firmware uses the code to look up the task provider name and icon.

| Mac Agent Monitor | Screen V6 ID | Firmware label |
| --- | ---: | --- |
| Claude Code (CLI and desktop) | 1 | Claude Code |
| Codex CLI | 2 | Codex CLI |
| Codex.app | 5 | Codex |
| Grok Bot | 13 | Grok Bot |
| OpenCode | 20 | OpenCode |

A Codex session whose surface is still unknown uses 5 (Codex icon). Top-bar Token metrics keep their existing provider IDs.

Settings › Agent connections leads each agent's row with the icon the firmware draws for that agent's code: `AgentIcon` asks `AgentTaskBoardProjection.providerCode(for:surface:)` for the code and at the row size shows the firmware's own pixels, exported from the pinned SlashVibe_Screen revision by `Scripts/firmware-screen/export_agent_icons.py`. `AgentConnectionTests` holds `AgentIcon` to the codes recorded in `agent_icons_provenance.json`. Rerun the export after bumping that revision.

The Grok Bot (13) and OpenCode (20) task providers require physical Screen firmware 0.3.193 or later. The bundled macOS Screen renderer (built from V6 firmware) accepts the full V6 provider ID table (0–27) directly.

#### Snapshot transaction

1. **Encoding.** The host's `DeviceRuntimeIPCProjectionPublisher` encodes a full snapshot when no baseline is confirmed, and deltas against the last confirmed state thereafter. Deltas exceeding 64 combined task mutations (adds, updates, and removes) fall back to a full snapshot so firmware does not reject with capacity exceeded. Full and delta transactions reaching the same state yield the same digest. Text strips NUL bytes and truncates on UTF-8 character boundaries to device limits (e.g., title 64 B, progress 128 B, prompt 160 B, reply 4096 B; [`USBSnapshotTransaction`](../../../../Sources/SlashVibeDeviceProtocols/USBHDLC/USBSnapshotTransaction.swift)).
2. **Fragmentation.** Each `0x18` frame prepends a 16-byte fragment header (snapshot number, fragment index, fragment count, total byte length). Non-final fragments carry 256 payload bytes, and a whole transaction is capped at 256 KiB.
3. **Sending.** `CDCProjectionHandler` validates the active binding and writes fragments in order on `CDCWriter`'s `.snapshot` queue, yielding 1 ms after every 4 fragments so higher-priority `.control` traffic (address 2/4, action results, host display state) can interleave on the same serial writer. Writing returns immediately without waiting for a device reply; at most one snapshot is in flight, so snapshots never interleave with one another.
4. **In-flight, resend and result timeout.** Only one transaction stays in flight; newer snapshots overwrite only the single pending slot. When new content arrives while an earlier transaction remains unconfirmed, Mac resends the exact original fragments and snapshot number once; further arrivals only replace pending content. With no result 5 s after the first write, Mac sends the latest content as a full snapshot under a new number and keeps doing so while results stay missing, doubling the wait each time (5, 10, 20 s, then every 30 s). A result, a new binding or recovery within a wire generation restores the 5 s wait; so does changed content, which therefore never waits more than 5 s for the next full snapshot. Publishing identical content, or content where only a card's running time has advanced, leaves the wait as it is; the latest running time goes out with the next full snapshot. Mac logs the first missing result and the answer that ends the silence, not every resend. Numbers never restart within a binding, because firmware drops one lower than the newest it has seen. A missing result never triggers a query or reconnect. A failed write ends the flight without a timer. Recovery goes on only while the link accepts writes: if its snapshot cannot be handed to the link (no current binding, or the write failed), Mac logs it and stops, and the next publication or connection resumes with a full snapshot. Any other follow-up write that no publication is waiting on logs the same failure.
5. **Confirmation.** Firmware replies `0x7e` (snapshot number, committed version, digest, duplicate flag). The host matches generation, snapshot number, target version, and digest (logging a fault and keeping the transaction in flight on version/digest mismatch), advances the baseline, notifies Application, and immediately sends any pending content as the next delta. A result for a transaction that timed out and was replaced is ignored.
6. **Rejection.** Firmware replies `0x7f` (snapshot number, reason) while preserving its last committed state. Every rejection clears the baseline, so the next transaction is a full snapshot:
   - Reason `1` (baseline mismatch): resend the latest content at once.
   - Reason `2` (invalid payload; also returned on internal device lock timeout): on the first refusal since a commit, a new binding or a recovery, start one new transaction with the latest content; otherwise as below.
   - Reason `3` (capacity exceeded), reason `4` (digest mismatch), and other codes: report and give up on that content.

   Giving up applies only to the rejected content (compared with sequence, timestamps, waveform samples and each card's running time stripped): publishing it again sends nothing, and Mac sends the latest copy of it after 30 s, at that pace until the device commits it, the content changes or the link stops accepting writes (item 4). Changed content, queued or newly published, goes out at once after the first refusal since a commit, a new binding or a recovery. After a later one it waits at most 5 s, and content that keeps changing is not sent more often than that. A baseline mismatch does not count as a refusal here. Content that Mac cannot encode is not retried until more than its running time changes.

After recovery within a wire generation, discard the previous baseline and outstanding snapshots. Send a full snapshot even for identical or previously refused content and continue numbering so a late result cannot confirm the recovered board.

Application treats only committed snapshots as displayed on the Screen, updating its deduplication baseline and active interaction bindings from commit notifications.

#### Waiting fields

Waiting V2 sends fields 8 and 9 together. Field 8 carries the question, answer order, previous-question flag and draft. Field 9 carries version `1` and flags (one byte each), then the one-based position and total (little-endian u16 each). Flag bits 0, 1 and 2 allow skipping, allow opening the original conversation and indicate editing on Mac. SlashVibe leaves bit 2 clear. A delta replaces both fields together and clears removed fields with zero-length values. The digest includes field 9 when present.

Accept Waiting actions only for a committed USB snapshot in which the interaction and answer order still match. The Mac publication sequence can differ after coalescing and retries. Screen firmware that rejects field 9 requires the older Mac payload. [Shared Waiting vectors](../../../../Tests/Fixtures/DeviceProtocols/README.md)

### Input and navigation

Keys, joystick state, and page navigation travel uplink on address 1 with no ACK and no keep-alive.

- **`0x19` input state.** Reports the full state of four keys and the five-state joystick; KEY1 presses may attach a task target and an `Other` dictation candidate. The subprocess diffs adjacent reports per session to emit key edges (presses before releases within one report), joystick direction changes, and host scroll directives tagged with generation. Before a baseline is established (for example after USB suspend recovery or a display-mode switch), only keys flagged in `pressed` emit key-down edges and no releases are synthesized.
- **Display-mode routing and KEY4.** KEY4 always emits `.sourceSwitchRequested` to host `inboundEvents` and never reaches plugins. In `streaming` display mode, all other key edges and joystick changes route to `pluginInputEvents`. Entering or leaving `streaming` resets tracked input state and sends `.inputStateInvalidated` to `inboundEvents`; entering `streaming` also sends `.reset` (advancing `inputGeneration`) to `pluginInputEvents`, and any input invalidation during `streaming` likewise translates into a plugin `.reset`.
- **Baseline and source invalidation.** `.baseline` adopts the reported keys and direction, while `.sourceLost` clears them. Both stop host scrolling. When replacing an established input state, both emit `.inputStateInvalidated` even with all keys up because a tap can leave a recording active. Neither synthesizes a release.
- **`0x1a` navigation change.** Decodes current page, detail task ID, and viewed snapshot number onto `inboundEvents` (list focus is omitted).
- **Session gating and malformed frames.** Processed only while a normal device business binding is active (dropped during maintenance); frames with invalid length, reserved bits, or mismatched optional sections are logged and dropped without closing the session.

On Waiting V2 pages, targeted KEY2 and KEY3 presses keep their owner through release. An active voice capture or Mac handoff retains input routing.

See [how the Mac handles navigation and scrolling](controller-input-interface.md#input-and-navigation-via-p4).

### User actions and results

Semantic decisions made on the Screen and host outcomes exchange over address 1 with no ACK.

- **`0x1d` user action.** Carries action kind (`1` submit answer, `2` open host session, `3` return to list, `4` previous question), nonzero operation number, task ID, viewed snapshot number, and action-specific question/choice/dictation-round fields. The subprocess deduplicates by `(kind, operationNumber, taskID)` per connection generation (retaining the latest 32 actions FIFO) before forwarding to `inboundEvents`.
- **`0x28` action result.** Downlink only; echoes action kind, operation number, task ID, and a result byte: `openHostSession` replies `1` on takeover or `0` on failure (firmware hands the joystick to the host only on `1`), failed or rejected question submissions and previous-question actions reply `0`, and submissions referencing an expired `Other` dictation round reply `2` (keeping the question on screen). `returnHostSession` and successful question actions send no `0x28`.
- **Session gating.** Uplink actions require an active normal binding; downlink results are fenced to the connection generation that received the action.

Waiting V2 adds action `5` to skip the current question. Its payload appends the nonzero waiting ID (little-endian u64), and a rejected skip returns result `0`. In a Waiting handoff, action `3` ends Mac control.

See [how the Mac validates a question or handoff](controller-input-interface.md#p4-semantic-action-reporting-interface).

### Host display state

Mac reports whether all its displays are asleep via address-1 `0x33` plus a 4-byte payload (5-byte body in [`USBHostDisplayStatePayload`](../../../../Sources/SlashVibeDeviceProtocols/USBHDLC/USBHostDisplayStatePayload.swift)), with no reply and no capability negotiation; the device decides its own screen-off policy.

- **Collection.** [`HostDisplayPowerMonitor`](../../../../Sources/SlashVibeInfrastructure/HostEnvironment/HostDisplayPowerMonitor.swift) observes `NSWorkspace.screensDidSleepNotification`, `screensDidWakeNotification`, and `NSApplication.didChangeScreenParametersNotification`, reading CoreGraphics online displays (`CGDisplayIsAsleep`) at startup and reconciling topology changes over 12 stable 250 ms samples so transient enumeration never overrides a power event. Multiple displays report asleep only when every display is asleep; a locked screen with lit displays stays awake.
- **Delivery and retries.** [`DeviceRuntimeIPCHostStateRelay`](../../../../Sources/SlashVibeDeviceClient/HostState/DeviceRuntimeIPCHostStateRelay.swift) sends the latest state when a binding becomes ready and on state changes thereafter, keeping one send in flight without replaying offline transitions. Starting a send clears the prior confirmation so a failed send never causes a later reversal to be skipped. Temporarily unwriteable errors (closed IPC connection, timeout, writer queue full, disconnected device, maintenance pause, stale write permit) retry at 250 ms, 500 ms, 1 s, and 2 s (up to 4 retries); exhausting retries or hitting a non-retryable error (such as an unreachable runtime process) logs the failure and pauses retries until the next ready event (including recovery within the same generation) or state change. Because USB suspend may precede frame delivery on sleep, Mac re-syncs both on wake and on next ready.

## Control, debug, and maintenance channels

For microphone supply counters, use address 4 after the app has released the serial port. `SVDBG:HOSTLINK AUDIO_DIAGNOSTICS` reports `i2s_frames`, `underflows` and `mic_data_packets`. `SVDBG:STATUS AUDIO` reports `SVDBG:MIC`, `SVDBG:MIC_PCM` and `SVDBG:MIC_SPEAKER`.

### Settings sync (address 2)

Screen settings treat the device as the sole source of truth over address 2 via `CDCControlMessageClient` (1.5-second read timeout, 4-second apply timeout; codec in [`USBScreenSettingsControl`](../../../../Sources/SlashVibeDeviceProtocols/USBHDLC/USBScreenSettingsControl.swift), handler in [`CDCSettingsHandler`](../../../../Sources/SlashVibeDeviceRuntimeCore/Transport/CDCSettingsHandler.swift)):

- **Read and write.** `settings.screen.read` takes `{}` and returns `revision` plus `values` (`brightness_percent`, `joystick_transform`, `sound_effects`, `startup_sound_enabled`, `startup_preset`). `settings.screen.apply` sends `expected_revision` and changed keys under `changes` (3-second device action deadline) and returns the full updated snapshot on success.
- **Reconciliation on conflict or failure.** On any device rejection (`conflict` carries only `revision`, plus `busy`, `io_error`, `outcome_unknown`, `unavailable`, and others) or write timeout, `CDCSettingsHandler` issues a follow-up read (falling back to its last successful snapshot if that read fails) before publishing to the coordinator. The coordinator routes `busy`, `applyFailed` (`io_error`, `outcome_unknown`, write timeout), and `persistFailed` (`unavailable`) into `outcomeUnknown` reconciliation without replaying the write ([Device settings](../device-settings.md#screen-configuration-sync-and-board-led)).

### Debug commands and inspection (address 4)

Each address-4 frame carries one newline-free UTF-8 command or reply, dispatched by prefix in `CDCTransport` (simulated keys, input diagnostics, board LED, `SVDBG:TXUSB STATUS`, device inspection, and restart; during maintenance, all address-4 lines forward as `.line` events).

In normal application mode, device inspection sends an address-4 batch (`SVDBG:STATUS OTA` and `SVDBG:ID` for firmware inspection, adding `SVDBG:STATUS`, `SVDBG:UI INPUT`, `SVDBG:UI DEBUG`, `SVDBG:UI STATUS`, and `SVDBG:HOSTLINK STATUS` before `SVDBG:ID` for debug inspection), waits for `SVDBG:ID` to close the text batch, and queries address-2 `maint.ota.inspect` and `diag.firmware.read` for application name, version, partitions, health, and ELF digest. Standalone Recovery skips address-4 text and queries only those two address-2 methods.

### Maintenance sessions and lightweight status (address 5)

Firmware update and initialization coordinators call `acquireFirmwareUpdateSession()` to borrow the link exclusively: it reuses the open serial port, read loop, and writer, voids all runtime write permits, advances `connectionGeneration`, detaches the POSIX port ownership lease to survive reboots on the reserved path, and publishes `degraded`.

- **Address-5 maintenance frames.** Each request carries an operation code, nonzero sequence, 32-bit argument, and up to 512 bytes of payload; replies echo operation and sequence and deliver as `.result` events while maintenance holds the link. Releasing the session advances generation again, restores the lease, and re-handshakes on the open connection (or reconnects if disconnected) without resetting control message request IDs.
- **Lightweight status outside maintenance.** When no maintenance session is active, update checks may issue single TX (`0x24`) or RX (`0x54`) status queries under the regular runtime write permit without opening a maintenance reservation or disrupting address 1; mutually exclusive with maintenance sessions.
- **Maintenance address-4 commands.** Commands containing CR, LF, or NUL are rejected before sending because firmware drops such frames; used for `SVDBG:TXUSB ...` and `SVDBG:HALL ...` workflows ([Device firmware update](../device-firmware-update.md), [Online device initialization](../device-initialization.md)).

## Related

- Related: [[modules/Device/overview#Device bridge]]
- Related: [[modules/Device/overview#Device bridge]]
- Related: [[modules/Device/device-settings]]
- Related: [[modules/Device/device-firmware-update]]
- Related: [[modules/Device/links/controller-input-interface#Audio]]
