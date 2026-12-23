# Which languages does cloud dictation cover?

These eleven languages are the product baseline for testing SlashVibe Cloud on macOS. For all eleven, the app can send dictionary hints and optional window text when explicitly selected or resolved from the system language. The service does not guarantee a change in the transcript for every language. Only Chinese and English currently offer live preview. SlashVibe Cloud determines the available choices, which may include additional languages. The baseline does not restrict the picker or define the app's interface languages.

## Recognition coverage

The table shows explicit language selection. The app matches the primary language tag. Chinese and English share a bilingual route, so selecting one still allows the other to appear in the transcript.

| Language | App tag | Preview while speaking | Window text |
|---|---|---|---|
| English | `en` | Live | Opt-in |
| Español | `es` | Sentence boundary | Opt-in |
| 中文 (Mandarin) | `zh` | Live | Opt-in |
| Français | `fr` | Sentence boundary | Opt-in |
| Deutsch | `de` | Sentence boundary | Opt-in |
| Português | `pt` | Sentence boundary | Opt-in |
| 日本語 | `ja` | Sentence boundary | Opt-in |
| 한국어 | `ko` | Sentence boundary | Opt-in |
| Italiano | `it` | Sentence boundary | Opt-in |
| Русский | `ru` | Sentence boundary | Opt-in |
| Nederlands | `nl` | Sentence boundary | Opt-in |

On the sentence-boundary route a short recording may stay blank until release. Spanish uses the Mexican locale even for a Spanish system set to Spain. Portuguese uses Brazilian Portuguese. Assess regional accents separately.

[Automatic detection](speech-websocket-protocol.md#sessionstart) covers all eleven through SlashVibe Cloud. It uses the sentence-boundary route and excludes both hot words and window text, including for Chinese and English. Following the macOS language resolves to a specific language and retains its features.

In Auto, SlashVibe Cloud identifies the language from the audio. The Mac skips dictionary lookup for recognition and skips window text capture. The settings page hides the window text controls and preserves their values for the next eligible language. Native cleanup stays independently selectable and is limited to Chinese and English speech. Local [correction learning](dictionary-auto-learn.md) can classify text after delivery and does not choose the audio language.

## What survives the full input flow?

| Stage | Behavior across the baseline |
|---|---|
| Start and capture | The same [recording and buffering rules](overview.md#start-speaking) apply. An unsupported manual choice stops the session before upload. |
| Recognition | All eleven request punctuation and number formatting. Cloud cleanup currently covers Chinese and English. Accepting the flag for another language does not establish support. There is no separate cloud rewrite step. |
| Dictionary | Explicit language selection allows [manual hot words](dictionary.md#sending-hot-words). Hints influence recognition without guaranteeing spelling. |
| Screen context | [Nearby AX and OCR text](scene-routing.md#cloud-window-text) requires consent and an eligible dictation language. Vision detects visible text independently. The provider must advertise the language for context, including on older deployments. Recognition may retain a phonetic spelling even when the window contains the exact name. |
| Delivery | Only confirmed text reaches the [focused field](text-delivery.md). Clipboard fallback, cancellation and paste safeguards apply across scripts. |
| History and retry | [Manual retry](dictation-records.md#manual-retry) uses current settings and dictionary, skips window capture and copies the result. |
| Corrections | [Automatic learning](dictionary-auto-learn.md) has dedicated Chinese and English rules. Other languages favor strong Latin-script signals such as product names. Add native-script names manually when learning misses them. |
| Statistics | [Usage totals](../App/usage-stats-system.md#what-counts) count Han, kana and Hangul characters individually. Word rates across scripts are not directly comparable. |

[Recognition plugins](custom-speech.md) have their own language and context capabilities.

## What to verify for each language

Compare explicit selection and automatic detection on the same recording. Check whether the action, names, numbers and dates survive. Record the first preview separately from the final result. Compare cleanup on and off with hesitations and self-corrections, then compare dictionary hints with and without a rare name. Check consent, unavailable permissions and late OCR independently of recognition quality.

Verify the final text in a real editor, including accents, punctuation and spacing. Check that history preserves the result, retry copies without pasting and corrections follow the appropriate learning rules. Synthetic speech can exercise the request path. Native speakers, regional accents, background noise and mixed-language speech need separate listening tests.
