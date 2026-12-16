#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
target="$HOME/Applications/SlashVibe Screen Probe.app"
source_file=Tests/E2E/Probe/ScreenProbe.swift
identity="${SIGNING_IDENTITY:--}"
digest="$(shasum -a 256 "$source_file" Scripts/testing/install_screen_probe.sh | shasum -a 256 | cut -d' ' -f1)-$identity"
if [[ -e "$target" ]]; then
    if [[ ! -f "$target/Contents/Resources/probe-version" ]]; then
        echo "Refusing to replace an unrelated app at $target" >&2
        exit 1
    fi
    if [[ "$(cat "$target/Contents/Resources/probe-version")" == "$digest" ]] && codesign --verify "$target"; then
        echo "Already installed at $target"
        exit 0
    fi
fi
mkdir -p "$HOME/Applications"
stage="$(mktemp -d "$HOME/Applications/.screen-probe.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/SlashVibe Screen Probe.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
swiftc "$source_file" -o "$app/Contents/MacOS/ScreenProbe"
echo "$digest" > "$app/Contents/Resources/probe-version"
python3 - "$app/Contents/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], 'wb') as out:
    plistlib.dump(dict(CFBundleExecutable="ScreenProbe", CFBundleIdentifier="local.slashvibe.screen-probe",
                       CFBundleName="SlashVibe Screen Probe", CFBundlePackageType="APPL", LSUIElement=True), out)
PY
codesign --force --sign "$identity" "$app"
codesign --verify "$app"
if [[ -e "$target" ]]; then mv "$target" "$stage/previous.app"; fi
mv "$app" "$target" || { mv "$stage/previous.app" "$target"; exit 1; }
echo "Installed at $target"
