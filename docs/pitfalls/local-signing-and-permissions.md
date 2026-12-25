# Team signing, launch method, and macOS permissions

## Symptom

- Microphone, Accessibility, or Input Monitoring appears granted in System Settings, yet global shortcuts, focused text insertion, or recording behaves as if permission were missing.
- Running the bare executable `.app/Contents/MacOS/SlashVibeApp` directly from a terminal or IDE hangs when binding the device microphone: logs stop at `UAC capture selecting device …` and never reach `capture device bound`.
- The installed app loses Accessibility after a hosted test run: System Settings shows it switched off, and text insertion and global shortcuts stop working.
- A locally self-signed build (`--local-signing`) passes `codesign --verify` yet exits immediately on launch with `Library not loaded` or `code signature ... not valid for use in process`.

## Root cause

- **TCC binds permissions to the code signature's designated requirement (DR), not the bundle ID alone.** An Apple team certificate (`Apple Development` or `Developer ID Application`) anchors the DR to "Apple-issued certificate of the same class + bundle ID", so rebuilds, different machines, and CI re-signing keep existing grants. Only changing the bundle ID, certificate class (ad-hoc ↔ Apple Development ↔ Developer ID), or team requires re-authorization. An ad-hoc signature (`-`) usually pins the DR to a single CDHash, invalidating grants on every rebuild.
- **Builds that share a bundle ID and differ in signing take the grant from each other.** When a process does not satisfy the requirement recorded for its bundle ID, even a non-prompting `AXIsProcessTrusted()` check makes the system (`universalAccessAuthWarn`) rewrite the Accessibility record as denied, under the newcomer's requirement. A hosted test run launches a built `SlashVibe.app` as its test host, so an ad-hoc host under the shipped bundle ID revokes the installed app's grant. Such a host also uses the installed app's preferences domain.
- **Privacy grants follow the responsible process.** Launching the bare executable from a terminal, IDE, or shell makes that host app the responsible process, so SlashVibe's own TCC grants do not apply. When the host app has no microphone decision yet, binding an audio input device blocks waiting for a system verdict. Launching the `.app` bundle via `open` makes SlashVibe the responsible process.
- **Local self-signed certificates lack a `TeamIdentifier` and conflict with hardened runtime library validation.** The main app and its three helper targets enable hardened runtime. Without a `TeamIdentifier`, dyld rejects embedded frameworks at launch even when `codesign --verify` succeeds. Local test builds require `--local-signing`, which applies `Config/SlashVibe.local.entitlements` (`com.apple.security.cs.disable-library-validation`) to the main app only.

If the microphone prompt never appears and `TCC.db` has no microphone entry at all, the cause is a missing entitlement rather than signing; see [Hardened runtime missing audio-input entitlement](hardened-runtime-mic-entitlement.md).

## Clues

- Inspect signature integrity, team ID, DR, and hardened runtime flags (`TeamIdentifier=not set` means ad-hoc or local self-signed, suitable for local testing only):

```bash
codesign --verify --deep --strict --verbose=2 ./dist/SlashVibe.app
codesign -dv --verbose=4 ./dist/SlashVibe.app
codesign -d -r- ./dist/SlashVibe.app
```

- Check microphone attribution and decision for a launch (`AUTHREQ_SUBJECT` should show `ai.slashvibe.desktop`; `AUTHREQ_RESULT` with `authValue=2` means granted):

```bash
/usr/bin/log show --start "<launch-time>" --style compact \
  --predicate 'process == "tccd" AND eventMessage CONTAINS "kTCCServiceMicrophone"'
```

- When Accessibility switches itself off, look in the `tccd` log for `Update Access Record: kTCCServiceAccessibility for ai.slashvibe.desktop to Denied (System Set)`, after `Failed to match existing code requirement`. These are info-level entries kept only for minutes, so stream the log while reproducing:

```bash
/usr/bin/log stream --level info --style compact --predicate 'process == "tccd"'
```

- Treat `codesign --verify` as insufficient for `--local-signing` builds: launch the `.app` bundle and check for new dyld crash reports.

## Rules

- Always launch through the `.app` bundle when testing permissions or device audio: `open ./dist/SlashVibe.app` (pass environment variables with `open --env NAME=value ./dist/SlashVibe.app`).
- Verify permission inheritance from the built app's `codesign -d -r-` output rather than inferring from project settings.
- When permissions get stuck, reset TCC by bundle ID and relaunch, or run `./Scripts/dev/reset_first_launch.sh --tcc` to simulate a fresh install:

```bash
tccutil reset Microphone ai.slashvibe.desktop
tccutil reset Accessibility ai.slashvibe.desktop
tccutil reset ListenEvent ai.slashvibe.desktop
```

- Give a build that runs beside the installed app its own bundle ID unless it satisfies the same requirement. The test runners apply `Config/TestHost.xcconfig`, which builds the test host as `ai.slashvibe.desktop.testhost` (listed as "SlashVibe Test Host"). Hosted tests run from the Xcode IDE do not get it, so run them through the runners.
- On machines without a development team, the test runners sign the hosted-test app ad-hoc themselves (the choice is printed at startup). For local self-signed smoke builds pass `--local-signing` explicitly (kept disabled for distribution and notarization). Such a build carries the shipped bundle ID, so switching back to Apple team signing requires one re-authorization.
- Certificate setup, build flags, and notarization steps live in [Scripts/README.md](../../Scripts/README.md); the full permissions inventory lives in [permissions.md](../modules/App/permissions.md).

## Related

- Related: [[pitfalls/hardened-runtime-mic-entitlement]]
- Related: [[modules/App/permissions]]
- Related: [[modules/App/persistent-state]]
- Related: [[modules/Device/overview#Device bridge]]
- Implemented by: `Config/TestHost.xcconfig`
- Implemented by: `Scripts/build/build_app.sh`
- Implemented by: `Scripts/dev/reset_first_launch.sh`
