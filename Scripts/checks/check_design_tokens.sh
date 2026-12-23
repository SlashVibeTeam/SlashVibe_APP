#!/bin/zsh

# Design token check: Features must not hardcode font sizes; use the semantic font sizes from Typography
# (display / pageTitle / chapterTitle / sectionTitle / body / control / caption / micro / mono / symbol).
# Exceptions: the onboarding pages (reading proportions are handled separately) and PluginDeviceScreen (drawn for the device's 800×480 screen).
#
# Scroll check: every SwiftUI scroll area in the app is SVScrollView (docs/modules/App/design-system.md#scrolling).
# Outside DesignSystem/Components/Layout/SVScrollView*.swift, Sources/SlashVibeApp must not contain a bare
# `ScrollView(` / `ScrollView {` (ScrollViewReader and NSScrollView are fine), `showsIndicators:`,
# `.scrollIndicators(` with anything other than `.never` (a TextEditor hides its scrollers with `.never`), or
# `scrollerStyle`. Comment lines are skipped.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
APP="$ROOT_DIR/Sources/SlashVibeApp"
FEATURES="$APP/Features"
failed=0

hits=$(grep -rnE 'Typography\.(geist|spaceGrotesk)\(size|\.system\(size:' "$FEATURES" --include='*.swift' \
    | grep -v '/Features/Onboarding/' \
    | grep -v '/Features/Plugins/PluginDeviceScreen.swift' || true)

if [[ -n "$hits" ]]; then
    print -r -- "design tokens: hard-coded font sizes in Features (use Typography roles):"
    print -r -- "${hits//$ROOT_DIR\//}"
    failed=1
fi

scroll_hits=$(grep -rnE '(^|[^A-Za-z0-9_])ScrollView[[:space:]]*[({]|showsIndicators[[:space:]]*:|\.scrollIndicators\(|scrollerStyle' \
        "$APP" --include='*.swift' \
    | grep -vE '/DesignSystem/Components/Layout/SVScrollView[^/]*\.swift:' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' \
    | grep -vE '^[^:]+:[0-9]+:.*\.scrollIndicators\([[:space:]]*\.never[^A-Za-z0-9_]' || true)

if [[ -n "$scroll_hits" ]]; then
    print -r -- "design tokens: scroll areas outside SVScrollView (use SVScrollView; a TextEditor takes .scrollIndicators(.never)):"
    print -r -- "${scroll_hits//$ROOT_DIR\//}"
    failed=1
fi

if (( failed )); then
    exit 1
fi
print "design tokens check: OK"
