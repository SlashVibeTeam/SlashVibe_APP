# 0003 Retain the Four-Target Layout

Keep the four app layers. A new business capability alone does not warrant a new library.

## Context

The app already separates domain, application, infrastructure and presentation. Composition uses app settings, and extracting it solely for testing would require exposing those dependencies. The [device process](0009-device-runtime-process-isolation.md), its [contract boundary](0010-host-device-contract-separation.md) and the standalone agent helper solve separate isolation problems.

## Decision

Group features within the existing layers and keep composition in the executable. Revisit the split when another executable must reuse composition or a subsystem needs compile-time isolation. [Layer guidance](../architecture/layer-guidance.md) owns the dependency matrix.

## Consequences

- **Positive**: The Xcode target dependency graph stays simple and matches the layering of [0001](0001-macos-app-as-business-source.md).
- **Positive**: Hosted tests can continue to `@testable import SlashVibeApp` to cover provider switching and settings stores without cross-target visibility churn.
- **Negative**: `SlashVibeApp` remains a large compilation unit containing UI, settings stores, and composition adapters.
- **Negative**: Reusing composition wiring in another app or standalone framework later will require extracting it then.

## Alternatives Considered

- **Add a `SlashVibeComposition` library**: Rejected. Composition wiring (such as `SpeechComposition`) is tightly coupled to app settings stores (`SpeechSettingsStore`); extracting it requires a large migration mainly to reduce test dependence on the app executable.
- **Split `SlashVibeDomain` into feature targets (`AgentMonitorDomain`, `EmbeddedDisplayDomain`)**: Rejected. Subdirectories already express the boundaries, and there is no cross-project reuse or independent compilation need.

## Related

- Authority: [[adr/0001-macos-app-as-business-source]]
- Related: [[modules/App/overview]]
