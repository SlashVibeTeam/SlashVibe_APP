# Installing and recovering device firmware

A transfer can reach 100% while activation is still uncertain. First establish which targets are safe to write. After sending the final command, use [live evidence](#observation-driven-convergence) to distinguish success, failure and a pending restart.

[Update distribution](update-distribution.md#settings-page-entry-and-download) covers checks and staging. The app bundles no firmware. Settings and an explicit engineering image follow the same verification rules. Pairing and calibration never use these packages.

## Installation order and connection conditions

1. **Resolve any prior activation.** Check the journal even for an empty batch or one that omits the pending target. With no pending record an empty batch returns to idle. Otherwise preflight all staged artifacts.
2. **Keep the Screen available.** Normally update controller (TX), receiver (RX), then Screen (P4). The Screen carries both peripheral links, so it restarts last. See the bootstrap exception below.
3. **Inspect each target immediately before writing.** Skip equal or newer live versions. A connected target with unknown version may install. Cancel only while waiting for TX enumeration.
4. **Record actual outcomes.** Continue past an unavailable peripheral. Stop on a failed Screen inspection, busy maintenance channel, unresolved journal or install failure. Fail explicitly if every target is unreachable and none was already current. Keep completed targets and check live state again on retry.

### When the Screen must go first

If the Screen lacks the unified update page (bit 4 in `0x85`), require a strictly newer Screen image. Install it over CDC using the legacy page. This needs only the Mac–Screen connection. Confirm support for the new page before continuing.

| Target | Required connection |
|---|---|
| Controller | P4 USB Host/POGO. Check once a second for `state=READY usb_now=1 enum=1 protocol=1` for up to five seconds. |
| Receiver | P4 UART, independently of the controller |
| Screen | Mac USB CDC. The application image includes UI resources. |

### What survives interruption

Keep the staged files fixed for the batch. Transfer and confirmation hold exclusive maintenance access. During installation, status queries report the active workflow. Within the same app session, `workflow-reconcile` can continue remaining targets after confirming a pending one. After an app restart only verification of the pending target survives.

## Transfer protocols and confirmation

P4 maintenance runs on HDLC address 5 (`USBMaintenanceFrame.swift`). Each request has a 7-byte header (operation, non-zero sequence, 32-bit argument) and up to 512 bytes of payload. Each reply has a 4-byte header (reply type, echoed operation, echoed sequence): `0x80` ACK, `0x81` error (`esp_err_t` + reason), `0x82` Screen OTA status, `0x83` DONE, `0x84` TX/RX bridge status, and `0x85` capabilities.

### TX and RX

| Target | Manifest protocol | `product_id` | Image limit |
| --- | --- | --- | --- |
| TX | `sv-tx-usb-ota-v1` | `AW366TX` | 232 KiB |
| TX | `sv-tx-usb-ota-v1` | `AC710TX` | 1004 KiB |
| RX | `sv-rx-uart-ota-v1` | `AC710RX` | `0xFB000` |

Preflight verifies `revision`, SHA-256, and declared size, and passes the verified immutable bytes to transfer. RX requires `image_size` and CRC16-XMODEM (if `size` is also present, both must match) and a non-zero JSON integer `revision`. TX verifies both `size` and `image_size` when both exist, verifies CRC16 when declared, and accepts a non-zero JSON integer, decimal string, `0x` hex string, or 1-to-4-octet dot string for `revision`.

- **Negotiation and commands.** Query capabilities (`0x01` → `0x85`) and require bit 1 for TX or bit 2 for RX with `maximumBlockLength >= 192`; TX also waits up to 20 seconds for `SVDBG:TXUSB STATUS` to report `state=READY`. TX uses `0x20…0x24` and RX uses `0x50…0x54` for BEGIN, DATA, END, ABORT, and QUERY. DATA uses window 1 with chunks up to 192 bytes. BEGIN carries 6 bytes (`crc16` + `revision`) for `AW366TX`, and 14 bytes (appending NUL-terminated 8-byte `product_id`) for `AC710TX`/`AC710RX`.
- **Replies and error mapping.** Each bridge request receives zero or more `0x84` status frames followed by `0x80` ACK or `0x81` error, all echoing operation and sequence. Validate the final `0x84` before ACK: `nextOffset <= 0xFB000`, `maximumChunkLength == 192`, ACK argument equals `nextOffset`, and accepted length equals payload length. Timeouts are 9 seconds for standard commands, 10 seconds for BEGIN, and 11 seconds for END. `ESP_ERR_TIMEOUT` or reasons containing `tx ota response timeout` / `RX response timeout` map to timeout; `tx usb not ready`, `RX UART send failed`, and `RX status queue or UART fault` map to unavailable; all other rejections report `deviceRejected` with bridge status and reason.
- **Commit and confirmation.** Before sending END, atomically write and fsync `FirmwareUpdate/mic-activation.json`; if writing fails, skip END. After any failure, stop BEGIN/DATA/END: before END is attempted, send one ABORT only when a follow-up QUERY proves pre-commit state (`1`, `2`, or `3`), and append any recovery query/ABORT error to the failure description rather than overwriting it with the outer transport error. Once END is attempted, only QUERY is allowed (never auto-ABORT or restart): poll every 500 ms within a 90-second window for TX or 45-second window for RX (9-second limit per query). Temporary timeout, unavailable, or query rejection inside the confirmation window resets the stability timer and keeps polling, whereas transfer-phase rejections fail immediately. Installation succeeds and resolves the journal only after `state=0, detail=0, next=0` with the target `revision` holds continuously for at least 12 seconds. A window that ends without this never records a failure: the journal stays until a [later check](#when-a-pending-record-is-checked) concludes it.

### P4 single-image installation

P4 uses one application image and two `0x7F0000` app slots. See the SDK's [partition table](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/partitions.csv) and [firmware admission rules](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/cross_device_protocol.md#firmware-admission-and-rollback). Before any write, Mac checks the SHA-256 sidecar against the image, then checks the Screen OTA bit and single-image layout advertised by the `0x85` capabilities reply. A legacy layout or standalone Recovery calls for a one-time ROM migration through the board's BOOT button and the V6 maintenance tool. The Mac waits up to 15 seconds for each Screen maintenance reply after sending the request.

1. **Clear stale session.** After both layout checks pass, send one idempotent ABORT before BEGIN.
2. **Write image.** Send `screenBegin` with the 32-byte image digest and transfer chunks up to `min(deviceLimit, 512)`. An ACK timeout is reconciled with `screenStatus`. Advance if the chunk was written, resend if no bytes advanced, and fail on any other offset. Limit DATA recoveries to six. Before END, require an active, incomplete session with the complete expected byte count and target `ota_0` or `ota_1`.
3. **Activate.** Persist the activation journal, send `screenEnd` once, and verify the ACK and `0x83` DONE. Restart and poll inspection until the new slot converges; a device that stays committed without rebooting is restarted again within the [restart budget](#when-a-pending-record-is-checked).

### OTA page control

During updates, Mac drives the Screen's unified OTA page through address 5 operation `0x70` (`workflowDisplay`). This command controls display state only and never substitutes for END, ABORT, restart, or reconciliation.

- Send `0x70` only when `0x85` bit 4 is set; otherwise treat it as unsupported. The argument is the phase (`0` hidden, `1` waiting for controller, `2` transferring, `3` verifying, `4` succeeded, `5` failed), and the 4-byte payload (`DeviceOTAUICommand`) is `[target, ordinal, total, 0]` where `target` is `0` batch / `1` P4 / `2` TX / `3` RX, `total` is `0...3`, `ordinal` is `0...total`, specific targets require `ordinal > 0`, and phases `2`/`3` require a specific target. ACK must match sequence, operation, phase, and `len=4`.
- The Mac workflow currently sends `hidden`, `waitingForController`, `transferring`, `succeeded`, and `failed` (Mac does not send `verifying` or per-chunk progress; P4 tracks transfer progress locally). P4 returns to the regular screen 5 seconds after `succeeded`, shows the failure page on `failed`, and restores the regular screen on `outcomeUnknown` while Mac continues reconciling. Mac publishes success from the confirmed installation outcome. If the completion page cannot be sent to Screen, Mac logs the error and keeps the confirmed outcome.

## Observation-driven convergence

After END is attempted for any target, Mac only inspects, verifies, or confirms restart. Journals store commit intent; conclusions are derived fresh from live device observations and never persisted. Software disconnect and restart tests verify coordinator behavior but do not replace real-device power-loss testing.

Minimum live facts used for verification (`ota_active` is not reported by either control query and is unused):

| Fact | Device source | Use |
| --- | --- | --- |
| `running` / `configured`, app name, version | Address 2 `maint.ota.inspect` | Commit status, active slot, and running version |
| `health`, `pending_verify`, `recovered`, `last_invalid` | Address 2 `maint.ota.inspect` | Boot health, self-verification, and rollback detection |
| `elf_sha256` | Address 2 `diag.firmware.read` | Exact running image identity |
| `revision` | Address 5 TX/RX QUERY | Controller and receiver version verification |

P4 conclusions come from the pure function `ScreenFirmwareActivationVerifier.verdict` ([implementation](../../../Sources/SlashVibeApplication/FirmwareUpdate/ScreenFirmwareActivationVerifier.swift)):

| Observed device facts | Verdict | Action and journal |
| --- | --- | --- |
| `running == configured == target`, matching app/version, `health=valid`, `pending_verify=0`, and matching ELF when required by the journal | `installed` | Resolve journal; done |
| `configured == target`, `running != target` | `awaitingRestart` | Keep journal; restart and re-verify within the [restart budget](#when-a-pending-record-is-checked) |
| `recovered=1` and `!pending_verify`, back on old slot with `last_invalid == target` | `rolledBack` | Resolve journal; allow reinstall |
| Still on old slot uncommitted, or on target slot with mismatched version/evidence | `notApplied` | Resolve journal; allow reinstall |
| Legacy bundle journal, `running == configured`, `health=valid`, `pending_verify=0`, not legacy Recovery, and no `SVDBG:UI_ASSETS` or `SVDBG:UI_OTA` evidence | `unverifiable` | Archive journal without recording success; go on to the normal version check |
| `pending_verify=1`, device unreachable, legacy Recovery, or insufficient image evidence | `inconclusive` | Keep journal; re-read at the next [check](#when-a-pending-record-is-checked) |

A legacy bundle journal (`formatVersion` 2) comes from an app that installed an application image and a separate UI resource package. Only resource evidence can confirm it. While the device still reports that evidence, a record it cannot conclude, such as one awaiting restart, must be reconciled with compatible software before ROM migration. Single-image firmware reports none, so no later observation can answer. The read that gives that verdict archives the record, writes nothing to the device and records no success: the page shows only the outcome of the normal version check, and installs are admitted. An explicit reconcile command returns the result as unknown. If archiving fails, the record stays, installs stay blocked, and the update snapshot and one `update` error line per record carry the file-system error. Without the verdict the record stays and both Retry and `ota reset-failed` are refused: before the device has been read, while it is unreachable or still settling, and while it can still answer.

### When a pending record is checked

A pending record, for the Screen (P4), the controller (TX) or the receiver (RX), is read against the device each time the physical Screen gets a new ready binding ([`ScreenFirmwareReconnectCoordinator`](../../../Sources/SlashVibeApplication/FirmwareUpdate/ScreenFirmwareReconnectCoordinator.swift)), when the firmware page opens or is refreshed, before a batch installs, and on an engineering status query. No pending record means no device read. A batch or another firmware operation that holds the Screen at that moment takes precedence.

New firmware verifies itself for up to 20 s after its first boot before it confirms or rolls back. A check on a new binding that leaves the outcome unknown is therefore repeated every 3 s, up to 8 more times, while that binding lasts. A newer binding starts over without waiting for the older one's repeats. While voice is busy, this check neither reads nor restarts the Screen; it waits, without using up its repeats. It waits the same way while another firmware operation holds the Screen, and reads once that operation has ended. Voice that starts during a check holds [the restart](#when-a-pending-record-is-checked) that check would send; the repeats send it once voice is idle. A check that still cannot conclude waits for the next binding or for the page.

A TX or RX result may only be read from the device the image went into; read from another set, it would conclude and clear the first one's record. The Screen is told apart by its USB serial string, when that is the twelve upper-case hex digits current firmware derives from the factory MAC; a fixed string that some firmware reports is shared by many units and counts as none. Every ready Screen's connection state carries it, and an RX record stores the one the update went through, which also stands for the receiver inside. The check reads the physical Screen's own state, also while the simulated device holds the endpoint. The controller reports no identity of its own, so a swapped controller cannot be noticed. Nothing logs the identity or adds it to copied diagnostics; the serial port path can contain the same string, and debug builds log the path with connection states.

| Pending record and connected Screen | What happens |
| --- | --- |
| RX record naming the ready Screen | Read and concluded as below |
| RX record naming a Screen, none ready | Result unknown; read at a later check |
| Any TX record; an RX record naming no Screen (written by an earlier version, or none could be read at installation); a ready Screen that is another one or reports no identifying serial | Nothing is read. The record is left to the user |

A record left to the user is a failed task on the [failure page](#failure-diagnostics), titled as an unconfirmed update. It stays, and every install is refused, until the user ends the task with Retry or `reset-failed`; opening the page, a reconnect and automatic checks never archive it. Once it is archived, a check reads the versions and offers what they call for. So a controller update that ends unconfirmed, and a record written by an earlier version, take one Retry. Connecting the Screen an RX record names lets that record conclude by itself.

[`MicFirmwareActivationCheck`](../../../Sources/SlashVibeApplication/FirmwareUpdate/MicFirmwareActivationCheck.swift) reads the receiver with light queries only: nothing is written to the device and the Screen keeps its display session. It does not depend on the controller. It waits for one revision to hold, idle and non-zero, for 12 s:

| What holds | Result |
| --- | --- |
| The record's `revision` | Resolve journal; done |
| Another `revision` | Resolve journal; report the update as failed; it can be retried |
| Nothing: query error, `revision=0`, a non-idle state, voice busy, or the Screen not ready or on a new connection | Keep journal; the result stays unknown, with the reason in the diagnostic |

A record that cannot be cleared, after either conclusion or at the end of an installation, leaves the result unknown, never failed or succeeded; an `update` error line carries the file-system error and the next check reads it again.

The 12 s must start within 5 s of the check, so a check takes about 17 s at most, plus the time of a last query that is still waiting for its own timeout. Voice stops the reads whatever asked for the check. It is asked before every read and again before a result is accepted, and the result counts only if the named Screen is still on the connection it was on before the first read. While it runs, a status query made meanwhile waits for the same conclusion; other TX/RX operations, installs and `reset-failed` are refused as busy.

Restart budget: besides the restart that follows END, one pending record gets at most two more, counted over every check until the app quits, so automatic checks cannot keep restarting a device that never boots the new image. An attempt counts even when it then fails, as a rebooting Screen often makes it, unless it is known that nothing was written: the Screen not ready, maintenance active, another restart in progress, or not one byte of the request written to the serial port. A partly written request, a request that gets no answer, a port that reports no byte count and a lost link to the device helper all count. Each counted attempt and the exhausted budget leave an `update` line in the log.

None of these restarts is sent while voice is busy, whatever asked for the check: voice is asked again right before the restart. A held restart is not counted and leaves an `update` line. The record stays pending; the reconnect check's repeats, the next binding or the next opening or refresh of the page sends it.

A restart that a read asks for goes only to the connection that was read. That is checked where the request is written: if the Screen reconnected meanwhile, not one byte is sent. A write that ends before its first byte for another reason (given up, timed out, failed or closed port) is treated the same: it is not counted, an `update` line records it, and the Screen is read again first. `ota restart`, typed by a person, goes to the connection the Screen is on at that moment.

The restart that follows END reads the Screen first, on the new connection the released update session leaves, and is sent only while that read shows `awaitingRestart`. Any other verdict sends nothing and is left to the reads that follow. A Screen that cannot be read or is not ready, and busy voice, are tried again every 500 ms, 120 times at most; then the install reports an unknown outcome and the record waits for a later check.

Boundaries:
- **Corrupted journals.** On P4 refresh, an unreadable `screen-activation.json` is archived verbatim into `Archived/` and shown as an unknown earlier result, so the user can retry. An unreadable `mic-activation.json` returns an error, shown the same way, until Retry or `reset-failed` archives it.
- **Archive trace.** Every archived journal leaves an `update` warning in the log with the original and archived file names, the image version for a readable Screen record, the reasons when the app archived it by itself, and that archiving confirms no result.
- **TX/RX proof ceiling.** TX and RX expose no running-image digest; confirmation proves only a stable `revision` match. The controller exposes no identity either.
- **Mid-batch recovery.** Already completed targets are not reflashed on retry; incomplete targets retry according to live observation. Offline devices retain pending journals because local records cannot prove a slot switch.

## Failure diagnostics

Failure UI targets developers: one screenshot must identify the target, stage, exact error, device text, and log lookup key. Success UI stays a single localized sentence for the user.

`FirmwareFailureDiagnosticsBuilder` formats a fixed-order copyable block on failure ([implementation](../../../Sources/SlashVibeApp/Features/Settings/Device/FirmwareFailureDiagnostics.swift)):

| Field | Source | When absent |
| --- | --- | --- |
| `stage` | `currentTarget` + `workflow.phase` + `device.phase` | Always shown; missing target or device phase prints `none` |
| `error` | First unique `String(reflecting: error)` (falls back to `description`) | Always shown |
| `cause` | Second unique `diagnostic` (separates verdict from transport root cause) | Line omitted |
| `device` | Payload extracted from `deviceRejected("…")` (`0x81` code/reason or bridge state) | Line omitted |
| `operation` | `currentUpdate.operationID ?? workflow.operationID` | Line omitted |
| `target` | Partition, `productID`, version, `revision`, 8-char SHA-256 prefix, byte count | Line omitted |
| `running` | P4 partition/app/version/health or TX/RX bridge observation (missing subfields print `unknown`) | Line omitted |
| `app` | App version, channel, macOS version (`FirmwareDiagnosticsHost`), and ISO-8601 timestamp | Always shown |

- `ScreenFirmwareUpdateFailure` stores optional `diagnostic` (`String(reflecting: error)` as a stable grep key; `localizedDescription` serves user-facing messages). Screen, per-target, workflow snapshots, and `slashvibe-device-bridge` wire DTOs share this type, so CLI JSON exposes the same `failure.diagnostic` value.
- An earlier record that cannot be read uses the failure page, but its title and conclusion say the previous update could not be confirmed. An `activationUnverifiable` result reaches that page only when `ota workflow-reconcile` asked for it. A TX/RX [record left to the user](#when-a-pending-record-is-checked) uses it too: `error` is `activationUnattributable` with the reason.
- Pending commits (`outcomeUnknown`) and confirmed failures (`failed`) are rendered separately; see [firmware page states and buttons](update-distribution.md#firmware-page-states-and-buttons).
- User-facing copy states only verified conclusions without guessing causes; the technical block stays untranslated and untruncated.

## Manual commands

Run the `slashvibe-device-bridge` binary from the same build as the running app while the app is active and connected to the Screen. For a ROM installation or migration, see the [Screen V6 ROM flashing guide](https://github.com/SlashVibeTeam/SlashVibe_Screen/blob/main/docs/development/rom_flash_v6.md).

Settings starts staged batches; engineering commands observe, cancel waiting, reconcile, or reset a failed batch. Explicit `--target` `preflight` and `install` commands always require an absolute `--image` path because the app carries no fallback firmware ([control handler](../../../Sources/SlashVibeApplication/FirmwareUpdate/ScreenFirmwareUpdateControlHandler.swift)).

```sh
HELPER=./dist/SlashVibe.app/Contents/Resources/Helpers/slashvibe-device-bridge

"$HELPER" ota workflow-status    # batch progress and completed/skipped targets
"$HELPER" ota cancel-waiting     # valid only while waiting for TX enumeration
"$HELPER" ota workflow-reconcile # verify pending target, then resume same-session batch
"$HELPER" ota reset-failed       # end failed task locally: archive journal and allow retry

# Single-target inspection, preflight, and post-END reconciliation
"$HELPER" ota inspect --target tx
"$HELPER" ota preflight --target tx --image /absolute/file.bin
"$HELPER" ota reconcile --target tx
```

- **Arguments.** For TX and RX, omitting `--manifest` looks up `<image>.manifest.json` and fails if absent. P4 also needs a sidecar containing `sha256` and `layout_sha256`. Start an install only after preflight succeeds.
- **`ota txusb`.** Borrows the CDC maintenance reservation over `screen-ota.sock`, sends `SVDBG:TXUSB STATUS` to wake P4's lazy USB Host, waits 3 seconds, then sends `SVDBG:TXUSB STATUS` and `SVDBG:TXUSB TEST`, finishing on a `SVDBG:TXUSB TEST ` line or `start=0` (8-second overall timeout) without flashing or restarting P4. `ok: true` reports only that the diagnostic exchange completed; judge TX readiness from `state`, `usb_now`, `enum`, `protocol`, and `cdc` in `diagnostics`, and treat `ESP_ERR_NOT_SUPPORTED` as an unsupported probe rather than an unplugged controller.
- **Reconciliation and reset.** Single-target `ota reconcile --target <p4|tx|rx>` reads live device state against the existing journal without retransmitting or replaying END. `reconcile --target rx` is refused, and the record kept, when the record names another Screen than the connected one; for a TX record, or an RX record naming no Screen, the person asked and the version decides. `workflow-reconcile` applies only to a result shown as unknown, not to a [record left to the user](#when-a-pending-record-is-checked). `reset-failed` moves pending journals verbatim into `Archived/` in the same directory without sending BEGIN, END, or restart and without recording success. It is refused while maintenance is in progress or a TX/RX record is being read, and for a legacy bundle journal, which only a [device observation](#observation-driven-convergence) ends. The Screen's (P4) own record assumes one device set per Mac: after an app restart it is verified directly through P4 without identity confirmation.
- **Control socket and constraints.** Commands talk to the app's private `screen-ota.sock`, enforcing peer UID, request ID, response size, and timeout checks. Workflow commands reject target and path flags and return `workflowSnapshot`; explicit `--target` commands return `deviceSnapshot`. Errors return JSON and a non-zero exit code; exiting the CLI does not cancel an accepted request. Because a maintenance reservation degrades the regular HostLink binding, connection health during installation follows maintenance disconnect events and write ownership rather than regular HostLink readiness. If macOS blocks a dev build from reading Desktop paths, copy the image and matching manifest into `~/Library/Application Support/SlashVibe/FirmwareUpdate/` first.

## Shipping mode and device inspection

While the app is running, `slashvibe-device-bridge` talks to the app's private `screen-debug.sock`, reusing the app-owned CDC link:

```sh
slashvibe-device-bridge debug screen version
slashvibe-device-bridge debug screen health
slashvibe-device-bridge debug screen inspect
slashvibe-device-bridge debug screen shipping <query|arm|cancel|status>
```

### Shipping mode

Shipping commands use P4's address 4 `SVDBG:TXUSB SHIP_*` text interface rather than an address 1 business frame. `status` passively reads P4's current record without waiting for TX; `query`, `arm`, and `cancel` first wait for TX USB READY. Acceptance requires `SVDBG:TXUSB SHIP queued=1 op=<n> result=ESP_OK confirmed=0`, followed by polling `SVDBG:TXUSB SHIP_STATUS` every 100 ms (3-second per-command timeout, 4-second total timeout) until `op` matches and `generation` advances to a terminal state. `arm` never auto-resends on timeout or disconnect; query status first, and physically remove TX from the powered dock after `ARMED` is confirmed.

Mac depends on these `SVDBG:TXUSB SHIP_STATUS` fields (update `TXShippingCommandTests` alongside any change):

| Field | Parsed values | Mac rule |
| --- | --- | --- |
| `op` | `0` query, `1` arm, `2` cancel | Must match the issued command |
| `outcome` | `0...6` (`1`/`2` pending, `3` done, `4` timeout) | Only `3` completes; `4` times out; others fail |
| `state` | `0` NORMAL, `1` ARMED, `2`, `255` none | `arm` requires `1`; `cancel` requires `0` and `guarded=0` |
| `result` | `0...4`, `255` none | Only `0` completes |
| `pending` / `confirmed` / `guarded` | `0` or `1` | Completion requires `confirmed=1, pending=0, outcome=3, result=0` |
| `generation` | `UInt32` | Must differ from pre-command generation |

- Only `shipping arm` checks that no Screen firmware activation journal is pending; `status`, `query`, and `cancel` remain available when Screen activation is unresolved.
- TX/RX OTA queries and shipping gate checks work before wired pairing. A `pending` or `guarded` state blocks maintenance without auto-cancelling shipping. Only an explicit `SVDBG:TXUSB usage=` reply means shipping is unsupported; timeouts and malformed replies block maintenance. P4's in-memory record after a P4 reboot does not prove TX's persistent shipping state.

### Version, health, and full device inspection

- **`debug screen version`.** Sends one `diag.firmware.read` control request on address 2 and returns the running version string (supported by both the normal app and standalone Recovery).
- **`debug screen health`.** Sends one `maint.ota.inspect` control request on address 2, sends no address 4 text, and triggers neither OTA reconciliation nor recovery-banner dismissal. `ScreenFirmwareHealthSnapshot.isValid` checks `state == "valid" && !pendingVerify` and does not replace full OTA activation gates.
- **Full inspection (`inspectCurrentDevice` / `debug screen inspect`).** Requests `maint.ota.inspect` and `diag.firmware.read` on address 2 for app name, version, partitions, health, and ELF SHA-256. Normal app sessions also send an address 4 text batch (`SVDBG:STATUS OTA` first, `SVDBG:ID` closes the batch). Standalone Recovery registers only address 2 control methods, so inspection sends no text. Replies match by request ID; timeouts, error replies, or contract mismatches fail explicitly.

## Related

- Related: [[modules/Device/update-distribution]]
- Related: [[modules/Device/overview]]
