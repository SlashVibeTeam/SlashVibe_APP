# 0010 Host App and Device Side Couple Only Through Contracts

Separate the build graph to match the process boundary from [0009](0009-device-runtime-process-isolation.md): the host app and device runtime share only contracts (`SlashVibeDomain` and `SlashVibeDeviceProtocols`), and host-side device-specific code lives in its own `SlashVibeDeviceClient` framework.

## Context

After [0009](0009-device-runtime-process-isolation.md) moved the device runtime into the `slashvibe-device-runtime` subprocess, the build graph still coupled the two worlds: the main app target linked `SlashVibeDeviceRuntimeCore` directly to reach host-side session drivers, codecs, and IPC clients, while a parallel `Sources/Device/` slice split business directories and tests across multiple locations.

Because device hardware and firmware generations may be replaced wholesale—and the plugin SDK ([0007](0007-third-party-integration-sdk.md) / [0008](0008-source-switching-and-audio-session.md)) requires a clean device boundary—the build dependency graph must match the runtime communication graph: both sides depend only on shared contracts.

## Decision

Share wire formats and process messages through the device protocol layer and business schemas through the domain layer. Keep generation-specific host cooperation in the device client. Host business logic consumes contracts and cannot import the runtime implementation. The host embeds the runtime framework only for the bundled helper.

[Layer guidance](../architecture/layer-guidance.md#1-target-dependency-matrix) gives the allowed dependencies, including the limited exception for device tests.

## Consequences

- **Positive**: Replacing a device generation is confined to `SlashVibeDeviceClient`, `SlashVibeDeviceRuntimeCore`, and the relevant parts of `SlashVibeDeviceProtocols`, leaving host business logic untouched.
- **Positive**: The build graph matches the runtime process boundary, and the repo has one clear classification axis (host app / contracts / device client / device runtime).
- **Negative**: Cross-boundary changes are explicit—changing a port touches `SlashVibeDomain`, changing wire/IPC shapes touches `SlashVibeDeviceProtocols`, and device-side errors cross IPC as tagged domain errors pinned by contract tests.
- **Negative**: Adds `SlashVibeDeviceClient` as a dedicated framework target alongside the four app-side targets in [0003](0003-retain-four-target-layout.md).

## Alternatives Considered

- **Keep the `Sources/Device/` slice as is**: Rejected. Ongoing maintenance tax across scripts, tests, and build rules, with no clean SDK cut.
- **Fold device-cooperation code into `SlashVibeInfrastructure`**: Rejected. Device generation changes would scatter across generic host infrastructure.
- **Move whole session flows into the subprocess ("thick device side")**: Rejected for now. Reverses [0009](0009-device-runtime-process-isolation.md)'s host-orchestration line and doubles migration cost; can be evaluated independently later.
- **Create a standalone `DeviceContract` target**: Rejected. `SlashVibeDomain` and `SlashVibeDeviceProtocols` already serve the contract role.
- **Split into multiple repositories**: Rejected. Firmware already lives outside this repo; at current scale a single repo with enforced target boundaries has lower overhead.

## Related

- Depends on: [[adr/0009-device-runtime-process-isolation]]
- Related: [[adr/0003-retain-four-target-layout]]
- Related: [[adr/0007-third-party-integration-sdk]]
- Related: [[adr/0008-source-switching-and-audio-session]]
- Related: [[modules/Device/runtime/device-runtime-performance]]
- Related: [[modules/Device/runtime/device-runtime-ipc-v1]]
- Related: [[modules/Plugins/third-party-sdk-architecture]]
- Related: [[architecture/layer-guidance]]
