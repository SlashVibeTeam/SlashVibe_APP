# Mac app

The main window, menu bar and overlays show the same underlying work. Closing a window and quitting the app have different effects.

## Responsibilities

The shell runs one app instance and routes launches and navigation. It connects settings and services to the windows and panels that use them.

## Core Contract

Setup progress, window visibility and the lifetime of the app change independently. A user can finish setup, close the window and still dictate from the menu bar.

### First launch and return

| Situation | User-visible behavior |
|---|---|
| First preparation, signed out | The account page comes first. Signing in advances it. Next asks for confirmation before continuing signed out. Back from preparation can reopen a skipped account page. |
| Permission page left during setup | The agents page shows every supported agent as a lineup of icons. Selecting one connects it as Settings does, and a failure or a pending Codex trust is told under the lineup. Next works with nothing selected and asks for no confirmation. The page never advances by itself. A saved checkpoint past preparation resumes its lesson without this page. |
| Back on the agents page | Return to the permission page. If that page would continue again at once, reopen a skipped account page instead, or keep Back disabled. |
| Screen Recording granted during setup | Save progress across the required relaunch, including whether the account page was passed. Accessibility alone does not require a restart. |
| Onboarding finished or skipped | Open the workbench even when signed out. Rerunning the tutorial is distinct from a first install. |
| A lesson lacks prerequisites | Next remains available. Explain what is missing and pause only the affected practice. Reconnection takes priority over a permission notice. |

Voice practice previews text inside the tutorial without pasting into another app. All practice needs a ready device. Voice practice also needs microphone permission. Accessibility limits jumps and text insertion. Screen Recording adds context. Neither blocks practice. First-run connection confirmation requires verified communication (a battery reading) on physical hardware. A ready simulator has no battery to verify.

See [permissions](permissions.md) for prompts and [persistent state](persistent-state.md) for checkpoints and isolated test preferences. Verify permission behavior with the bundled app. [Onboarding tests](../../../Tests/SlashVibeTests/Onboarding/) cover gating and recovery.

### Closing, returning and quitting

Closing the main window keeps services available in the menu bar. A dictation overlay can appear without bringing the main window forward. [Window and process behavior](application-shell.md) explains when work ends and how a relaunch preserves setup.

### View state and observation

The dashboard, menu bar and overlays each show the relevant part of the same business state. A coordinator publishes one coherent change. Keep network, disk and diagnostics off the layout path. Defer changes that would trigger synchronous layout again. Share infrequent updates globally and observe fast changes only where displayed.

For example, completing a dictation can change both [history](../VoiceInput/dictation-records.md) and [monthly statistics](usage-stats-system.md). They measure different things even on the same dashboard.

## Working on the Mac app

- For window behavior and appearance, follow the [design system](design-system.md) and [Debug hot reload guide](debug-ui-hot-reload.md).
- See [problem reports](problem-report.md) for what users can preview and send to support.
- For shared state, read [state and data flow](../../architecture/state-and-data-flow.md) and the [composition root rules](../../architecture/layer-guidance.md#7-composition-root-rules). Assemble services once. Production and tests share the monitoring and display assembly.
- Settings and credentials use the shared preference domain. [End-to-end tests](../AgentMonitoring/end-to-end-testing.md) can isolate preferences and device input.
