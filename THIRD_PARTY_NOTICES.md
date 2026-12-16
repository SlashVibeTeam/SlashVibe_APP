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

## Fonts

| Font | License | License text |
|---|---|---|
| Geist | SIL Open Font License 1.1 | `Sources/SlashVibeApp/Resources/Fonts/Geist-OFL.txt` |
| Space Grotesk | SIL Open Font License 1.1 | `Sources/SlashVibeApp/Resources/Fonts/SpaceGrotesk-OFL.txt` |
| Noto Sans SC | SIL Open Font License 1.1 | `Sources/SlashVibeApp/Resources/Fonts/NotoSansSC-OFL.txt` |

## Third-party product icons

The App shows the icons of some third-party products (Google Chrome, Gmail and other Google Workspace apps, Gemini, ChatGPT, Slack) to identify where text was dictated or which app a session belongs to. These icons are trademarks of their respective owners, are not covered by this repository's license, and are used only to refer to those products.

## Agent icons

Settings › Agent connections shows each agent with the icon the device screen draws for it. `Scripts/firmware-screen/export_agent_icons.py` exports these icons from `assets/agent_icons` of [SlashVibe_Screen](https://github.com/SlashVibeTeam/SlashVibe_Screen) at the revision pinned in `Scripts/firmware-screen/build_firmware_screen.sh`; `Scripts/firmware-screen/agent_icons_provenance.json` records each source file and its checksum.

| Icons | Origin | License | License text |
|---|---|---|---|
| Claude Code, Gemini CLI, Grok Bot, OpenCode | [LobeHub lobe-icons](https://github.com/lobehub/lobe-icons), commit 5034719 | MIT | `Sources/SlashVibeApp/Resources/ThirdPartyNotices/lobe-icons-LICENSE.txt` |
| Codex | The Codex logo, the same mark as lobe-icons `codex-color`; SlashVibe_Screen lists it among its LobeHub agent logos. | MIT, as SlashVibe_Screen lists it | `Sources/SlashVibeApp/Resources/ThirdPartyNotices/lobe-icons-LICENSE.txt` |

The agent names and logos are trademarks of their respective owners and are shown only to identify the agents.

## Scripts loaded at runtime

| Component | Loaded by | Loaded from | Terms |
|---|---|---|---|
| Stripe.js | `Sources/SlashVibeApp/Resources/Account/AccountStripeForm.html` (the in-app payment form) | `https://js.stripe.com/endive/stripe.js` | Stripe Services Agreement, https://stripe.com/legal/ssa |

Stripe.js is provided by Stripe, Inc. The App does not bundle or redistribute it: the payment form loads it from Stripe's servers each time it opens. Stripe is a trademark of Stripe, Inc.

## Device firmware

The App can update the firmware on a SlashVibe device. The source code of the screen firmware is in the [SlashVibe_Screen](https://github.com/SlashVibeTeam/SlashVibe_Screen) repository, which has its own third-party notices.
