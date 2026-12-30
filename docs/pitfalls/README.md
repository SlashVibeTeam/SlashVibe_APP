# Diagnosing recurring failures

## Reading order

Find the symptom below, then use the entry's clues to check whether the failure has the same cause. Its rules describe how to avoid a recurrence. For the expected behavior, return to the [module guide](../modules/README.md).

Before adding a page, check [when to write a pitfall](../governance.md#when-to-write-a-pitfall). Add a new symptom for an existing cause to the same entry.

## The app will not build or start

| Symptom | Check |
|---|---|
| A clean Xcode 27 build fails on a missing Swift header or module, but warm builds pass | [Undeclared target imports](xcode27-undeclared-import-dependency-cold-build.md) |
| A local build crashes in dyld, hangs on launch or ignores granted permissions, or a test run switches off the installed app's Accessibility | [Signing identity and launch method](local-signing-and-permissions.md) |
| No microphone prompt appears, even after a permission reset | [Hardened runtime entitlement](hardened-runtime-mic-entitlement.md) |

## A feature stops working

| Symptom | Check |
|---|---|
| The app signed out although nobody signed out | [Trace a sign-out](../modules/Auth/backend-auth.md#trace-a-sign-out) |
| Audio is empty, delayed or changes device after reconnect | [Capture format and device binding](mac-audio-capture.md) |
| Monitoring or the device link dies after resuming | [Interrupted streams](suspend-resume-silent-death.md) |
| Returning from a plugin leaves the simulated Screen black | [Missing built-in frame](simulator-builtin-screen-blank-after-source-switch.md) |
| Claude Desktop sessions disappear for some login types | [Separate data directories](claude-desktop-userdata-fork.md) |
| The same session appears twice during discovery | [Overlapping reads across a suspension](actor-double-discovery-across-await.md) |
| The first socket message goes missing despite a successful relay exit | [Socket creation and readiness](socket-file-before-listen.md) |

## The interface or diagnostics look wrong

| Symptom | Check |
|---|---|
| Clicking the Dock icon does nothing or returning from the browser flashes the window | [Main window reopening](../modules/App/application-shell.md#diagnosing-a-missed-reopen-or-a-focus-flash) |
| The UI keeps its previous language or uses the system language | [String Catalog lookup](string-catalog-locale-lookup.md) |
| Long translations shift the layout or overflow a narrow window | [Fixed SwiftUI frames](swiftui-frame-overflow-shifts-layout.md) |
| A standing scroll bar or empty gutter appears only with a mouse or "Show scroll bars: Always" | [Scroll indicator variants](swiftui-scroll-indicator-variants-differ.md) |
| Wide waveforms blur around 512 pixels | [Canvas tiling](swiftui-canvas-fill-subpath-tile-artifact.md) |
| Process CPU is far too low on Apple Silicon | [Mach tick units](proc-pid-rusage-mach-tick-units.md) |
| Log commands fail or omit expected entries | [Unified logging](unified-log-cli-quirks.md) |

## Tests hang, crash or disagree

| Symptom | Check |
|---|---|
| ChatGPT delays an approval with no Screen attached | [Offline approval handoff](codex-screen-offline.md) |
| Screen can approve a Codex command in tests but the terminal still asks in everyday use | [Codex CLI and daemon ownership](codex-cli-daemon-ownership.md) |
| A child-process test passes alone but stalls the suite at zero CPU | [Waiting for process exit](swift-concurrency-wait-until-exit-hang.md) |
| A timeout never returns when an event fails to arrive | [Unstructured tasks inside a task group](task-group-timeout-hangs-on-unstructured-task.md) |
| A concurrent run changes the result or points to the wrong process | [Process identity across runs](process-matched-by-shape.md) |
| A buffer operation traps on macOS 26 but passes on 27 | [Shared Foundation Data storage](data-remove-first-empty-shared-storage-trap.md) |
| An end-to-end step regresses after a rebase despite green suites | [Changes lost during conflict resolution](conflict-resolved-by-one-side-drops-lines.md) |
