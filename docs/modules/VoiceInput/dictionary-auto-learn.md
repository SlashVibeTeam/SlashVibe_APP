# Which corrections enter the dictionary?

With Auto-add corrected words enabled (the default), SlashVibe watches for corrections after a [paste](text-delivery.md). A clipboard copy alone does not start learning. Nothing delays delivery.

## Privacy and boundaries

Accessibility reads the whole field locally. It never edits it. Log outcomes and counts only. Learned terms become [hot words](dictionary.md#sending-hot-words) on later requests. Some terminals and web editors expose no readable field. Chinese segmentation can include an extra character, which the user can remove.

## From a paste to a candidate correction

1. Observe one paste at a time. Cancel the previous observation on a new delivery. Skip pastes over 12,000 characters, password fields, SlashVibe's own fields and unavailable Accessibility data.
2. Locate the pasted text at the cursor or by a unique match. Stop after 60 seconds, focus loss, clearing or an unreadable value. Keep the last readable edit.
3. Match the surrounding 16 characters on each available side exactly and uniquely. Give up on ambiguous text. Compare only the pasted segment.
4. Add up to three new terms within the [remaining dictionary capacity](dictionary.md#rules). Never displace the user's words or relearn a rejected one.

## Extraction rules

Learn replacements only. Ignore additions, deletions and rewrites changing more than half the original words (count Chinese by character). The [learner tests](../../../Tests/SlashVibeLogicTests/App/Dictionary/DictationCorrectionLearnerTests.swift) carry the exact segmentation and similarity boundaries.

- English corrections must resemble the original. Skip common words, ordinary suffix changes and simple initial capitalization. Preserve meaningful internal capitalization and word splits or joins. Consider phrases of up to three words.
- For Chinese, include neighboring characters when segmentation splits a name. Keep terms of two to six characters and reject large changes in length.

### Examples

| Original | After edit | Learned |
|---|---|---|
| Please send the deck to Shunade by Friday | …to Sinead by Friday | Sinead |
| I use github every day | I use GitHub every day | GitHub |
| 今天和张三丰开会， | 今天和张三峰开会， | 张三峰 (a person's name; the last character was misheard) |
| 请联系李蕾确认 | 请联系李雷确认 | 李雷 (a person's name) |
| why did it break | what did it break | Nothing: common word |
| run the test again | run the tests again | Nothing: word-form change |

## What the user sees

A five-second notice offers Undo for the batch. The Dictionary page lists Auto-added words. Deleting one or undoing learning blocks future auto-addition. Manual additions remain possible.
