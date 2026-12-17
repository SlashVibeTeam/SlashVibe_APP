# User Dictionary

Manual entries, imports and [learned corrections](dictionary-auto-learn.md) help recognition prefer the user's words. Users can search and filter by origin. Show a read error if the list cannot be loaded.

## Rules

- Trim and collapse whitespace. Each entry must contain 1–30 grapheme clusters. Ignore case and diacritics for uniqueness.
- Limit the dictionary to 200 entries to leave recognition context for screen text. At capacity, block additions but allow edits and deletions. [Auto-add](dictionary-auto-learn.md#from-a-paste-to-a-candidate-correction) may replace an idle learned word, never a manual one.
- New words go first. Edits preserve position. Undo restores the previous position as a manual entry.
- Deleting a learned term blocks automatic learning of the same normalized key. Manual additions remain possible. Imports and entries predating origin tracking count as manual.

## Import

Accept UTF-8 text or single-column CSV, one word per line. Skip blank lines. Preview additions, duplicates (including earlier lines), overlong words and overflow. Commit exactly the reviewed additions at the front in file order. A failed write rolls back the entire batch and reports the error. Undo also acts on the whole batch.

## Sending hot words

Read the latest dictionary at each session start and [manual retry](dictation-records.md). Log read failures and continue without hot words. Cloud uses the dictionary with a specified language. Automatic language detection excludes hot words. A [recognition plugin](../Plugins/speech-adapter-protocol-v1.md) can opt out.

Send manual words first, then the rest by [use weight](dictionary-auto-learn.md#hot-word-order). Apply the selected model's [limits](speech-websocket-protocol.md) in that order, keeping the first normalized occurrence. Request character limits count Unicode scalars.

| Limit | When exceeded | Zero means |
|---|---|---|
| Per word | Skip that word and continue | Unlimited |
| Total characters | Stop before that word | Unlimited |
| Word count | Stop at the lower of 200 and the provider cap | Send none |

Plugins allow 200 without additional character limits. Omitted terms remain in the dictionary and generate no user notice.
