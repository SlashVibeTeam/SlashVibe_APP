#!/usr/bin/env python3
"""Exports the device screen's agent icons into the App's asset catalog.

The device draws an agent card's icon from the LVGL image arrays in
SlashVibe_Screen `assets/agent_icons/<id>.c`, chosen by the card's provider
code in `sv_ui_mission_agent_icon()`. This script writes those exact pixels
as PNG image sets, so the App shows the picture the device shows. The arrays
are the source, not the PNGs under `simulator/assets/agent_logos/`: some
arrays were drawn from other artwork and differ from those PNGs.

Inputs, all from the pinned firmware revision (`SCREEN_REVISION` in
build_firmware_screen.sh), read from .build/firmware-deps/screen-<revision>/:
  - the provider codes the App can send (ScreenTaskProviderCode.swift, this repo),
  - the provider-code -> icon table of `sv_ui_mission_agent_icon()`,
  - each icon's array and descriptor.

Outputs (deterministic: the same inputs give byte-identical files):
  - Sources/SlashVibeApp/Resources/Assets.xcassets/AgentIcons/<Asset>.imageset/
  - Sources/SlashVibeApp/Resources/ThirdPartyNotices/lobe-icons-LICENSE.txt
  - Scripts/firmware-screen/agent_icons_provenance.json

Rerun after bumping SCREEN_REVISION. Python 3 standard library only.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import struct
import sys
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUILD_SCRIPT = ROOT / "Scripts/firmware-screen/build_firmware_screen.sh"
PROVIDER_CODES_SWIFT = ROOT / "Sources/SlashVibeDeviceProtocols/Screen/Display/ScreenTaskProviderCode.swift"
CATALOG_FOLDER = ROOT / "Sources/SlashVibeApp/Resources/Assets.xcassets/AgentIcons"
LICENSE_OUT = ROOT / "Sources/SlashVibeApp/Resources/ThirdPartyNotices/lobe-icons-LICENSE.txt"
PROVENANCE_OUT = ROOT / "Scripts/firmware-screen/agent_icons_provenance.json"
REPOSITORY = "https://github.com/SlashVibeTeam/SlashVibe_Screen"

# Firmware icon id -> asset name. Every icon that a provider code of ScreenTaskProviderCode selects must be listed here;
# the asset names are the ones AgentIcon.swift maps provider codes to, which AgentConnectionTests checks against
# the provider_codes this script records in agent_icons_provenance.json.
ICON_ASSETS = {
    "claude_code": "AgentIconClaudeCode",
    "codex": "AgentIconCodex",
    "gemini_cli": "AgentIconGeminiCLI",
    "grok_bot": "AgentIconGrokBot",
    "opencode": "AgentIconOpenCode",
}

# The one descriptor layout this exporter reads: unpremultiplied ARGB8888 (BGRA bytes), SV_AGENT_ICON_SIZE_PX square.
DESCRIPTOR = {
    "magic": "LV_IMAGE_HEADER_MAGIC",
    "cf": "LV_COLOR_FORMAT_ARGB8888",
    "w": "SV_AGENT_ICON_SIZE_PX",
    "h": "SV_AGENT_ICON_SIZE_PX",
    "stride": "SV_AGENT_ICON_SIZE_PX * 4",
    "data_size": "sizeof(s_pixels)",
    "data": "s_pixels",
}

NAMESPACE_FREE_FOLDER = {"info": {"author": "xcode", "version": 1}, "properties": {"provides-namespace": False}}


def fail(message: str) -> None:
    sys.exit(f"export_agent_icons: {message}")


def read_revision() -> str:
    match = re.search(r"^SCREEN_REVISION=([0-9a-f]{40})$", BUILD_SCRIPT.read_text(), re.MULTILINE)
    if not match:
        fail(f"no SCREEN_REVISION=<40-hex> line in {BUILD_SCRIPT.relative_to(ROOT)}")
    return match.group(1)


def firmware_root(revision: str) -> Path:
    root = ROOT / ".build/firmware-deps" / f"screen-{revision}"
    if not (root / "assets/agent_icons/agent_icons.h").is_file():
        fail(f"firmware sources for {revision} are not at {root.relative_to(ROOT)}.\n"
             "Run Scripts/firmware-screen/build_firmware_screen.sh (it fetches them), or extract "
             f"{REPOSITORY}/tarball/{revision} there with the top folder stripped.")
    return root


def app_provider_codes() -> dict[str, int]:
    cases = dict((name, int(value)) for name, value in
                 re.findall(r"^\s*case\s+(\w+)\s*=\s*(\d+)\s*$", PROVIDER_CODES_SWIFT.read_text(), re.MULTILINE))
    if not cases or cases.get("unknown") != 0:
        fail(f"cannot read the provider codes from {PROVIDER_CODES_SWIFT.relative_to(ROOT)}")
    return cases


def firmware_icon_by_code(firmware: Path) -> dict[int, str]:
    header = (firmware / "components/sv_hostlink/include/slashvibe_hostlink_types.h").read_text()
    codes = {name: int(value) for name, value in re.findall(r"(SLASHVIBE_PROVIDER_\w+)\s*=\s*(\d+)", header)}
    renderer = (firmware / "apps/dashboard/assets/renderer/slashvibe_provider_assets.c").read_text()
    body = re.search(r"sv_ui_mission_agent_icon\s*\([^)]*\)\s*\{(.*?)\n\}", renderer, re.DOTALL)
    if not body:
        fail("sv_ui_mission_agent_icon() not found in slashvibe_provider_assets.c")
    table = re.findall(r"\[(SLASHVIBE_PROVIDER_\w+)\]\s*=\s*&sv_agent_icon_(\w+)", body.group(1))
    if not table:
        fail("sv_ui_mission_agent_icon() has no [provider] = &sv_agent_icon_<id> entries")
    return {codes[name]: icon for name, icon in table}


def icon_size(firmware: Path) -> int:
    match = re.search(r"SV_AGENT_ICON_SIZE_PX\s*=\s*(\d+)", (firmware / "assets/agent_icons/agent_icons.h").read_text())
    if not match:
        fail("SV_AGENT_ICON_SIZE_PX not found in agent_icons.h")
    return int(match.group(1))


def read_icon(source: Path, icon: str, size: int) -> bytes:
    """Returns the icon as RGBA rows, straight (not premultiplied) alpha, as LVGL ARGB8888 stores it."""
    text = source.read_text()
    descriptor = re.search(r"const lv_image_dsc_t sv_agent_icon_" + icon + r"\s*=\s*\{(.*?)\n\};", text, re.DOTALL)
    if not descriptor:
        fail(f"{source.name}: no sv_agent_icon_{icon} descriptor")
    body = descriptor.group(1)
    names = re.findall(r"\.(\w+)\s*=", body)
    values = {name: re.sub(r"\s+", " ", value).strip()
              for name, value in re.findall(r"\.(\w+)\s*=\s*([^\s,{}][^,{}]*)", body)}
    # Any other field, such as `.flags = LV_IMAGE_FLAGS_PREMULTIPLIED`, changes how the pixels must be read.
    if sorted(names) != sorted(["header", *DESCRIPTOR]) or values != DESCRIPTOR:
        fail(f"{source.name}: descriptor fields are not exactly .header plus {DESCRIPTOR}; this exporter reads only that layout")
    array = re.search(r"s_pixels\[\]\s*=\s*\{(.*?)\};", text, re.DOTALL)
    if not array:
        fail(f"{source.name}: no s_pixels array")
    bgra = bytes(int(value, 16) for value in re.findall(r"0x([0-9a-fA-F]{2})", array.group(1)))
    if len(bgra) != size * size * 4:
        fail(f"{source.name}: {len(bgra)} bytes, expected {size}x{size}x4")
    rgba = bytearray(len(bgra))
    rgba[0::4], rgba[1::4], rgba[2::4], rgba[3::4] = bgra[2::4], bgra[1::4], bgra[0::4], bgra[3::4]
    return bytes(rgba)


def source_note(source: Path) -> str:
    """The first line of the array's header comment, which names the artwork it was converted from."""
    match = re.match(r"/\*\s*(.*)", source.read_text())
    if not match:
        fail(f"{source.name}: no header comment naming the artwork's origin")
    return match.group(1).strip()


def is_white_glyph(rgba: bytes) -> bool:
    """A glyph drawn white for the device's dark screen: every visible pixel is pure white. The App renders it as a
    template so it takes the text color and stays readable in the light appearance."""
    visible = [rgba[i:i + 3] for i in range(0, len(rgba), 4) if rgba[i + 3] > 0]
    return bool(visible) and all(pixel == b"\xff\xff\xff" for pixel in visible)


def png(rgba: bytes, size: int) -> bytes:
    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    stride = size * 4
    raw = b"".join(b"\x00" + rgba[row * stride:(row + 1) * stride] for row in range(size))
    header = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(raw, 9))
            + chunk(b"IEND", b""))


def write_json(path: Path, value: object) -> None:
    path.write_text(json.dumps(value, indent=2) + "\n")


def main() -> None:
    argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter).parse_args()
    revision = read_revision()
    firmware = firmware_root(revision)
    size = icon_size(firmware)
    icon_by_code = firmware_icon_by_code(firmware)

    codes_by_icon: dict[str, list[int]] = {}
    for name, code in sorted(app_provider_codes().items(), key=lambda item: item[1]):
        if code == 0:
            continue
        icon = icon_by_code.get(code)
        if icon is None:
            fail(f"the firmware draws no icon for provider code {code} ({name})")
        codes_by_icon.setdefault(icon, []).append(code)
    if set(codes_by_icon) != set(ICON_ASSETS):
        fail(f"ICON_ASSETS lists {sorted(ICON_ASSETS)}, the App's provider codes select {sorted(codes_by_icon)}")

    # Read and check every input before writing, so a bad array leaves the previous export intact.
    exports = []
    for icon, asset in ICON_ASSETS.items():
        source = firmware / "assets/agent_icons" / f"{icon}.c"
        rgba = read_icon(source, icon, size)
        exports.append((icon, asset, source, rgba, is_white_glyph(rgba)))
    license_source = firmware / "assets/agent_icons/LICENSE.lobehub.txt"
    if not license_source.read_text().startswith("MIT License"):
        fail(f"{license_source.relative_to(firmware)} is no longer the MIT license; review the notice before exporting")

    if CATALOG_FOLDER.exists():
        shutil.rmtree(CATALOG_FOLDER)
    CATALOG_FOLDER.mkdir(parents=True)
    write_json(CATALOG_FOLDER / "Contents.json", NAMESPACE_FREE_FOLDER)

    icons = {}
    for icon, asset, source, rgba, template in exports:
        imageset = CATALOG_FOLDER / f"{asset}.imageset"
        imageset.mkdir()
        (imageset / f"{asset}.png").write_bytes(png(rgba, size))
        properties = {"template-rendering-intent": "template" if template else "original"}
        write_json(imageset / "Contents.json", {
            "images": [{"filename": f"{asset}.png", "idiom": "universal", "scale": "2x"}],
            "info": {"author": "xcode", "version": 1},
            "properties": properties,
        })
        icons[asset] = {
            "source": f"assets/agent_icons/{icon}.c",
            "source_sha256": hashlib.sha256(source.read_bytes()).hexdigest(),
            "origin": source_note(source),
            "template": template,
            "provider_codes": codes_by_icon[icon],
        }
    LICENSE_OUT.write_bytes(license_source.read_bytes())

    write_json(PROVENANCE_OUT, {
        "repository": REPOSITORY,
        "revision": revision,
        "firmware_version": (firmware / "version.txt").read_text().strip(),
        "icon_size_px": size,
        "scale": "2x",
        "license": {"source": "assets/agent_icons/LICENSE.lobehub.txt",
                    "copied_to": str(LICENSE_OUT.relative_to(ROOT))},
        "icons": icons,
    })
    print(f"Exported {len(icons)} agent icons from SlashVibe_Screen {revision[:12]} into "
          f"{CATALOG_FOLDER.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
