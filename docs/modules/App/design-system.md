# Design system rules

Feature views use the design system as it is: semantic tokens and one component for each kind of control. A view adds no private chrome, no parallel token stack, and no default focus ring.

## Tokens

- The only source of visual tokens is `Theme` and `Typography` in `DesignSystem/`.
- **Type, radius, spacing** use semantic roles only. Type is `Typography.display / pageTitle / chapterTitle / emptyTitle / sectionTitle / body / control / caption / micro / badgeDigit / mono / symbol(_:)`. Corner radius is `Theme.Radius.card / control / small / dialog` (plus `badge` for floating layers, and `window`, the system window corner, for shapes concentric with it), with `Capsule()` for tags. Spacing is `Theme.Spacing.xxs…page`, a 4/8-based scale: a value off the scale rounds down inside a control and up between blocks. `Scripts/checks/check_design_tokens.sh` rejects hard-coded font sizes in `Features`, except onboarding and `PluginDeviceScreen`.
- The recording capsule and the learned-word toast use `Typography.Compact`; the simulated device window uses the main-window `Typography` roles; onboarding uses `Typography.onboarding(size:)`.
- **Accent.** `Theme.Colors.accent` (`#72FF47` dark / `#111111` light) and `logoAccent` (`#72FF47` dark / `#3CC700` light) are the brand accent roles. An accent button is a green outline with green text at night and a solid `accentFill` (`#72FF47`) with dark text by day (`SVButton` variants).
- **Text roles** on form surfaces (Settings sheets, the status-bar popover):

| Role | Token | Use for |
|---|---|---|
| Primary | `textPrimary` (`inkPrimary`) | page titles, row values, toggle titles, primary buttons |
| Secondary | `textSecondary` (`ink2`) | field labels, change links, secondary buttons, inactive sidebar items |
| Muted | `textMuted` (`inkMuted` / `ink3`) | section labels, hints, placeholders, empty states, subtitles |

`ink4` is not readable on dark surfaces: decoration only.

## Controls

Each kind of control has exactly one implementation under `DesignSystem/Components/`.

| Intent | Component |
|---|---|
| Text or icon button on pages and in settings rows | `SVPageButton` → `SVButton` |
| Button inside a dialog, page header, or auth form | `SVOverlayButton` → `SVButton` |
| Inline text link | `SVLink` |
| Icon-only button (close, paging, delete, play) | `SVIconButton`; close is `SVIconButton.close`, with a 40pt hit area |
| Dialog and confirmation | `SVDialog`, `SVConfirmDialog`. With a fixed height the title and footer stay put and only the middle scrolls, in `SVScrollView(corner: .dialog)` |
| Toggle | `SVSwitch` |
| Busy mark for work that may end at once | `SVDelayedBusy`: it tells its content to show busy only after 400 ms of continuous work, so quick work never flashes a spinner |
| Dropdown | `SVSelect`; past ten rows, or the room the window leaves, its menu scrolls and opens on the selected item. An option's `gloss` names it again in the interface language. The one exception is the keymap page's `KeymapMenuPanel`, which carries position notes and keyboard navigation; past the room the window leaves it scrolls and opens on the current choice too, and the arrow keys keep the highlighted row in view. Both it and the shortcut recorder use the window menu layer (`SVMenuHost`) so an outside click or Escape closes them |
| Text input | `FormField`, in place of `.textFieldStyle(.roundedBorder)` outside the design system |
| Scroll area | `SVScrollView(corner:)`, vertical only; see [Scrolling](#scrolling) |
| Group of settings rows | `SVSettingsCard` (with card chrome), `SVSettingsRowStack` (without) |

- **Focus rings.** Desktop controls replace the system blue keyboard focus ring: `SVButton` draws `svFocusRing` (a 2px accent stroke, 2pt from the control) and calls `focusEffectDisabled()` (macOS 14+); the other components (`SVMenuRow`, `SVLink`, `SVIconButton`) use their own button style plus `.focusable(false)`. A new interactive component follows one of the two patterns.
- **Surfaces.** Cards and blocks are soft fill only, with no stroke: `AppSurface` and `.appBordered(...)` default to `showsBorder: false`. A control that needs chrome draws its own 1px `nightBorder` (inputs, dropdowns) and switches it to 2px `accentFill` on focus; `ruleSoft` hairlines are section rules and surface outlines, not settings-row dividers.
- **Settings rows.** The stack draws the lines between rows, never the row: one `Theme.Colors.divider` hairline between adjacent rows in an `SVSettingsCard` or `SVSettingsRowStack`, none above the first or below the last, whichever rows are present. A custom row joins with `svSettingsStackRow()`. Content that is not a row, such as a caption under a row, draws no line and stays with the row above it.
- **Alignment.** A block that must align pixel-for-pixel with another gets no fixed width for the whole. Fix the aligned part's width and give the block `fixedSize(horizontal:)`, so longer content grows away from the aligned edge (`AccountMenuPopover`). Check the longest UI language (English) at the minimum window width, `Theme.Layout.minWindowWidth`. The failure this avoids is in [Content wider than its frame](../../pitfalls/swiftui-frame-overflow-shifts-layout.md).

## Scrolling

Every SwiftUI scroll area is `SVScrollView`. The system scroll bars never show, the edge that still hides content fades, and one thin design-system bar appears while the user scrolls or points at the area.

- **No system scroll bars.** `SVScrollView` uses `.scrollIndicators(.never)`, the only value that hides them and takes no width on every macOS version and "Show scroll bars" setting ([why](../../pitfalls/swiftui-scroll-indicator-variants-differ.md)). Content too wide for its area wraps instead of scrolling sideways.
- **Edge fade.** An edge that still hides content fades over `min(Theme.Layout.scrollEdgeFade, viewport / 4)`. Content that fits does not fade.
- **Scroll bar.** A `Theme.Colors.scrollThumb` capsule, shown only when the content overflows. It fades in on scroll or pointer entry and out `OverlayMotion.scrollThumbHideDelay` after the last activity. It can be dragged; only the thumb takes the pointer. It is hidden from accessibility.
- **Concentric with the container corner.** The bar's centerline lies the container's corner radius inside the container's trailing edge, so its rounded ends share the corner's center at each end of travel. The caller names the container: `.window` (default; pages), `.dialog` (`SVDialog` fixed-height middle), or `.container(radius:trailingOutset:)` for any other rounded box.
- **Room for the bar.** Content at the trailing edge that the bar must not crowd keeps `corner.thumbClearance`.
- **Pinned to the end.** `SVScrollView(pinsToEnd: true)` opens at the end of its content and, while the end is in view, stays there as content arrives or the area changes height. Scrolled away from the end, it stays where the user left it until they scroll back (the plugin Output tab).
- **Disabled scrolling shows nothing.** Under `.scrollDisabled(true)` there is no bar and no fade.
- **Lookup failure.** The bar and fade read the `NSScrollView` behind the SwiftUI one. If it cannot be found, the area logs a `.ui` error and falls back to the system scroll bars.
- **Exceptions.** A `TextEditor` takes `.scrollIndicators(.never)` directly. System `NSMenu`s and plugin web pages keep their own behavior. The Stripe payment page hides its scroll bar in CSS and fades its bottom edge ([Stripe form](../Account/account-api.md#stripe-form)).
- **Check.** `Scripts/checks/check_design_tokens.sh` rejects a bare `ScrollView`, `showsIndicators:`, `.scrollIndicators(` other than `.never`, and `scrollerStyle` outside `SVScrollView*.swift`.

## Appearance

The app defaults to dark; the account menu switches between dark and light (`app.appearance`). Each surface pins the selected scheme at its root instead of following the system.

- **SwiftUI surfaces** (main window, StatusBar, sheets) call `.appLockedAppearance()` once at the root; it resolves the selected scheme to an explicit `preferredColorScheme`.
- **A floating `NSPanel`** takes the lock only from `SwiftUIFloatingPanelHost` (default `.lockedDark`, `darkAqua`). A new overlay goes through that host; no appearance modifier on leaf overlay views.

## Floating panels

- Build a borderless overlay panel on `SwiftUIFloatingPanelHost`. SwiftUI owns the content size: `.frame` or intrinsic layout, with `NSHostingController.sizingOptions = [.preferredContentSize]` in `.intrinsic` mode (`[.intrinsicContentSize]` in `.manual` mode).
- Controllers decide visibility only, and call `prepareForDisplay()` before `orderFront`. Panel geometry follows `preferredContentSize` updates (`didSet` in `FloatingPanelHostingController`) while visible.
- Do not call `panel.setContentSize` from a Combine sink: it races SwiftUI layout and triggers AppKit `layoutSubtreeIfNeeded` recursion warnings.
- Clip the shape before the shadow (`floatingPanelSurface(...)`) to avoid rectangular shadow artifacts.
- The home window keeps `isMovableByWindowBackground = false`, set by `HomeWindowConfigurator`, so content and button areas do not drag the window.
- A panel that can move or resize uses `FloatingPanelPlacementState`: once the user drags it, size changes clamp to the visible screen instead of snapping back to the default anchor.

## Related

- Related: [[modules/App/overview]]
