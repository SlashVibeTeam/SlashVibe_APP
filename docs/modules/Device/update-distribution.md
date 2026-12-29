# Software and firmware updates

The manifest decides what is pending. **Only connected, pending targets can be staged.** Offline targets retain their reminder. The [installer](device-firmware-update.md#installation-order-and-connection-conditions) rechecks each device before writing.

## Check gates

Background checks run every 24 hours after onboarding on signed-in official builds. Sign-out stops scheduled checks and lets active device writes finish. A late launch or check result cannot restart the timer or replace a newer result. Cancelling a check restores the previous state and allows another check. Background firmware planning uses local records without opening a maintenance session.

Settings reconciles any previous workflow first. Fetch the manifest before probing. If unavailable, show that online checks failed and skip local files and probes. Yield to active recording. Lightweight probes leave the display running.

- A disconnected Screen prevents peripheral probing. With a Screen, distinguish disconnected, unknown version and known version. TX enumeration may take five seconds. RX presence is independent.
- Show only live versions as current and remote versions as targets. A missing Screen version or zero peripheral revision is unknown. Probing never overwrites installation records.

## Manifest and version judgment

[Authenticated](../Auth/backend-auth.md) `POST /app/v1/update/check` takes build channel and app version. Software eligibility depends on version and `minMacOS`. Packages come from `download.slashvibe.ai`.

| Question | Rule |
|---|---|
| Which firmware? | Compare only declared targets in the first `deviceSets` entry. No set means current. An omitted controller is valid. |
| Which version? | Prefer live evidence, then the last successful install. Discard corrupt records. Missing or lower versions are pending. Equal or newer versions are skipped. |
| How to compare? | Screen uses three unsigned 16-bit segments. Controller and receiver use four unsigned bytes, major first. Compare independently. `requiresTxVersion` does not gate installation. |
| Unsupported Screen layout? | Require a supported `layout_sha256` and one app image. Report incompatible layouts. Peripherals can proceed independently if the Screen supports their workflow. |
| App too old? | Require `minAppVersion` only when there are pending targets. Offer the software update first. |

## Settings page entry and download

Enable **Update now** only while idle with a real Screen and at least one online pending target. Reject duplicate submissions. Hold exclusive firmware activity from staging through the install outcome. Stage exactly the selected targets with their [verification metadata](device-firmware-update.md).

### Withdrawal window

Before downloading each package, fetch the manifest again. The same URL and SHA-256 must still be listed. Fail closed if revalidation fails. Cache by digest, resume partial downloads and verify SHA-256 before accepting a file.

## Firmware page states and buttons

**Refresh device status** and **Retry** show the checking state at once, over a failed or pending result too, while any pending record is read again. A second press starts no other check.

| Situation | Safe next step |
|---|---|
| Network or server error during download | Retry download. Withdrawal, checksum mismatch or rejected layout requires a fresh check. |
| Installing | Download and installation each occupy half the progress range. Cancel only while waiting for controller enumeration. |
| Restart or verification pending | Close or reconnect and recheck. Reconcile the journal against device facts. Once it concludes without the user, as done or as failed, the page reads the versions again, whatever verdict it held; a failure stays on screen during that check. |
| Failed | Offer diagnostics if available. Retry ends the task, rechecks the plan and requires fresh user confirmation before writing. It ends only a failure already on screen: one that the recheck itself discovers is shown first. |
| Earlier record unreadable, or a TX/RX record [left to the user](device-firmware-update.md#when-a-pending-record-is-checked) | The failure page, titled as an unconfirmed update. Retry ends the task, rechecks and writes nothing to the device. If the Screen an RX record names comes back, the record concludes by itself and the page reads the versions again. A Screen record the device [can never answer for](device-firmware-update.md#observation-driven-convergence) shows no page of its own. |
| Successful batch | Record completed targets only. Recompute against the latest manifest and identify skipped targets. |

## Software updates and reminders

Software takes priority. Hide the badge and suppress firmware prompts while software installs or awaits restart. Offer restart after replacement or reveal the installer for manual installation.

Remind once per newly available software version or firmware set ID. Dismissal leaves pending updates visible. The attention dot requires an actionable update, so firmware requires a real Screen. When services are inactive, hide the badge.
