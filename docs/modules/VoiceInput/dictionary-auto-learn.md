# Auto-add to dictionary

After voice text is pasted into another app, users often fix misheard names and terms by hand. When they do, SlashVibe adds the corrected word to the dictionary (origin `learned`, shown as "Auto-added"), and it is sent as a hot word with the next recognition. Hot words are sent in order of the user's own use, so when the recognition service's limit cuts the list, the words used most survive. The switch is "Auto-add corrected words" in the Writing group of Settings › Voice, on by default.

## Flow

1. **Trigger**: after a successful delivery (pasted, or left on the clipboard), every dictionary entry that appears in the text is counted as one use (see [Hot-word order](#hot-word-order)). When the outcome is `pasted` and the switch is on, the edit is then watched in the background. The outcome is returned unchanged. The entry point is `AutoLearningTranscriptPublisher`; what `pasted` means is in [text-delivery](text-delivery.md).
2. **The next delivery settles the previous watch**: a new delivery cancels the previous unfinished watch *before* it pastes. The cancelled watch is not dropped: it settles on the last content read before the cancel (the anchors must still be found), so correcting and then dictating the next sentence right away still learns. That last reading is at most 0.15 seconds old.
3. **Find the pasted segment** (`AXDictationEditObserver`): read the system's focused input field (it belongs to another app and is not a password field). After the paste, read every 0.3 seconds, up to 4 times, until the text appears in `AXValue`.
   - The position prefers the cursor: after a paste the cursor sits at the end of the pasted text, so the text of equal length before the cursor is compared.
   - When the cursor cannot be read or does not match, the pasted text must appear exactly once in the field; otherwise the watch gives up.
   - A paste longer than 12,000 characters is skipped.
4. **Wait for the user's edit**: read every 0.15 seconds, and locate the segment in each reading as in step 5. The watch ends when focus leaves the field, the value can no longer be read, 60 seconds pass, the next delivery settles it, the field turns blank (pressing Return to send clears it, sometimes leaving a line break), or a reading no longer locates the segment (the field was sent and shows other text, or the user edited the context). It settles on the last reading in which the segment was located, so an edit sent right away is still learned, and nothing read after the segment was lost is used.
5. **Find the edited segment**: the last 16 characters before the paste position and the first 16 after it are anchors that locate the segment in a reading. When the paste sits at the start or the end of the field, the missing side is not required. Each anchor must occur exactly once, compared character for character with case; a reading with a missing or ambiguous anchor does not count, and nothing is guessed. When the segment starts or ends inside a Latin word of the final content (letters typed right against letters that were already there), the glued letters of the anchor are added to both the pasted and the edited text, so the word rules see the whole word: "C" before the paste and "laude" typed into it gives Claude, not laude.
6. **Extract words**: `DictationCorrectionLearner`, a pure function in the domain layer. Pronunciations, common words and name recognition come in through `DictationLanguageSource`, implemented by `BundledDictationLanguageSource` in Infrastructure. The rules are in the next section.
7. **Store**: `UserDictionaryCoordinator.learn(from:language:)`; see [Adding and making room](#adding-and-making-room). The same edit is also checked for learned words the user corrected away (see [Corrected away](#corrected-away)). One learning run publishes at most one snapshot, and none when no entry changed.

Each watch ends with one notice-level log line, `auto-learn observation outcome=<outcome> app=<bundle id>`, which carries no text. The outcome is one of `corrected`, `correctedBeforeNextDelivery`, `unchanged`, `notTrusted`, `noTextField`, `pasteNotFound` or `cancelled`; it shows afterwards in which apps nothing is learned.

## Word rules

### Alignment

- **Segmentation**: a run of letters (Latin, Cyrillic, Arabic, Devanagari, Thai and others, but not Han, kana or Hangul) and digits is one word; `-`, `'`, `’` and `.` between letters belong to the word (`Next.js`, `let's`). Each Han character (and hiragana, Hangul syllable) is a token on its own; a run of katakana is one token. Punctuation and line breaks stay in the sequence; whitespace is dropped.
- The two token sequences are aligned by longest common subsequence, case-sensitively. Only a replacement counts as a correction: a span deleted and a span inserted at the same place. Pure additions and pure deletions are ignored. Sentence punctuation (comma, full stop, semicolon, colon, question and exclamation marks, Latin or full-width) at either end of a changed span is set aside, so typing a comma next to the fixed word keeps the word; a span with punctuation inside is dropped, so two edits separated by punctuation are judged separately.
- **Two scripts in one replacement**: two misheard words side by side with nothing unchanged between them align as one replacement. When its new text is a run of Han characters followed by a run of Latin words (or the reverse), the old text is cut where both halves are learned on their own; with no such cut the replacement is dropped.
- **Rewrite check**: when the original has at least 5 tokens (Chinese counts characters) and more than half of them were replaced, the edit is a rewrite and nothing in the sentence is learned. A replacement that only changes case or apostrophes (lets → Let's, api → API), or that passed its own pronunciation check (Chinese) or spelling check (English), is not rewriting and does not count, so several misheard names in a short sentence are still learned. A Han span replaced by Latin words, and anything under the other-language rules, is accepted without such a check and still counts. Shorter sentences go straight to the span rules.
- At most 3 words are learned from one edit. A word already in the dictionary is not added again but counts as one use; a word the user deleted is not learned.

### Choosing the rules by language

Pronunciation and common-word tables exist only for Chinese and English, so the sentence is first assigned a rule set:

- Kana (Japanese), or a script other than Latin and Han (Cyrillic, Arabic, Hangul, Thai, Devanagari…) → other languages.
- Han characters → the Chinese rules (mixed Chinese and English included).
- Latin letters only → the system language recognizer (`NLLanguageRecognizer`) looks at the corrected sentence; only a language other than English with confidence ≥ 0.8 counts as another language, otherwise the English rules apply. The recognizer is unstable on short and mixed sentences ("open a PR" was taken for Portuguese at 0.28), so the script decides whenever it can, and the recognizer must be confident.

### Chinese (the inserted span has Han characters)

1. **Similar pronunciation**: only the changed characters are compared. With equal lengths they are compared character by character, taking the closest pair among the two most common readings of each; with different lengths the readings are joined. Initials and finals are merged by common near-sounds (z/zh, c/ch, s/sh, l/n, an/ang, en/eng, in/ing), and the edit distance divided by the longer reading must be ≤ 0.34 for a mishearing. Readings far apart ("fine" → "not fine", "test" → "quiz", one city → another) are not learned.
2. **Boundary**, the first that holds:
   1. A person, place or organization name recognized in the corrected sentence (`NLTagger` `.nameType`, `joinNames`) covers the change → that name.
   2. The words of the corrected sentence's system segmentation (`enumerateSubstrings(.byWords)`) that cover the change, together at least 2 characters → those words.
   3. With equal lengths before and after, the word of the original sentence covering the change, at least 2 characters → the same position in the corrected sentence.
   4. The change itself, at least 2 characters → the change.
   - Single neighbouring characters are not pulled in. A word has 2 to 6 characters; shorter ones are not learned (single-character fixes such as he → she).
3. A Han span replaced by Latin words (a transliterated brand → Claude, DeepSeek): pronunciation is not compared; the Latin words are judged by the English proper-name signals. When an unchanged Latin word sits next to the replaced Han span and also next to the new Latin words, with only whitespace between, recognition split one name into letters and characters ("C" + two characters) and the user replaced only part of it; the new word is half a name and is not learned.

### English

A word, or a phrase of at most 3 words, of at least 2 characters, containing a letter, not all stop words, with at least one word carrying a proper-name signal:

- not in the common word list (Postgres, Vercel, Kubernetes);
- a capital initial not at sentence start (React, John, Cursor);
- an inner capital (iPhone, GitHub);
- all caps with at least 2 letters (PR, API);
- a digit (EC2, K8s).

When several words changed in a row and the counts before and after are equal, each pair is judged on its own. If every pair passes and there are at most 3, they are one phrase (cloud code → Claude Code); otherwise only the pairs that pass are learned (weather vercell → whether Vercel learns Vercel). A word at either end of a changed run that only changed case or apostrophes and is not worth learning on its own (the capital of a sentence start) is judged apart from the name beside it: ask chat gpt → Ask ChatGPT learns ChatGPT.

A contraction (they're, don't, I'll) counts as a common word when the word before its suffix is common: the common-word list has no apostrophes.

Excluded:

- An apostrophe-only change (lets → let's, dont → don't).
- Weekdays and months, which grammar alone capitalizes (by friday → by Friday).
- An inflection between two common words (test → tests, run → runs). When one common word becomes another, the spelling distance must be ≤ 0.34 (weather → whether, affect → effect, monday → tuesday and color → colour are all stopped).
- Otherwise the spelling distance (edit distance with spaces and case removed, divided by the longer word) must be ≤ 0.65; a change of only case, spaces, dots or hyphens (git hub → GitHub, next js → Next.js) skips the distance check.

The macOS spell checker (`NSSpellChecker`) is not used to decide common words: it knows brands such as Kubernetes and ChatGPT, and it reads words the local user added, so results would differ between machines.

### Other languages

With no pronunciation or common-word table, an ordinary word edit (Spanish casa → cosa, Russian кот → кит), an accent or grammar edit (esta → está, Ивановым → Ивановой) and a name cannot be told apart, and German capitalizes every noun. So only a run of Latin words in the inserted span (at most 3) is learned, and only when any of these holds:

- another script was replaced by Latin letters (гитхаб → GitHub, an Arabic, katakana or Thai spelling → GitHub, Claude, LINE);
- words were joined (toko pedia → Tokopedia, jean pierre → Jean-Pierre);
- an inner capital, an all-caps acronym of at least 2 letters, or a digit (pr → PR).

The cost: in these languages, names and brands fixed only by case (Gonzales, João, Vercel) and name fixes within the same script (a Russian, Korean or Japanese name) are not learned.

### Acceptance examples

All are in `Tests/SlashVibeLogicTests/App/Dictionary/DictationCorrectionLearnerTests.swift`, under the same ids.

| # | Recognized → corrected | Learned |
|---|---|---|
| A1 | 我们用豆宝来做识别 → 豆包 | 豆包 |
| A2 | 把这个发到飞速群里 → 飞书 | 飞书 |
| A6 | 今天和张三丰开会 → 张三峰 | 张三峰 (a person's name) |
| A8 | 这个需求给小王做 → 小汪 | 小汪 |
| A9 | 我们在用斜杠微波 → 斜杠微博 | 微博 (known limitation) |
| B3 | 昨天跟季度宽聊了 → 吉多宽 | 吉多 (known limitation) |
| C1 | 我在用克劳德写代码 → Claude | Claude |
| C5 | 用 cloud code 改一下 → Claude Code | Claude Code |
| C7 | 我在用 C 劳德写代码 → C laude | Nothing (half a name) |
| M1 | 豆宝飞速克劳德。 → 豆包飞书Claude。 | 豆包, 飞书, Claude |
| M2 | I don't know weather vercell works → whether Vercel | Vercel |
| M3 | Their using super base → They're using Supabase | Supabase |
| M6 | ask chat gpt or cloud → Ask ChatGPT or Claude | ChatGPT, Claude |
| M7 | use react not angular → use React, not Angular | React, Angular |
| M8 | to shunade by friday → to Sinead by Friday | Sinead |
| D1–D9 | 他→她, 在→再, 还行→不行, 三点→四点, 上海→深圳, 测试→测验, 公园→颐和园, a deletion, 的→得 | Nothing |
| A11, A12 | 输人→输入, 页面→界面 | Nothing |
| F5 | postgress → Postgres | Postgres |
| F8 | ask chris hemsworth → Chris Hemsworth | Chris Hemsworth |
| G5 | next js → Next.js | Next.js |
| H2 | pr → PR | PR |
| H6 | react → React | React |
| H8 | please → Please (sentence start) | Nothing |
| I1–I15 | their/there, weather/whether, affect/effect, run/ran, test/tests, lets/let's, color/colour, monday/tuesday and others | Nothing |
| RU3, JA4, TH2, ES6 | гитхаб→GitHub, クロード→Claude, ไลน์→LINE, Spanish pr→PR | GitHub, Claude, LINE, PR |
| ES2, ES3, RU1, DE1, HI1, TH1 and others | casa→cosa, esta→está, кот→кит, herrn müller→Herrn Müller, रहा→रही, a Thai word swap | Nothing |

## Adding and making room

- When the dictionary is full (200 entries), the learned word with the lowest weight among those unused for the last 200 dictations makes room for the new one. Words added by hand never make room; with nothing to make room, nothing is added. A word that made room is not recorded as deleted by the user and can be learned again.
- Deleting a learned word writes it to `dictionary_rejected_learned`, and it is not learned again; adding it by hand is unaffected.
- **Echo guard**: when the pasted text contains at least 3 dictionary words and they make up over 75% of its characters, the recognition model was most likely echoing the hot-word list on silence, and nothing is learned from it.

### Corrected away

A hot word can be forced into text where the user said something close to it: after Claude is learned, "cloud" may come back as Claude. When the user puts it back, the learned word is working against them.

- **What counts** (`DictationCorrectionLearner.revertedEntries`): replacements touch an occurrence of a learned entry in the pasted text (matched as in [Hot-word order](#hot-word-order)), and all of the following hold.
  - **The entry is gone** from the text they leave there. Latin entries are compared without case, spaces, dots or hyphens, and a word that starts with the entry still holds it: the word grew, it was not wrong (LLM → LLMs, Docker file → Dockerfiles, Next.js → NextJS's). The entry with a plural or possessive ending (s, es, 's, s') is always the same word, even when the common-word table knows it (Rust's, cursors). Any other single word that starts with the entry but is a common English word is what the user said, so the entry is gone (Go → good, Go → going, Rust → rusty). A word with the entry inside or at its end does not hold it (Rust → trust). Han entries have no word boundaries: a Han entry anywhere in the new text still holds it (飞书 → 飞书群).
  - **Something really changed**: a replacement that differs only in case, spaces, dots or hyphens is the same word spelled another way (Docker file → Dockerfile, Next.js → NextJS). It is set aside, and at least one other replacement must remain.
  - **It was a mishearing**: each remaining replacement passes the check of the word rules on its replaced and replacing tokens alone: Han by pronunciation (≤ 0.34), otherwise by spelling (≤ 0.65). Unchanged characters of the entry are left out, so 飞书 → 飞机 compares 书 with 机 only. A replacement that fails this check is the user changing their mind.
  - Manual entries never count.
- **First time**: the entry is demoted. The use counted when the text was delivered is taken back and the rest of the weight is halved, `w ← max(0, w − 1) / 2`, so it drops down the upload order. Nothing is shown.
- **Second time** (`UserDictionaryHotWords.revertsBeforeRemoval`): the entry is deleted and written to `dictionary_rejected_learned`, so it is not learned back.
- The count is `dictionary_entries.revert_count` (schema version 11). It goes with a deleted entry; a word restored by Undo starts again at 0.
- One edit can remove a word and learn another; both happen, with one snapshot.

| # | Pasted → corrected | Learned entry |
|---|---|---|
| X1 | I keep the backups in the Claude → cloud | Claude counts |
| X2 | 我在飞书上看到了 → 飞速 | 飞书 counts |
| X3, X4 | Claude → Gemini, 飞书 → 微信 | Nothing (a different word) |
| X5, X6 | Claude → claude, an edit elsewhere in the sentence | Nothing (the word stays) |
| X7 | Grafana → Graphana, Grafana added by hand | Nothing |
| X8, X9 | 我在飞书上看到了 → 飞机, Claude Code → Claude Opus | Nothing (only part changed, to a different word) |
| X10 | ask Claude Code → cloud code | Claude and Claude Code count |
| X11, X12 | LLM → LLMs, Docker file → Dockerfile | Nothing (the word grew, or was respelled) |
| X13 | we can Rust the team → trust | Rust counts |
| X14, X15 | Next.js → NextJS, Claude Code → Claude-Code | Nothing (respelled) |
| X16, X17 | this looks Go to me → good, please Vite them → invite | Go, Vite count |
| X18, X19 | Docker file → Dockerfiles, Next.js → NextJS's | Nothing (grew and respelled) |
| X20 | open Visual Studio Code → virtual Studio code | Visual Studio Code counts |
| X21–X24 | Rust → Rust's, Claude → Claude’s, Go → Go's, Cursor → cursors | Nothing (plural or possessive) |
| X25, X26 | keep it Go → going, the pipe is Rust → rusty | Go, Rust count |
| X27–X29 | iPhone → iPhones, Swift → SwiftUI, Python → Python3 | Nothing (the word grew) |

The examples are in `Tests/SlashVibeLogicTests/App/Dictionary/DictationCorrectionRevertTests.swift`, under the same ids.

## Hot-word order

- Each entry stores `use_weight` (decayed use weight) and `last_used_tick` (the dictation counter at its last use); the counter lives in `dictionary_usage_clock`. Schema version 10; existing words start at weight 0. A learned word the user corrects away loses weight ([Corrected away](#corrected-away)).
- The clock counts dictations, not days: a month away from the app does not age any word.
- **Counting**: every delivered text in which an entry appears (Han entries as substrings, Latin entries at word boundaries, case-insensitive) counts one use, and the clock advances one step; learning a word that is already in the dictionary also counts one use (the clock does not move). The weight accumulates as `w ← w·e^(-Δ/200) + 1`, halving in about 139 dictations. Only counts are stored, never text.
- **Upload** (`UserDictionaryStore.fetchHotWords()`): words added by hand first, the rest by weight from high to low. The count and length limits are unchanged ([dictionary](dictionary.md#sending-hot-words)); what the recognition service's limit cuts are the least-used learned words.
- Counting is best effort: reading and writing are two steps, so a rare concurrent write can miss one use. Dictation and learning are not affected.

## What the user sees

- **Notice**: when words are learned or removed, "Added to dictionary: …", "Removed from dictionary: …" or both appear at the bottom center of the screen, above the recording capsule, with an Undo button; it disappears after 5 seconds. Undo takes back that run (`UserDictionaryCoordinator.undo`): learned words are deleted and, because their origin is `learned`, not auto-added again; removed words come back as learned, with their revert count cleared, off the rejected list, and counted as one use like a newly learned word (otherwise a full dictionary would drop them first). Undo deletes the learned words before restoring, so a full dictionary has room for the restored ones. Every step is tried; a step that fails (the user filled the dictionary in the meantime) is logged and the rest still applies. A demotion alone shows no notice.
- **Dictionary page**: the "Auto-added" filter shows the `learned` words. While there are none, the page explains where the words come from; when the switch is off, it says to turn it on in Settings › Voice.

## Sources

The code is this project's own; nothing was copied. The open-source tools below split words on spaces only, so the Chinese rules are this project's own.

| Project | License | What it informed |
|---|---|---|
| [OpenWhispr](https://github.com/OpenWhispr/openwhispr) `src/utils/correctionLearner.js`, `src/helpers/textEditMonitor.js` | MIT | Polling the field after a paste; token alignment; more than half changed means a rewrite; the 0.65 distance threshold; reading Accessibility attributes without writing any |
| [VoiceInk](https://github.com/Beingpax/VoiceInk) `Features/Dictionary/AutoLearn/` | GPL-3.0 (ideas only) | At most 60 s, ending when focus leaves; 16-character anchors; 3 words per edit; English phrases of at most 3 words; settling on the last reading when a new paste arrives |
| [Wispr Flow](https://docs.wisprflow.ai/articles/4052411709-Teach-Flow-your-words-with-the-dictionary) (closed source) | — | A learned word the user deleted is not added back |
| [librime](https://github.com/rime/librime) `src/rime/dict/user_dictionary.cc`, `algo/dynamics.h` | BSD-3 | Weight decay timed by use count; manual words first |
| [AOSP LatinIME](https://android.googlesource.com/platform/packages/inputmethods/LatinIME/) `forgetting_curve_utils.cpp` | Apache-2.0 | A full dictionary drops the word unused longest |
| [CapsWriter-Offline](https://github.com/HaujetZhao/CapsWriter-Offline) `hotword/algo_phoneme.py` | MIT | Comparing initials and finals separately, and the near-sound table (narrowed) |
| [Handy](https://github.com/cjpais/Handy) `audio_toolkit/text.rs` | MIT | The echo guard |
| [pinyin-data](https://github.com/mozillazg/pinyin-data) | MIT | The Han pronunciation table (bundled; `ThirdPartyNotices/pinyin-data-LICENSE.txt`) |
| [SymSpell](https://github.com/wolfgarbe/SymSpell) frequency dictionary | MIT | The 30,000 most common English words (bundled; `ThirdPartyNotices/SymSpell-LICENSE.txt`) |

## Privacy and boundaries

- **Read-only**: the observer only reads Accessibility attributes and writes none. It reads other apps' fields only and skips password fields.
- **The field's text stays on this Mac**: the observer reads the whole field value on every poll but hands only the pasted segment, before and after the edit, to word extraction. Logs carry the outcome and the target app's bundle id; usage counting stores counts. Neither carries text.
- **A learned word is stored in the dictionary**, and from then on it is sent like every other dictionary word, as a hot word at session start; the rules are in [dictionary](dictionary.md).
- **Permission**: Accessibility is required, as for dictation itself; without it there is no watch, and counting still runs.

## Known limitations

- Some apps do not expose their input fields through Accessibility (some Electron apps, web editors, terminals), and nothing is learned there. Whether web and Electron fields are wrongly seen as "focus left" is not yet verified; the outcome log is the way to check.
- An edit made after 60 seconds is not seen; the content at 60 seconds stands.
- A change of case alone never counts as correcting a learned word away, so a hot word that keeps capitalizing a common word (Cursor for "cursor") is not demoted when the user lowercases it.
- Only a replacement close to the learned word counts as correcting it away: a forced-in word the user deletes outright, or replaces with text it does not resemble, keeps its place and the use counted for it.
- An edit typed less than 0.15 seconds before Return sends the field is not seen. If the user changes the context around the paste while still correcting, the watch settles on the last reading before that change, which can be a half-finished edit.
- When the paste is the whole field there are no anchors, so any non-blank reading is taken as the edit; a field that shows other text in `AXValue` after sending (not observed so far) would be read as the user's edit and passed to the word rules.
- A short all-Latin sentence (one or two words) is not reliably recognized and gets the English rules: changing only Spanish casa to cosa, when that is the whole text, may still be learned.
- The Chinese boundary relies on the system segmentation and name recognition: a multi-character name the system does not know may be learned only in part (B3), and a name containing an ordinary word may yield only that word (A9). The Chinese `NLTagger` model ships with the system, so results can differ between macOS versions. The user can delete the word on the Dictionary page, and a deleted word is not auto-added again.
- If a recognition plugin keeps only the last tokens of its prompt (Whisper-like plugins), the heaviest words belong at the end; that is the plugin's concern.

## Related

- Related: [[modules/VoiceInput/dictionary]]
- Related: [[modules/VoiceInput/text-delivery]]
- Implemented by: `Sources/SlashVibeApp/Composition/AutoLearningTranscriptPublisher.swift`, `Sources/SlashVibeInfrastructure/Dictionary/AXDictationEditObserver.swift`, `Sources/SlashVibeInfrastructure/Dictionary/BundledDictationLanguageSource.swift`, `Sources/SlashVibeDomain/Host/Dictionary/DictationCorrectionLearner.swift` (with `+Chinese`, `+Latin`, `+OtherLanguages`, `+Reverts`), `Sources/SlashVibeDomain/Host/Dictionary/UserDictionaryUsage.swift`, `Sources/SlashVibeApp/Overlays/LearnedWord/LearnedWordToastController.swift`; wired in `Sources/SlashVibeApp/Composition/SpeechComposition.swift` and `Sources/SlashVibeApp/Composition/AppDependencies.swift`
- Tests: `Tests/SlashVibeLogicTests/App/Dictionary/DictationCorrectionLearnerTests.swift`, `Tests/SlashVibeLogicTests/App/Dictionary/DictationCorrectionRevertTests.swift`, `Tests/SlashVibeLogicTests/App/Dictionary/AXDictationEditObserverTests.swift`, `Tests/SlashVibeLogicTests/App/Dictionary/UserDictionaryAutoLearnTests.swift`, `Tests/SlashVibeLogicTests/App/Dictionary/UserDictionaryHotWordsTests.swift`, `Tests/SlashVibeTests/Dictionary/AutoLearningTranscriptPublisherTests.swift`
