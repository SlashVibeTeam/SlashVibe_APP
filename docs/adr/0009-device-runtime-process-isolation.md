# 0009 Device Runtime Subprocess Isolation

Isolate device I/O from stalls in the app while keeping the connection and permission to write in one process.

## Context

Dedicated queues and callback-driven writes reduced contention but could not protect the device when the main process stalled. Moving byte I/O alone would split the ownership check from the write and allow a stale operation to reach a new connection.

## Decision

Move the serial runtime and its maintenance and debug bridges together. Keep audio on the direct USB audio path. Use [versioned local IPC](../modules/Device/runtime/device-runtime-ipc-v1.md) over Unix sockets. Bounded streams report overflow and keep the reader moving. Retain dedicated I/O scheduling and diagnostics in the helper.

The helper lives only as long as the host. A crash becomes a disconnect followed by supervised restart. [ADR 0010](0010-host-device-contract-separation.md) explains how build dependencies preserve this runtime boundary.

## Consequences

- **Positive**: Main-process load, hangs, and lock contention are isolated from device transport by a hard process boundary.
- **Positive**: Transport changes need not change business coordinators.
- **Positive**: Handler state machines and hostless logic tests remain intact without splitting the fenced-write boundary.
- **Negative**: Shipping an extra executable (`slashvibe-device-runtime`) adds build, signing, and notarization surface, and CLI debug/OTA bridges connect to the subprocess rather than the app.
- **Negative**: Cross-process IPC expands the contract test matrix (normal, disconnect, subprocess crash) and requires merging logs and diagnostics.
- **Negative**: Process isolation protects against main-process load, not whole-machine CPU saturation.

## Alternatives Considered

- **In-process scheduling hardening only**: Rejected as the sole measure. Kept inside the subprocess, but cannot protect against main-process CPU saturation or hangs.
- **Move only raw byte I/O into the subprocess**: Rejected. Splits the lease/fenced-write boundary in half and forces rebuilding atomicity across processes.
- **XPC / `launchd` resident service**: Rejected. Conflicts with host-bound lifecycle semantics and adds unnecessary system-service machinery.

## Related

- Depends on: [[adr/0001-macos-app-as-business-source]]
- Related: [[adr/0010-host-device-contract-separation]]
- Related: [[adr/0007-third-party-integration-sdk]]
- Related: [[adr/0008-source-switching-and-audio-session]]
- Related: [[modules/Device/overview]]
- Related: [[modules/Device/runtime/device-runtime-performance]]
