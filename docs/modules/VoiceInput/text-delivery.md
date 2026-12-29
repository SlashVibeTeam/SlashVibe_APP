# Text delivery

A [deliverable transcript](capture-settlement.md#settlement-rules) may reach the target field **at most once**. Tutorial speech goes only to the preview, without touching focus or the clipboard. The Screen's [Other row](../Device/links/controller-input-interface.md) is a separate destination.

## What the user sees

There are two separate decisions. Can the Mac post a paste? If it can, is there enough evidence to restore the old clipboard? Only the first determines the reported outcome.

| Event | Result |
|---|---|
| Clipboard write fails | Report copy failure, keep the recording and end as a failure. Never paste stale clipboard contents. |
| Copy succeeds but Accessibility is unavailable or no paste is posted | Show “Copied” for three seconds and leave the text available for manual paste. |
| Cmd+V is posted | Report paste completion. The target may still be reading the clipboard. |

Each recording gets its own delivery, even when the user immediately repeats the same words in the same field. Repeated results for one recording share its first delivery outcome without rewriting the clipboard or posting another paste.

If polish failed, identify the text as the original.

## Target capture

Remember the external app and window at recording start. A delayed UI update must never substitute another window for delivery, browser context or screen capture. Ignore SlashVibe's own focused element and prefer the last external app. Restore activation and window focus only if the target app lost the foreground. For Electron and Chromium, enabling `AXEnhancedUserInterface` when the tree is unreadable can help subsequent dictations. Forcing element focus or pressing the composer can lose the insertion point.

After the last wait, verify the original foreground process and window. If an editable field was identifiable at the start, require the same field too. A terminal or Electron app that never exposed an editable field can receive a paste in the verified original window. Missing window identity, a timed-out identity check or a changed target leaves the transcript for manual paste. A newer clipboard write cancels both the shortcut and restoration of the old clipboard.

Allow up to three seconds for Command, Control and Option to lift. Send Cmd+V once through one HID tap. Multiple taps or writing the field via Accessibility can duplicate the transcript.

## Landing confirmation and clipboard restore

When clipboard history is enabled, keep the transcript. Otherwise write the transient marker **before** the text without yielding. macOS 26 history can record an unmarked intermediate value. Mark restores transient too.

With Accessibility granted and history off, save the previous clipboard before copying. Restore it only if the field was readable before and after, changed, and now contains the full transcript within 800 ms. A re-render alone proves nothing. If confirmation is unavailable or late, leave the transcript in place so a slow app cannot paste the old contents. Never retry or downgrade the posted paste based on this check.

A posted paste can also start [learning from later corrections](dictionary-auto-learn.md). A copy alone cannot.
