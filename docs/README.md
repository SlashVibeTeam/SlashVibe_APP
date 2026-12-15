# SlashVibe

The Mac owns dictation, device actions and what SlashVibe shows about an agent. The Screen displays that state and sends physical input back. The agent still owns its work, and the receiving Mac app still owns its text field.

## Reading order

Start with [the Mac app](modules/App/overview.md) to see what works before sign-in, permission grants or device pairing. Then follow two everyday tasks.

1. **Dictate into a field.** [Voice input](modules/VoiceInput/overview.md) follows speech from a key press to a paste. If recognition stops while the user is speaking, the Mac must still protect the recording.
2. **Answer a question on the Screen.** [Agent Monitor](modules/AgentMonitoring/overview.md) explains which requests are actionable. The [device](modules/Device/overview.md) must still match the action to the question the user saw.

Both tasks cross ownership boundaries. [Plugins](modules/Plugins/overview.md) can take the display and its controls while microphone listeners continue independently. [Sign-in](modules/Auth/browser-sign-in.md) and [account entitlements](modules/Account/account-api.md#account-behavior) determine which cloud services are available.

## Working on a change

| If you need to… | Start with… |
|---|---|
| Find the rule for one user action | [Module guide](modules/README.md) |
| Decide where a change belongs and how to test it | [Architecture](architecture/README.md) |
| Understand why an alternative was rejected | [Active decisions](adr/README.md) |
| Diagnose a known failure | [Pitfalls by symptom](pitfalls/README.md) |
| Build or run the Mac app | [Project setup](../README.md) and [scripts](../Scripts/README.md) |

Code and tests establish current behavior. Keep the [owning document](governance.md) in sync with them. The Mac target is `SlashVibeApp`. Its bundle domain and data locations are in [persistent state](modules/App/persistent-state.md).
