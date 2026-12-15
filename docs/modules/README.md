# How SlashVibe works

Start with what the user is doing. Each chapter introduces the behavior first. The last column takes you directly to a decision that often crosses modules.

## Reading order

For a first reading, follow one Mac task from start to finish. Add the hardware or cloud chapter when the task first needs it.

### Using the Mac app

| Chapter | What the user expects | Follow a decision |
|---|---|---|
| [App and onboarding](App/overview.md) | Start working even if setup is incomplete | [Which actions require permission?](App/permissions.md) |
| [Voice input](VoiceInput/overview.md) | Speak, release and get usable text | [What survives an interruption?](VoiceInput/capture-settlement.md) |
| [Agent Monitor](AgentMonitoring/overview.md) | Find active work and respond | [Can this surface answer the question?](AgentMonitoring/support-status.md) |

### Extending the Mac with hardware and plugins

| Chapter | What the user expects | Follow a decision |
|---|---|---|
| [Device](Device/overview.md) | Control the right session from the Screen | [Which input can the Mac act on?](Device/links/controller-input-interface.md) |
| [Plugins](Plugins/overview.md) | Switch displays or choose a recognizer | [What changes when a device plugin stops?](Plugins/plugin-process-lifecycle.md) |

### Using cloud services

| Chapter | What the user expects | Follow a decision |
|---|---|---|
| [Sign-in](Auth/browser-sign-in.md) | Use local features while signed out | [When must a session be cleared?](Auth/backend-auth.md#refresh-strategy) |
| [Account](Account/account-api.md#account-behavior) | Understand access, credits and payments | [What if speech is refused?](Account/account-api.md#speech-quota-gate) |

For example, a missing transcript can mean the [microphone](VoiceInput/audio-capture.md) never opened, [recognition](VoiceInput/capture-settlement.md) stopped early, or [delivery](VoiceInput/text-delivery.md) left the text on the clipboard. Start at the last step the user could verify.

For rules shared across features, continue to [architecture](../architecture/README.md).
