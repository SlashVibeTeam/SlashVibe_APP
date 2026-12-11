# Runtime language switching with String Catalogs: String(localized:locale:) ignores locale for lookup

## Symptom

- Switching the in-app language (for example, to English on a Chinese macOS system, or vice versa) leaves some strings stuck in the system language.
- Calling `String(localized: "key", table: "T", bundle: .main, locale: Locale(identifier: "en"))` still returns the system-language translation, as if `locale:` had no effect.
- After a switch, a label in onboarding or a floating panel keeps the old language until something else redraws it, while the rest of the same screen has switched.
- Even when `Info.plist` restricts `CFBundleLocalizations` to `["en"]` while both `en.lproj` and `zh-Hans.lproj` exist in the bundle, `Bundle.main.preferredLocalizations` inside the app process still returns `["zh-Hans"]`.

## Root cause

- The `locale:` parameter of `String(localized:table:bundle:locale:comment:)` controls **interpolation formatting only**, not table lookup; lookup still follows bundle localization resolution (available `.lproj` directories ∩ user language preferences).
- A switch does not rebuild the view tree: `InterfaceLocalizedContent` and `AppAppearanceModifier` (`AppSurface.swift`) only rewrite the `\.locale` environment. `L10n` reads the language from `AppLocale`, not from the environment, so a view whose `body` reads `L10n` copy but nothing locale-dependent is not invalidated and keeps its old text.
- `CFBundleLocalizations` declares localizations the app handles manually (feeding System Settings' per-app language picker); it does not constrain runtime `.lproj` resolution inside the app process.
- `UserDefaults.register(defaults: ["AppleLanguages": ...])` does not change `CFBundle` resolution, and mutating `AppleLanguages` in-process is unreliable.

## Clues

- Loading the same `.app` out-of-process with `Bundle(path:)` can report `preferredLocalizations` honoring `CFBundleLocalizations` while the running app process does not; always trust in-process measurements.
- Run `./Scripts/checks/check_localization.sh` (or `LocalizationCoverageTests`) to verify missing keys: `String(localized:)` echoes the raw key silently when missing, while `L10n.string` triggers `preconditionFailure`.

## Rules

- **Route all UI copy through `L10n` accessors and use only the two verified runtime lookup paths:**
  1. `String(localized: LocalizedStringResource("key", table: "T", locale: AppLocale.resolutionLocale, bundle: .main))` — `LocalizedStringResource.locale` controls table lookup at runtime (macOS 13+; used by `L10n+*.swift`).
  2. Look up through the target `.lproj` sub-bundle: `Bundle.main.url(forResource: lang, withExtension: "lproj")` → `Bundle(url:)` → `localizedString(forKey:value:table:)` (used by `L10n.string` and `L10n.resolve`).
- **Keep language resolution in one source of truth (`AppLocale.resolvedIdentifier`).** Use the persisted user selection (`AppPreferenceKeys.Locale.selection`) first, falling back to `Config/Info.plist`'s `CFBundleLocalizations` ∩ `Locale.preferredLanguages`; call sites never construct a lookup `Locale` on their own.
- **A view that reads `L10n` copy in its `body` must be redrawn by a switch, one of two ways.** A switch does not rebuild views under `InterfaceLocalizedContent` (floating panels) or `appLockedAppearance()` (windows). Either the view depends on `\.locale` itself — declare `@Environment(\.locale) private var interfaceLocale` and read it in `body` (`let _ = interfaceLocale`) — or a container above it rebuilds on a switch with `.id(interfaceLocale.identifier)`, as `SettingsContinuousView` does for the settings chapters. Verify a switch with `rasterAcrossLanguageSwitch` in `Tests/SlashVibeTests/Localization/LanguageSwitchRaster.swift`: the view switched from zh-Hans to en must draw the same pixels as one created in English.
- **Add every new key to its `.xcstrings` catalog manually.** Xcode compile-time extraction is disabled (`LM_COMPILE_TIME_EXTRACTION = NO`), and `Scripts/checks/check_localization.sh` (run by `run_tests.sh`) verifies call-site keys, stale entries, and declared-language completeness in both directions.

## Related

- Implemented by: `Sources/SlashVibeApp/Localization/AppLocale.swift`
- Implemented by: `Sources/SlashVibeApp/Localization/L10n.swift`
- Implemented by: `Scripts/checks/check_localization.sh`
- Tests: `Tests/SlashVibeTests/Localization/LocalizationCoverageTests.swift`
- Tests: `Tests/SlashVibeTests/Onboarding/OnboardingLanguageSwitchTests.swift` and the other callers of `rasterAcrossLanguageSwitch`
