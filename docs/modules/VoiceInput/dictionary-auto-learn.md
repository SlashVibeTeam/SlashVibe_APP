# Which corrections enter the dictionary?

With Auto-add corrected words enabled (the default), SlashVibe watches for corrections after a [paste](text-delivery.md). A clipboard copy alone does not start learning. Nothing delays delivery.

## Privacy and boundaries

Accessibility reads the whole field locally. It never edits it. Log outcomes and counts only. Learned terms become [hot words](dictionary.md#sending-hot-words) on later requests. Some terminals and web editors expose no readable field. Chinese segmentation can include an extra character, which the user can remove.

## From a paste to a candidate correction

1. Observe one paste at a time. A new delivery settles the previous observation on its last reading before pasting, so a fix followed at once by the next sentence still counts. Skip pastes over 12,000 characters, password fields, SlashVibe's own fields and unavailable Accessibility data.
2. Locate the pasted text at the cursor or by a unique match. Stop after 60 seconds, focus loss, an unreadable value, a blank field or a reading that no longer locates the segment (Return sent it). Keep the last reading that located it, so an edit sent right away is still learned.
3. Match the surrounding 16 characters on each available side exactly and uniquely. Give up on ambiguous text. Compare only the pasted segment. When the segment starts or ends inside a Latin word, judge the whole word.
4. Add up to three new terms. Never relearn a rejected one. A term already in the dictionary counts as one use instead.
5. At capacity, the learned word with the lowest use weight among those unused for the last 200 dictations makes room. Manual words never make room, nor does a word the same correction used or learned, whose use it counts; with none to drop, the remaining words are not added and the notice lists only the words that were. A dropped word is not rejected and can be learned again.
6. Learn nothing when the pasted text is mostly dictionary words (at least 3, over 75% of its characters, each character counted once so a word inside a longer one does not count twice): recognition was likely echoing the hot-word list.

## Extraction rules

Learn replacements only. Ignore additions, deletions and rewrites changing more than half the original words (count Chinese by character). Replacements that only change case or apostrophes, or that pass their own sound or spelling check, do not count toward a rewrite, so several misheard names in one sentence are still learned. The [learner tests](../../../Tests/SlashVibeLogicTests/App/Dictionary/DictationCorrectionLearnerTests.swift) carry the exact segmentation and similarity boundaries.

- Pick the rules by script: Han characters use the Chinese rules, Latin-only text uses the English rules unless the system recognizer is confident it is another language, and any other script uses the other-language rules.
- English corrections must resemble the original and carry a name signal: uncommon word, capital not at sentence start, inner capital, acronym or digit. Skip common-word swaps, ordinary suffix changes, apostrophe-only changes, weekdays and months. Preserve word splits or joins. Consider phrases of up to three words.
- Chinese corrections must sound close to the original. Take the boundary from a recognized name, then system word segmentation, then the change itself. Keep terms of two to six characters. A Han span replaced by Latin words uses the English name signals.
- Other languages learn only Latin words with a strong signal: another script replaced by Latin letters, words joined, an inner capital, an acronym or a digit.

### Examples

| Original | After edit | Learned |
|---|---|---|
| Please send the deck to Shunade by Friday | …to Sinead by Friday | Sinead |
| I use github every day | I use GitHub every day | GitHub |
| 今天和张三丰开会， | 今天和张三峰开会， | 张三峰 (a person's name; the last character was misheard) |
| 请联系李蕾确认 | 请联系李雷确认 | 李雷 (a person's name) |
| ask chat gpt or cloud | Ask ChatGPT or Claude | ChatGPT, Claude |
| 上海 | 深圳 | Nothing: sounds different |
| why did it break | what did it break | Nothing: common word |
| run the test again | run the tests again | Nothing: word-form change |

## Corrected away

A learned hot word can be forced into text the user did not say. When the user replaces it with something it resembles (Claude back to cloud), the first time demotes it and the second removes it and rejects it. The [revert tests](../../../Tests/SlashVibeLogicTests/App/Dictionary/DictationCorrectionRevertTests.swift) carry the examples.

- Judge each replacement on the changed text alone, by sound for Han and spelling for Latin. A different word is the user changing their mind and does not count.
- The entry must be gone. A grown word (LLM to LLMs, Swift to SwiftUI), a plural or possessive, or a respelling that only changes case, spaces, dots or hyphens keeps it. A common English word that starts with the entry (Go to good) does not.
- Manual words never count. A demotion shows nothing.

## Hot-word order

Each entry keeps a use weight that decays per dictation, not per day. Every delivered text that contains the entry counts one use. [Tutorial practice](../App/overview.md#first-launch-and-return) delivers nothing, so it is neither counted nor watched. Counts read and write the weights in one transaction, so concurrent counts do not lose a use. Manual words are sent first, then the rest by weight, so provider limits cut the least-used learned words.

## What the user sees

A five-second notice lists words added, removed or both, with Undo for the batch. Undo deletes the learned words, except one the user has edited on the Dictionary page since, brings back removed words, and brings back words dropped to make room. A step that fails is logged and the rest still applies. The Dictionary page lists Auto-added words. Deleting one blocks future auto-addition. Manual additions remain possible.
