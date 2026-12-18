# Voice input

A user can start speaking before the recognizer connects and finish speaking before the result arrives. SlashVibe must preserve the start of the sentence, stop listening at the right time and deliver usable text to the intended destination.

## Responsibilities

The Mac captures speech and chooses where the result goes. The selected recognizer supplies text. [SlashVibe Cloud](../Auth/browser-sign-in.md#what-works-without-signing-in) requires sign-in and can polish the result. A [recognition plugin](custom-speech.md) runs without a SlashVibe account.

## Core Contract

Stopping the microphone ends audio capture. Recognition can still be working, so the Mac must decide separately whether it has text it can deliver.

### Start speaking

Choose [one microphone](audio-capture.md#which-microphone) for this recording and remember the destination. Buffer speech while the recognizer connects. A tap on Screen KEY1 starts a recording that the next press stops. A hold ends on release. See [trigger behavior](voice-session-state.md#states-and-events).

### Recognize the words

Cloud dictation follows the first system language when supported and falls back to English. A user selection takes precedence, including explicit automatic detection. Automatic detection disables [dictionary](dictionary.md) hints for cloud sessions. A missing capability response leaves the language unavailable.

The [dictionary](dictionary.md) supplies preferred spellings. With the user's permission, [screen text](scene-routing.md#privacy-boundary) can also help recognition even if polish is off. Cloud polish uses contextual input only with scene awareness enabled. The initial request and later updates have different limits.

The recording overlay replaces each preview with the latest text. Only the final transcript can be pasted.

### Finish the recording

Release stops capture promptly, even if the connection is still pending. [Tutorial practice](capture-settlement.md#tutorial-practice) has an exception. Drain captured speech before asking recognition to finish. Each attempt completes once. Late events cannot change a newer attempt.

For example, if recognition disconnects halfway through a sentence, keep recording until the user stops. Preserve recoverable audio and never paste the partial sentence. The [settlement rules](capture-settlement.md) cover automatic stops, short recordings and silence.

### Deliver to the original destination

| Destination | Result |
|---|---|
| [Focused field](text-delivery.md) | Paste at most once. A clipboard write failure prevents paste. Report a successful copy without a posted paste as copied. |
| [Tutorial practice](../App/overview.md#first-launch-and-return) | Show a preview without touching the clipboard or another app. |
| [Screen question, Other row](../Device/links/controller-input-interface.md#screen-dictation) | Return the original text to the Screen. Skip polish, paste, history and usage counting. |

### After delivery or failure

Claim recovery only after [history](dictation-records.md) confirms the recording exists. The user chooses whether to retry. Automatic retry could paste into a different field. A retry keeps the [original source label](dictation-source-context.md). A correction after a successful paste can contribute to [dictionary learning](dictionary-auto-learn.md).

## Following a session in detail

- To trace a failure, compare the [state transitions](voice-session-state.md) with [the cloud protocol](speech-websocket-protocol.md) or [plugin failures](custom-speech.md#failures-and-error-codes).
- To connect another recognizer, start with [the example plugins](custom-speech-guide.md) and [adapter contract](../Plugins/speech-adapter-protocol-v1.md).
- For the rationale and verified scenarios, see [ADR 0006](../../adr/0006-dictation-capture-line-and-settlement.md) and [voice behavior tests](../../../Tests/SlashVibeLogicTests/App/Voice/).
