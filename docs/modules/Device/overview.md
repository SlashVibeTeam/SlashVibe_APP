# The Screen and its controls

The Screen displays the Mac's view of sessions, questions and dictation. A button press can change that work only while the Mac can still identify what the user saw. Losing the Screen leaves monitoring and Mac microphone dictation available.

## Responsibilities

The Mac connects by USB to the Screen (P4). The Screen connects to the controller (TX) and receiver (RX). The Mac owns the meaning of user actions. Firmware owns system screens. Firmware builds and factory flashing live outside this app.

## Core Contract

Follow one connection from discovery to the first action. If the connection changes, the Mac has to establish what the new Screen actually displays.

### Establishing a connection

A binding associates a logical endpoint with a particular device for this connection. Identity, trust, role, status and capabilities are independent. Unknown trust is different from rejection. Missing capability evidence is different from an explicit report of no capabilities.

The Screen can be online while the controls are unreachable. [Device settings](device-settings.md#tx-battery-and-connection-status) explains what proves the whole path works. For pairing or calibration see [device initialization](device-initialization.md).

### Screen link and Application workflows

Consider a user answering an agent's question on the Screen.

1. The host prepares the board and keeps the last confirmed version. Only a [committed snapshot](links/SV-cdc-display-downlink.md#snapshot-downlink-and-acknowledgement) establishes what the Screen applied.
2. The Screen reports the action. The host checks the current binding, task and pending question before [accepting the answer](links/controller-input-interface.md#p4-semantic-action-reporting-interface). An old button press cannot answer a newer question.
3. The agent determines whether the answer was accepted. [Supported actions](../AgentMonitoring/support-status.md#display-surfaces) determine when the user must continue on the Mac.

While an app window is busy drawing, a connected Screen can still receive the next question and send an answer. Windows catch up to the latest connection and board when drawing resumes. Only the device's acknowledgement authorizes actions on a new board.

Tutorial practice intercepts its own input. A [plugin](../Plugins/overview.md) can take the picture and controls. [USB audio](links/controller-input-interface.md#audio) runs independently of the serial connection.

### Device bridge

One helper owns the serial port, writes fragments and handles transport retries. The host acts on confirmed results. The same runtime must verify readiness, ownership and binding before writing. External serial tools must wait for the app to quit and release the port.

A helper crash counts as a disconnect. The Mac restarts it with backoff and repeats startup. A new helper process numbers its bindings above those of earlier ones. The simulated device takes numbers from the same registry, so after it has held the endpoint the app shifts the helper's numbers up. [`ActiveDeviceEndpoint`](../../../Sources/SlashVibeApplication/DeviceEndpoint/ActiveDeviceEndpoint.swift) does that for the streams the helper sends and for the replies to device inspection, TX battery and Screen LED requests. Every new binding invalidates old acknowledgements, input, status and receipts. Send a fresh board even if the Screen immediately reports ready. Another ready report within the same binding preserves the original completion boundary. See [reset ordering](links/SV-cdc-display-downlink.md#cdc-runtime-state-ownership).

### Updating a device

[Distribution](update-distribution.md) determines which targets need an update. [Installation and recovery](device-firmware-update.md) require exclusive maintenance access. A complete transfer still needs live confirmation before declaring success or deciding to retry.

## Working on a boundary

| Boundary | Contract |
|---|---|
| Physical input, gestures and dictation | [Controller actions](links/controller-input-interface.md) |
| Mac and firmware | [Wire formats and shared vectors](wire-protocols.md) |
| Host and helper | [Local IPC](runtime/device-runtime-ipc-v1.md) and [performance and recovery targets](runtime/device-runtime-performance.md) |
