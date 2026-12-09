# Third-Party Notices

SlashVibe App includes or depends on the third-party components below. Each component is licensed under its own terms, which are reproduced in the listed files or available at the listed locations.

## Swift packages

| Component | Version | License | Source |
|---|---|---|---|
| swift-syntax | 602.0.0 | Apache-2.0 | https://github.com/swiftlang/swift-syntax |
| swift-testing | 6.2.4 | Apache-2.0 | https://github.com/apple/swift-testing |
| Zstandard (zstd) | 1.5.7 | BSD-3-Clause | https://github.com/facebook/zstd |

The zstd license text is included at `Sources/SlashVibeApp/Resources/ThirdPartyNotices/zstd-LICENSE.txt`.

swift-syntax and swift-testing are used at build and test time only and are not linked into the App.

## Bundled data

Auto-add to dictionary uses two bundled word tables, derived from the sources below.

| Data | Version | License | Source | License text |
|---|---|---|---|---|
| pinyin-data (`pinyin.txt`, U+4E00–U+9FFF, tone marks removed) | 0.16.1 | MIT | https://github.com/mozillazg/pinyin-data | `Sources/SlashVibeApp/Resources/ThirdPartyNotices/pinyin-data-LICENSE.txt` |
| SymSpell `frequency_dictionary_en_82_765.txt` (first 30,000 words, lowercased, counts removed) | commit 91fe939 | MIT | https://github.com/wolfgarbe/SymSpell | `Sources/SlashVibeApp/Resources/ThirdPartyNotices/SymSpell-LICENSE.txt` |

## Fonts

| Font | License | License text |
|---|---|---|
| Geist | SIL Open Font License 1.1 | `Sources/SlashVibeApp/Resources/Fonts/Geist-OFL.txt` |
| Space Grotesk | SIL Open Font License 1.1 | `Sources/SlashVibeApp/Resources/Fonts/SpaceGrotesk-OFL.txt` |
| Noto Sans SC | SIL Open Font License 1.1 | `Sources/SlashVibeApp/Resources/Fonts/NotoSansSC-OFL.txt` |

## Third-party product icons

The App shows the icons of some third-party products (Google Chrome, Gmail and other Google Workspace apps, Gemini, ChatGPT, Slack) to identify where text was dictated or which app a session belongs to. These icons are trademarks of their respective owners, are not covered by this repository's license, and are used only to refer to those products.

Settings › API Keys shows the logos of OpenAI, Anthropic and ElevenLabs to mark which service an API key belongs to. They are bundled as `V2ProviderOpenAI`, `V2ProviderAnthropic` and `V2ProviderElevenLabs` under `Sources/SlashVibeApp/Resources/Assets.xcassets/V2Icons/`. These logos are trademarks of OpenAI, Anthropic and ElevenLabs respectively, are not covered by this repository's license, and are used only to refer to those services.

## Scripts loaded at runtime

| Component | Loaded by | Loaded from | Terms |
|---|---|---|---|
| Stripe.js | `Sources/SlashVibeApp/Resources/Account/AccountStripeForm.html` (the in-app payment form) | `https://js.stripe.com/endive/stripe.js` | Stripe Services Agreement, https://stripe.com/legal/ssa |

Stripe.js is provided by Stripe, Inc. The App does not bundle or redistribute it: the payment form loads it from Stripe's servers each time it opens. Stripe is a trademark of Stripe, Inc.

## Device firmware

The App can update the firmware on a SlashVibe device. The source code of the screen firmware is in the [SlashVibe_Screen](https://github.com/SlashVibeTeam/SlashVibe_Screen) repository, which has its own third-party notices.
