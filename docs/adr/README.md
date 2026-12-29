# Architecture decisions

These decisions explain why a constraint exists and what alternatives were considered. Use the [module guide](../modules/README.md) for the current behavior.

## Reading order

Start with [0001 · The Mac owns business state](0001-macos-app-as-business-source.md). The remaining decisions apply that choice to different parts of the system. Follow one row from left to right. Numbers identify records and stay fixed when a decision retires.

## Current records

| Question | First decision | Follow-up |
|---|---|---|
| Where does a change belong? | [0003 · Host layers](0003-retain-four-target-layout.md) | [0010 · Host and device contracts](0010-host-device-contract-separation.md) |
| Who may commit an asynchronous result? | [0014 · Host state ownership and isolation](0014-host-state-ownership-and-isolation.md) | [State and data flow](../architecture/state-and-data-flow.md) |
| What if a device connection fails? | [0009 · Isolate the device runtime](0009-device-runtime-process-isolation.md) | [Device recovery](../modules/Device/overview.md#device-bridge) |
| What can plugins control? | [0007 · Plugin processes and configuration](0007-third-party-integration-sdk.md) | [0008 · Display ownership and microphone sharing](0008-source-switching-and-audio-session.md) |
| When can listening start or stop? | [0013 · Choose a microphone](0013-dictation-microphone-policy.md) | [0006 · Separate capture from recognition](0006-dictation-capture-line-and-settlement.md) |

## History

Use the [archive](archive/README.md) to investigate a retired design. The [decision lifetime rules](../governance.md#decision-lifetime) explain how to retire or replace a record.
