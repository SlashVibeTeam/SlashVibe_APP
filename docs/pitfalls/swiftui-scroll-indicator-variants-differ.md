# SwiftUI ways of hiding scroll bars differ by system setting and macOS version

## Symptom

- A scroll area that looks clean on a trackpad shows a 17pt standing scroll bar, or an empty 17pt gutter, for a user with a mouse or with "Show scroll bars: Always". Content in that area is 17pt narrower than the design.
- The same code behaves differently on two macOS versions: `showsIndicators: false` hid the bar completely on macOS 27, while on the system tested in October 2026 it still left a 17pt gutter under standing scroll bars.
- After code reached into the `NSScrollView` and set `scrollerStyle = .overlay`, the thin bar showed for a moment, then a standing bar came back, and the content's right edge was cut off by 13pt.

## Root cause

SwiftUI's indicator values are requests the system may override, and only one of them is a hard rule:

| Written | Trackpad / "When scrolling" | Mouse / "Always" |
|---|---|---|
| default, `showsIndicators: true`, `.visible` | thin bar while scrolling, no width | 17pt standing bar, content narrower |
| `.scrollIndicators(.hidden)` | none | 17pt standing bar (the system overrides `.hidden`) |
| `showsIndicators: false` | none | none on macOS 27; a 17pt gutter on an earlier system |
| `.scrollIndicators(.never)` | none, no width | none, no width |

`.visible` does not keep a bar on screen either: under "When scrolling" it still shows only while scrolling.

Setting `scrollerStyle` on the `NSScrollView` behind a SwiftUI `ScrollView` races the system: the style reads back `.overlay`, then the system restores the preferred style 0.1–0.2 s later. SwiftUI has already laid its content out for the old clip width, so the content stays 300pt wide inside a 287pt clip (13pt cut off), or keeps a gutter that is no longer needed.

## Clues

- Reproduce without changing the machine's setting: launch the app or a probe with the argument `-AppleShowScrollBars Always` (or `WhenScrolling` / `Automatic`); it overrides the global default for that process only.
- On the `NSScrollView` (found with `enclosingScrollView` from a marker view in the content), `hasVerticalScroller`, `scrollerStyle` and `contentView.frame.width` tell which case it is: `.never` reads `hasVerticalScroller == false` with the full width.
- A clip width smaller than the SwiftUI content width means the style was changed after layout.

## Rules

- **Hide system scroll bars with `.scrollIndicators(.never)` only.** Do not use `showsIndicators: false` or `.hidden`, and do not stack two of them "to be safe". In the app this is inside `SVScrollView`; a `TextEditor` takes `.never` directly.
- **Never write `scrollerStyle` on a scroll view SwiftUI owns.** Draw what is needed on top (the `SVScrollView` thumb) instead of restyling AppKit's scroller.
- **Check every scroll change under `-AppleShowScrollBars Always`**, not only on the trackpad's default.
- `Scripts/checks/check_design_tokens.sh` rejects a bare `ScrollView`, `showsIndicators:`, `.scrollIndicators(` other than `.never`, and `scrollerStyle` outside `SVScrollView`.

## Related

- Related: [[modules/App/design-system]]
- Implemented by: `Sources/SlashVibeApp/DesignSystem/Components/Layout/SVScrollView.swift`
- Tests: `Tests/SlashVibeTests/AppShell/Integration/SVScrollViewTests.swift`
