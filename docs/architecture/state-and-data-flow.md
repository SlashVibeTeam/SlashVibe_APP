# State and data flow

An Application coordinator owns each business decision. Closing a view ends its observation. Monitoring, persistence and session settlement follow their own lifetimes. See [ADR 0014](../adr/0014-host-state-ownership-and-isolation.md).

## Business truth

- Runtime business truth lives in **Application coordinators**, not in SwiftUI views or Infrastructure adapters. The decision and its reasons are in [ADR 0001](../adr/0001-macos-app-as-business-source.md).
- Cross-module callers do not bypass a coordinator: state changes come from events, protocol callbacks, or the coordinator's public methods.
- A coordinator is injected what it does not control and constructs what it owns ([Testability](testability.md)).

## One mutation, one publish

Commit one complete value per logical change. Register and deliver initial state in a consistent order. A new observer gets the current value or a newer one. Slow views may skip intermediate snapshots if they catch up to the latest. Unsubscribing one observer leaves other observers and the producer running.

Consume the supplied value. Compare successive values explicitly when needed. Business decisions cannot depend on property readback during `willSet`, nested notifications, callback order or redraw timing. Distinguish unknown from zero. A failed read follows the feature's recovery policy, including whether it may retain the last successful value.

A release, approval, paste or completion is a one-time action. Reopening a view cannot repeat it. The owner accepts, rejects or recovers reliable actions independently of view subscriptions.

Two Swift implementations serve this contract.

- **`@Published` snapshot on a `@MainActor` coordinator** (`ObservableObject`): App-layer stores subscribe directly. Reference: `VoiceSessionCoordinator.snapshot`.
- **Subscription method on an actor coordinator**: `makeSnapshotStream()` returns a fresh `AsyncStream` per call, replays the latest snapshot, and fans out each publish; the fan-out rules are in [layer guidance, Stream shape](layer-guidance.md#stream-shape). References: `AgentMonitorCoordinator`, `AgentQuotaCoordinator`, `DeviceFirmwareWorkflowCoordinator`.

In both forms, a high-frequency signal that is not business state, such as the audio level, uses a separate channel and stays out of the snapshot. An App-layer screen model only projects the snapshot into view state; the screen-model contract is in [SlashVibeApp overview](../modules/App/overview.md#view-state-and-observation).

## Effects do not block the publish

Reduce a mutation to its new state, run the effects it requests, then publish once: a slow effect never delays a publish that is not waiting on it, and subscribers never see a half-applied mutation. Reference: `AgentMonitorCoordinator.ingest` reduces a whole batch, awaits `executeEffects`, then calls `publishSnapshot`.

In App, where a publish can trigger SwiftUI layout, an effect must not synchronously cascade observable updates through the layout path; [SlashVibeApp overview](../modules/App/overview.md#view-state-and-observation) covers `Task { @MainActor in ... }` deferral and which stores `AppServices` forwards.

## Flows are re-entrant and recoverable

A business flow with several steps survives interruption without a restart.

- A flow whose effect is **irreversible across restarts** records its intent durably before the effect; every other flow converges from what it observes. Both converge after an interruption from the device, the journal, or the file, never from memory of the earlier attempt.
- Every non-terminal state has an exit: complete, cancel, time out, or reconcile.
- Stale work is discarded by a generation or identity check taken before an `await` and validated after it ([layer guidance, section 6](layer-guidance.md#6-concurrency-and-task-lifecycle)), so a superseded attempt cannot write back old state.
- A component behind a suspend/resume gate is usable again once the gate reopens; the stream rules are in [layer guidance, Stream shape](layer-guidance.md#stream-shape).

Two references: the device firmware update workflow writes an activation journal before END, refuses any further install while the journal is pending, and reconciles the pending target from what the device reports ([Device firmware update](../modules/Device/device-firmware-update.md)). Agent Monitor writeback records no intent: `CodexDaemonIngress` bumps a generation on every activate and deactivate, drops work whose epoch no longer matches, and rebuilds pending approvals from the coordinator's latest snapshot and the daemon event stream.

## Where to check a delayed decision

| Scenario | What must hold | Reference implementation | Regression tests |
|---|---|---|---|
| [UI admission for a gesture](../modules/Device/links/controller-input-interface.md#tutorial-and-diagnostics) | Preserve device timing and input order. Start only while the press and grant remain valid. | [ScreenVoiceInputCoordinator.Press](../../Sources/SlashVibeApplication/Voice/ScreenVoiceInputCoordinator.swift) | [Release while the UI is busy](../../Tests/SlashVibeLogicTests/Device/EmbeddedSystemIntegration/Integration/ScreenCaptureControlTests.swift) |
| [Shared configuration](../modules/AgentMonitoring/design/mechanisms.md#hook-installation) | One writer checks consent for the whole update. A later removal takes precedence. | [HookInstaller.maintainHooks](../../Sources/SlashVibeInfrastructure/AgentMonitoring/Hooks/HookHealthInspector.swift) | [Revoked repair after uninstall](../../Tests/SlashVibeLogicTests/App/AgentMonitor/HookInstallerTests.swift) |
| [File export](../modules/VoiceInput/dictation-records.md#retention-and-storage-compatibility) | Recheck the selected record after confirmation. Replace the destination only with a complete copy. | [SQLiteDictationRecordStore.exportAudio](../../Sources/SlashVibeInfrastructure/Records/SQLiteDictationRecordStore.swift) | [Interrupted overwrite](../../Tests/SlashVibeLogicTests/App/Records/SQLiteDictationRecordStoreTests.swift) |
| [Optional context](../modules/VoiceInput/scene-routing.md#window-freezing-and-ocr) | Keep the original target and deadline. A late result can rule out the target but cannot replace it or delay recognition. | [FocusedWindowBinder.bind](../../Sources/SlashVibeInfrastructure/Voice/SceneRouting/FrozenWindow.swift) | [Delayed window hit test](../../Tests/SlashVibeLogicTests/App/Voice/SceneRouting/Integration/FrozenDictationContextTests.swift) |

## Related

- Related: [[adr/0001-macos-app-as-business-source]]
- Related: [[architecture/layer-guidance]]
- Related: [[architecture/testability]]
- Related: [[modules/App/overview]]
- Implemented by: `Sources/SlashVibeApplication/AgentMonitoring/AgentMonitorCoordinator.swift`
- Implemented by: `Sources/SlashVibeApplication/Stats/AgentQuotaCoordinator.swift`
- Implemented by: `Sources/SlashVibeApplication/AgentMonitoring/Writeback/CodexDaemonIngress.swift`
- Implemented by: `Sources/SlashVibeApplication/FirmwareUpdate/DeviceFirmwareWorkflowCoordinator.swift`
