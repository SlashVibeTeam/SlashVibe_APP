# A disconnected Screen delays the native Codex approval

## Symptom

ChatGPT shows no approval for up to a minute on a Mac with no SlashVibe connected. The same request works in a test with the simulated device enabled.

## Root cause

A blocking permission hook runs before the native prompt. Session ownership and manual review establish who may answer. They say nothing about whether Screen can receive a button press. The simulator can hide this difference.

## Clues

- Check for a live blocking relay while the native prompt is missing.
- Check whether the device endpoint is ready and supports input return. A monitoring session or an open debug island alone does not establish that.

## Rules

- Apply the [manual window](../modules/AgentMonitoring/design/agents/codex.md#yield-rule) only while Screen can respond. On disconnect, release the hook without a decision and revoke the card.
- Run the desktop offline scenario with the simulator disabled and no device attached. Verify the native response in the model request and transcript.
