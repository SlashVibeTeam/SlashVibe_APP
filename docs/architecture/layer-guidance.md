# Layer isolation and architecture rules

Every target in SlashVibe owns one layer of responsibility and imports only the layers below it. When this document and `Scripts/checks/check-layer-boundaries.sh` conflict, the script prevails.

## Choosing an owner

For a dictation, the rule that selects a microphone belongs with the domain. The application runs the session, an adapter opens the microphone and the app presents the outcome. Start by locating the decision, then check which dependencies its owner may use.

### 1. Target dependency matrix

This table is the single copy of the dependency matrix; `Scripts/checks/check-layer-boundaries.sh` enforces it ([section 9](#9-boundary-check-script)). [Module-level design](../modules/README.md) maps user actions to their contracts.

| Target | Allowed imports | Owns | Forbidden |
|---|---|---|---|
| `SlashVibeDomain` | Foundation | Domain types, protocols, events, snapshots, config models (including device business schemas) | Any business target, UI/OS frameworks |
| `SlashVibeDeviceProtocols` | Foundation, `SlashVibeDomain` | Wire codecs (`USBHDLC/`) and cross-process contracts (`DeviceRuntimeIPC/`); contract scope is decided in [ADR 0010](../adr/0010-host-device-contract-separation.md) | Transport, business truth |
| `SlashVibeDeviceClient` | Foundation, `SlashVibeDomain`, `SlashVibeDeviceProtocols`, CryptoKit, Darwin, OSLog | Host-side device companion: IPC client, session driving, firmware artifact parsing, projection encoding, host-state feeding ([ADR 0010](../adr/0010-host-device-contract-separation.md)) | Host UI/OS frameworks, `SlashVibeDeviceRuntimeCore` |
| `SlashVibeDeviceBridge` | Foundation, Darwin | Device CLI tool ([ADR 0010](../adr/0010-host-device-contract-separation.md)) | Any business or device target, UI frameworks |
| `SlashVibeDeviceRuntime` | Foundation, `SlashVibeDeviceRuntimeCore`, `SlashVibeDomain`, `SlashVibeDeviceProtocols` | Entry point of the `slashvibe-device-runtime` subprocess ([ADR 0010](../adr/0010-host-device-contract-separation.md)) | — |
| `SlashVibeDeviceRuntimeCore` | Foundation, `SlashVibeDomain`, `SlashVibeDeviceProtocols`, OSLog, CryptoKit, Darwin, AppKit, CoreGraphics (`IOKit` allowlisted in [section 10](#10-import-allowlist)) | Device runtime core; host-side device code lives in the matching business-domain subdirectories of the host layers | Import by any production target except `SlashVibeDeviceRuntime` |
| `SlashVibeAgentBridge` | Foundation, Darwin | Standalone CLI target (`agent-hook-bridge`): stdin ↔ Unix socket relay for agent hooks | Any business or device target, UI frameworks |
| `SlashVibeInfrastructure` | Foundation, OS frameworks, `SlashVibeDomain`, `SlashVibeDeviceProtocols` | OS, network, and file I/O adapters | `SlashVibeApplication`, `SlashVibeApp`, `SlashVibeAgentBridge`, `SlashVibeDeviceClient`, `SlashVibeDeviceRuntimeCore`, UI state |
| `SlashVibeApplication` | Foundation, Combine, `SlashVibeDomain`, `SlashVibeDeviceProtocols` | Coordinators and runtime business truth (`Combine` is for `ObservableObject` / `@Published` only, never view layout) | `SlashVibeInfrastructure`, UI/OS frameworks (AppKit, SwiftUI, CoreGraphics, CoreBluetooth, AVFoundation, Network) |
| `SlashVibeApp` | All lower layers except `SlashVibeDeviceRuntimeCore`, plus AppKit and SwiftUI | SwiftUI shell and composition root | `SlashVibeDeviceRuntimeCore`, owning business truth |

- Xcode target dependencies match the table: `SlashVibeApplication` neither depends on nor links `SlashVibeInfrastructure`.
- Test targets may import host modules as needed, with `SlashVibeDeviceRuntimeCore` restricted to `Tests/SlashVibeTests/Device/` and `Tests/SlashVibeLogicTests/Device/`; test doubles prefer Domain protocols.

### 2. OS framework boundaries

Import checks enforce framework imports mechanically; review enforces the semantic boundary between Domain vocabulary and host-environment facts.

- OS-side behavior stays in Infrastructure, even when an Application coordinator triggers it through an injected closure. Keep default OS implementations (such as `CGEvent` synthesis) out of Application protocols and coordinators; inject the Infrastructure adapter from Composition (precedent: `CGEventInputAdapter` in `Sources/SlashVibeInfrastructure/PhysicalControls/`).
- Domain holds cross-platform business vocabulary; Infrastructure holds host-environment facts such as disk path layout (`AgentMonitorPaths`), build-time bundle endpoints (`BackendEndpointConfiguration`), and process start-time queries (`ProcessStartTime`).

## Crossing a boundary

The caller needs to know which action succeeded, which failed and whether the result still belongs to the current session. These requirements shape errors, ports, diagnostics and asynchronous work.

### 3. Domain error rules

Infrastructure translates external failures into typed Domain errors at the boundary; underlying error types stay inside Infrastructure.

- A port method that can fail throws the Domain error enum paired with its port (e.g. `SpeechCapabilitiesError`, `SpeechSessionStartError`, `AuthTokenError`).
- A resident observation stream reports recoverable failure in its own vocabulary, such as a `silent` probe result. Keep the next round possible and log the cause at the boundary. A single capture can end by throwing. The session owns the response to an interrupted [audio stream](../../Sources/SlashVibeDomain/Host/Voice/Audio.swift).
- Log the original error (`URLError`, HTTP status, decode or storage error) at the adapter catch point, then throw the domain error.
- Application maps domain errors to user-facing failures or copy (e.g. `SpeechFailure`) and never casts (`as?`) concrete adapter error types.
- Map session-invalidation errors (e.g. `AUTH_REFRESH_INVALID`) explicitly to "re-login required" rather than generic internal or connection errors.

### 4. Port ownership and naming

Cross-layer ports live in `SlashVibeDomain`; intra-layer interfaces stay in the layer that both implements and consumes them.

- Declare cross-layer ports (implemented in Infrastructure, consumed by Application or App) in `SlashVibeDomain`; a port that throws pairs with a domain error enum ([section 3](#3-domain-error-rules)).
- Keep intra-layer interfaces in their own layer and name them after their role; reserve the `Port` suffix for cross-layer ports (precedents in `SlashVibeApplication`: `CompletionNotifier`, `UserInputRouteDrain`).
- Naming principles, word order, and cross-layer contract suffixes (`Source`, `Port`, `Owner`, etc.) live in [Naming Principles](naming.md).

### 5. Logging and diagnostics injection

Application emits logs through an injected closure or diagnostics sink, keeping UI and adapter logging out of Application.

- `SlashVibeLog` lives in `SlashVibeInfrastructure`, so Application emits logs through an injected `logHandler` or diagnostics sink.
- Touch `MainActor` state only on the main thread; calling `MainActor.assumeIsolated` off the main thread is forbidden. Hop back with `Task { @MainActor in ... }` or inject a thread-safe sink.
- Infrastructure adapters write adapter-level logs internally and leave UI state publishing to Application and App.
- Treat the system log as public: every `SlashVibeLog` message is `.public` and may leave the machine with a problem report. Log outcomes, counts and error codes; never user content, third-party text (script or plugin output, server messages) or names.

### 6. Concurrency and task lifecycle

Every async boundary validates that its session or generation is still current before causing side effects, and every background task has one explicit owner.

- Use `withLock` or an actor in async contexts; calling `NSLock.lock()` / `unlock()` across suspension points is forbidden.
- Apply [ADR 0014](../adr/0014-host-state-ownership-and-isolation.md) to isolation. Keep pure values and wire contracts free of UI scheduling. Prefer immutable, Sendable snapshots across executors. Explain synchronous main-actor dependencies by the sequence they protect and what waits when the UI is busy.
- Revalidate identity, target and permission after external waits, including queued delivery. Keep validation and commitment together. Actor isolation permits re-entry and gives no FIFO guarantee across tasks. Serialize ordered actions at ingress, coalesce replaceable work explicitly and let stop, cancellation, replies and disconnect interrupt outstanding waits.
- Bind a request to its connection. Resolve it once across reply, timeout, cancellation and disconnect. Define when shutdown has drained or rejected pending work. Destruction alone cannot confirm a durable save or revocation.
- Advance the generation or close session resources on cancel, complete, or fail so stale tasks stop connecting and writing back state.
- Document the safety invariant on every `@unchecked Sendable` type.
- Give every watchdog or timer task a clear owner: who starts it, who cancels it, what expiry checks, and whether expiry advances the generation.

#### Time and overload

Measure intervals and deadlines with monotonic time. Keep wall time for persisted dates and external evidence. Specify whether sleep counts, how wake-up resumes and whether the next deadline follows the schedule or completion. Skip obsolete ticks without inventing observations. Preserve source staggering and isolate slow sources.

#### Stream shape

`AsyncStream` / `AsyncThrowingStream` is a single-consumer sequence: two concurrent `for await` loops split elements between them, and cancelling the consuming task terminates the stream so later `for await` loops receive nothing.

- Give each concurrent observer a fresh subscription. Replay current state only for state streams.
  - **Application snapshots** use [AsyncStreamFanout](../../Sources/SlashVibeApplication/Concurrency/AsyncStreamFanout.swift) when every subscriber needs the same latest value. The coordinator supplies the initial state, decides what changed and serializes each commit through publication. A new observer receives that state or a newer one. See [DeviceInitializationCoordinator](../../Sources/SlashVibeApplication/Initialization/DeviceInitializationCoordinator.swift) and the [subscription tests](../../Tests/SlashVibeLogicTests/Concurrency/AsyncStreamFanoutTests.swift).
  - **Actor-owned subscriptions** keep custom replay or explicit shutdown with the actor. For example, `AgentMonitorCoordinator` excludes timing samples from replay and `HomeStatsCoordinator` ends observation on shutdown.
  - **Synchronous callbacks** use the layer's own fan-out helper. Host targets cannot import `SlashVibeDeviceRuntimeCore` ([ADR 0010](../adr/0010-host-device-contract-separation.md)). Reuse `StreamFanout` in the runtime core, `DirectoryEventFanout` in Infrastructure, `AsyncStreamFanout` in Application and `DeviceRuntimeIPCStreamFanout` in DeviceClient.
  - **Per-subscriber state exception**: `FileTailPool` (`SlashVibeInfrastructure`) manages per-subscriber cursors directly. Justify any new exception against this precedent.
- Pass an explicit bounded `bufferingPolicy` on every fan-out subscription (`.bufferingNewest(1)` for state streams; a bounded size for event streams) so a stalled subscriber never causes unbounded memory growth.
- Specify a capacity or resource budget and overflow outcome. Ordered actions require delivery, explicit rejection or recovery. Preserve PCM and file increments in order and surface gaps as failures. Never make a live audio callback wait for storage, network, presentation or queue space. Define what drains on stop and what cancellation discards.
- Resume a gated consumer either by re-subscribing through the subscription method or by keeping one resident consumer and toggling the gate (references: `AgentMonitorBridgeIngress`, `AgentQuotaCoordinator`).
- Reuse the layer's fan-out helper instead of writing ad-hoc locked continuation tables inside owners. Never cancel a consuming task in `deactivate()` and re-iterate the same stored stream property in `activate()`, and never attach a second `for await` to a stored single-stream property.

## Assembling and checking the system

Choose the concrete dependencies at the edge. Then verify the assembled targets against the same import rules.

### 7. Composition root rules

`SlashVibeApp/Composition` creates and wires concrete dependencies; OS adapter behavior lives in Infrastructure and runtime business truth lives in Application.

- Only `SlashVibeApp/Composition` instantiates concrete Infrastructure adapters and injects them into Application.
- Injected closures (e.g. `returnKeyHandler`) are valid seams, provided OS behavior lives in Infrastructure (precedent: `CGEventInputAdapter`) and business decisions live in Application coordinators, leaving only mechanical translation in Composition (precedents: `DeviceTutorialCoordinator.devicePollPlan`, `ScreenTutorial.applyTutorialInputDiagnostics`).
- Use protocol ports for new cross-layer seams instead of adding more closure-bundle wrappers (such as `OnboardingVoicePreview`).
- Inject test seams through `init` rather than adding test-only branches in Application ([Testability](testability.md)).
- **Registered deviation**: `RuntimeActivationGate` and `AgentMonitoringRuntime` stay in Composition because each coordinates over a dozen concrete composition types whose port inversion costs more than it returns. Keep new runtime truth in Application rather than extending this deviation.

### 8. Domain directory conventions

`Sources/SlashVibeDomain/` is organized by facing side first, business capability second:

- `Host/` — vocabulary the Mac side owns; it remains meaningful without a device connected.
- `Device/` — vocabulary for the device side and the link to it; it has no meaning without the device.
- `Shared/` — foundational vocabulary both sides use (e.g. `LogLevel`).

`Host` and `Device` name the side a type faces, not the machine its code runs on: `SlashVibeDeviceRuntimeCore` runs in a host subprocess but faces `Device`, and a host-owned type embedded in a device payload (e.g. `AgentProvider` in the display snapshot) stays in `Host/`. Never add a side-less capability folder at the top level; split large capabilities into subdirectories within their capability folder rather than flattening models across businesses by technical type. The naming rules for the side words are in [Naming principles](naming.md#domain-directory-words).

### 9. Boundary check script

`Scripts/checks/check-layer-boundaries.sh` runs in the pre-checks of `Scripts/testing/run_tests.sh` and fails on any unallowlisted violation.

- Enforces the target import matrix in [section 1](#1-target-dependency-matrix) across `Sources/<TargetName>`, covering indented imports, `@_exported import`, `@testable import`, and `import struct|class|enum|protocol|typealias|func|let|var`.
- Verifies in `SlashVibe.xcodeproj/project.pbxproj` that `SlashVibeApplication` neither depends on nor links `SlashVibeInfrastructure`.
- Restricts `SlashVibeDeviceRuntimeCore` imports in tests to `Tests/SlashVibeTests/Device/` and `Tests/SlashVibeLogicTests/Device/`.
- Enforces `UserDefaults` preference hygiene under `Sources/` (rules and allowlist in [AppPreferenceKeys.swift](../../Sources/SlashVibeApp/Stores/AppPreferenceKeys.swift)).
- Checks explicit MainActor, main queue and main run loop references outside SlashVibeApp against the [reviewed sites](../../Scripts/checks/main_actor_baseline.txt). Remove retired entries in the same change. Review inherited isolation separately and test whether business actions can proceed while the UI is busy.
- Keep [section 10](#10-import-allowlist) and the script's `ALLOWED` array in sync whenever an import exception changes.

### 10. Import allowlist

Only `SlashVibeDeviceRuntimeCore` carries import exceptions (`IOKit` in two files); every other checked layer and test root has no exceptions.

| File (`Sources/SlashVibeDeviceRuntimeCore/`) | Import | Reason |
|---|---|---|
| `DevicePlugins/IOKitPluginDisplayBulkVendorPipe.swift` | `IOKit`, `IOKit.usb` | User-space interface enumeration and bulk OUT writes for pixel-frame vendor bulk; callers use `PluginDisplayBulkConnection` |
| `Transport/IOKitSerialPortEnumerator.swift` | `IOKit` | User-space node enumeration and USB identity tracing for CDC serial port discovery; injected via `CDCPortDiscovery` |

Update both this table and `ALLOWED` in `Scripts/checks/check-layer-boundaries.sh` when adding or removing an exception.

## Related

- Related: [[adr/0003-retain-four-target-layout]]
- Related: [[adr/0010-host-device-contract-separation]]
- Related: [[architecture/naming]]
- Related: [[architecture/state-and-data-flow]]
- Related: [[architecture/testability]]
