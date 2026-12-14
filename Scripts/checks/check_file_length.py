#!/usr/bin/env python3
"""Single-file length guard.

Every Swift file under Sources/ (except the Localization word tables) has a
trigger at TRIGGER non-blank, non-comment lines — the same metric oxlint's
`max-lines` uses with skipBlankLines + skipComments. Counting is line-level
approximation: string literals are not lexed, so a `//`-leading line inside a
multiline string is miscounted as a comment (rare; the slack is small).

The trigger is not a verdict on the design. A file above it is allowed as long
as it has a recorded ceiling in FILE_BUDGETS. The ceiling is a reviewed number,
not a rule about how the code should be shaped: raise or lower it in the
change that needs it. The script fails only when a file exceeds its recorded
ceiling, or when a file is above the trigger with no recorded ceiling.
Splitting or keeping a file is the change's design decision, not the script's.

An in-file marker records the reason near the code (within the first
MARKER_HEADER_LINES lines). It is optional for budgeted files — ceilings that
predate the rule have none — and when present it must carry a reason:

    // file-length-exempt: <reason>

The script only checks that a reason is recorded; it does not judge whether the
decision is right. For the review, a file with several primary types, mixed
concerns or MARK sections that share no private state usually earns a split; a
single cohesive type, a declarative table or a concurrency/lifecycle boundary
usually earns a ceiling and a marker reason.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
SCAN_DIR = ROOT / "Sources"

TRIGGER = 400
MARKER_HEADER_LINES = 5
MARKER = re.compile(r"^//\s*file-length-exempt:\s*(.*)$")

# The vocabulary table files are pure key declarations (the Swift side of the L10n tables); splitting is meaningless.
EXEMPT_DIRS = [
    SCAN_DIR / "SlashVibeApp/Localization",
]

# Effective-line ceilings for files above the trigger. A ceiling is a reviewed number: raise or lower it in the change
# that needs it, and explain the change in the review. Entries for files that no longer exist must be removed.
FILE_BUDGETS: dict[str, int] = {
    "Sources/SlashVibeApp/Composition/AppDependencies.swift": 438,
    "Sources/SlashVibeApp/Features/Dictionary/DictionaryImportOverlayView.swift": 526,
    "Sources/SlashVibeApp/Features/Dictionary/DictionaryPageView.swift": 662,
    "Sources/SlashVibeApp/Features/Onboarding/OnboardingFlowView.swift": 773,
    "Sources/SlashVibeApp/Features/Plugins/PluginsPageView.swift": 878,
    "Sources/SlashVibeApp/Features/Records/RecordsPageView.swift": 539,
    "Sources/SlashVibeApp/Features/Settings/Keymap/SettingsButtonsChapter.swift": 1072,
    "Sources/SlashVibeApp/Features/Settings/SettingsContinuousView.swift": 441,
    "Sources/SlashVibeApp/Overlays/AgentIsland/AgentIslandModel.swift": 898,
    "Sources/SlashVibeApp/Overlays/AgentIsland/IslandSessionCard.swift": 683,
    "Sources/SlashVibeApplication/AgentMonitoring/Writeback/CodexIPCRouteIngress.swift": 411,
    "Sources/SlashVibeApplication/DevicePlugins/DevicePluginCoordinator.swift": 546,
    "Sources/SlashVibeApplication/DevicePlugins/DevicePluginDisplayCoordinator.swift": 1257,
    "Sources/SlashVibeApplication/DevicePlugins/DevicePluginProcessCoordinator.swift": 677,
    "Sources/SlashVibeApplication/Display/DisplayCoordinator.swift": 1203,
    "Sources/SlashVibeApplication/Display/ScreenSettingsCoordinator.swift": 649,
    "Sources/SlashVibeApplication/FirmwareUpdate/ScreenFirmwareUpdateCoordinator.swift": 626,
    "Sources/SlashVibeApplication/Onboarding/DeviceTutorialCoordinator.swift": 1119,
    "Sources/SlashVibeApplication/Voice/VoiceCaptureSessionRunner.swift": 1355,
    "Sources/SlashVibeDeviceBridge/ScreenFirmwareUpdateOTAControlWire.swift": 467,
    "Sources/SlashVibeDeviceClient/DeviceRuntimeIPC/DeviceRuntimeIPCClient.swift": 566,
    "Sources/SlashVibeDeviceClient/DeviceRuntimeIPC/DeviceRuntimeIPCConnection.swift": 499,
    "Sources/SlashVibeDeviceProtocols/USBHDLC/USBSnapshotTransaction.swift": 509,
    "Sources/SlashVibeDeviceRuntimeCore/DeviceRuntimeIPC/DeviceRuntimeIPCServer.swift": 575,
    "Sources/SlashVibeDeviceRuntimeCore/FirmwareUpdate/ScreenFirmwareUpdateControlServer.swift": 658,
    "Sources/SlashVibeDeviceRuntimeCore/Transport/CDCConnection.swift": 795,
    "Sources/SlashVibeDeviceRuntimeCore/Transport/CDCTransport.swift": 2180,
    "Sources/SlashVibeInfrastructure/AgentMonitoring/Hooks/HookInstaller.swift": 586,
    "Sources/SlashVibeInfrastructure/AgentMonitoring/IPC/CodexIPCReplyClient.swift": 809,
    "Sources/SlashVibeInfrastructure/AgentMonitoring/Providers/Claude/ClaudeObservationAdapter.swift": 415,
    "Sources/SlashVibeInfrastructure/AgentMonitoring/Providers/OpenCode/OpenCodeObservationAdapter.swift": 429,
    "Sources/SlashVibeInfrastructure/AgentMonitoring/ReadLayer/Codex/CodexRolloutParser.swift": 612,
    "Sources/SlashVibeInfrastructure/DevicePlugins/DevicePluginLinkServer.swift": 696,
    "Sources/SlashVibeInfrastructure/Voice/FocusedTextTranscriptPublisher.swift": 657,
    "Sources/SlashVibeInfrastructure/WindowSwitch/SystemWindowSwitcher.swift": 604,
}


def effective_lines(text: str) -> tuple[int, int]:
    """Return (effective, total) lines: non-blank, outside comments."""
    total = 0
    effective = 0
    block_depth = 0
    for raw in text.splitlines():
        total += 1
        s = raw.strip()
        if block_depth > 0:
            while True:
                close = s.find("*/")
                open_ = s.find("/*")
                if close != -1 and (open_ == -1 or close < open_):
                    block_depth -= 1
                    s = s[close + 2:]
                    continue
                if open_ != -1:
                    block_depth += 1
                    s = s[open_ + 2:]
                    continue
                break
            if s.strip():
                effective += 1
            continue
        if not s:
            continue
        if s.startswith("//"):
            continue
        if "/*" in s:
            s, opened = strip_inline_block_open(s, block_depth)
            block_depth = opened
            if s.strip():
                effective += 1
            continue
        effective += 1
    return effective, total


def strip_inline_block_open(s: str, depth: int) -> tuple[str, int]:
    """Consume `/*`/`*/` pairs from a line, tracking depth across the line."""
    while True:
        open_ = s.find("/*")
        close = s.find("*/")
        if open_ != -1 and (close == -1 or open_ < close):
            depth += 1
            s = s[open_ + 2:]
            continue
        if depth > 0 and close != -1:
            depth -= 1
            s = s[close + 2:]
            continue
        break
    return s, depth


def header_marker_reason(lines: list[str]) -> str | None:
    """Return the marker's reason, or None when no marker is present."""
    for raw in lines[:MARKER_HEADER_LINES]:
        m = MARKER.match(raw.strip())
        if m:
            return m.group(1).strip()
    return None


def scan() -> int:
    scanned = 0
    total_effective = 0
    budgeted_files: list[tuple[str, int, int]] = []
    marked_files: list[tuple[str, int, int]] = []
    unbudgeted: list[tuple[str, int]] = []
    over_budget: list[tuple[str, int, int]] = []
    marker_without_reason: list[str] = []
    seen_budgets: set[str] = set()

    for path in sorted(SCAN_DIR.rglob("*.swift")):
        rel = str(path.relative_to(ROOT))
        if any(path.is_relative_to(d) for d in EXEMPT_DIRS):
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        eff, _ = effective_lines(text)
        scanned += 1
        total_effective += eff
        budget = FILE_BUDGETS.get(rel)
        reason = header_marker_reason(text.splitlines()) if eff > TRIGGER else None
        if budget is not None:
            seen_budgets.add(rel)
            if eff > budget:
                over_budget.append((rel, eff, budget))
                continue
        if eff > TRIGGER:
            if reason is not None and not reason:
                marker_without_reason.append(rel)
                continue
            if budget is None:
                unbudgeted.append((rel, eff))
                continue
            if reason is not None:
                marked_files.append((rel, eff, budget))
            else:
                budgeted_files.append((rel, eff, budget))

    missing_budgets = sorted(rel for rel in FILE_BUDGETS if rel not in seen_budgets)

    failed = False
    for rel in sorted(marker_without_reason):
        print(f"error: {rel}: file-length-exempt marker is missing a reason", file=sys.stderr)
        failed = True
    for rel, eff, budget in sorted(over_budget):
        print(
            f"error: {rel}: {eff} effective lines, over its recorded budget of {budget};"
            " split it, or raise the budget in FILE_BUDGETS with the reason for the larger file"
            " (a budget change is reviewed like any other decision)",
            file=sys.stderr,
        )
        failed = True
    for rel, eff in sorted(unbudgeted):
        print(
            f"error: {rel}: {eff} effective lines, over the {TRIGGER}-line trigger with no recorded budget;"
            " split it, or add a budget to FILE_BUDGETS"
            " (a file-length-exempt marker records the reason, not the ceiling)",
            file=sys.stderr,
        )
        failed = True
    for rel in missing_budgets:
        print(
            f"error: {rel}: FILE_BUDGETS names a file that is not a checked Swift source; remove the entry",
            file=sys.stderr,
        )
        failed = True
    for rel, eff, budget in sorted(marked_files):
        print(f"budget(marker): {rel} ({eff}/{budget} lines)")
    for rel, eff, budget in sorted(budgeted_files):
        print(f"budget: {rel} ({eff}/{budget} lines)")
    if failed:
        return 1
    over_trigger_effective = sum(eff for _, eff, _ in marked_files) + sum(eff for _, eff, _ in budgeted_files)
    print(
        f"file length check: OK ({scanned} files; "
        f"{len(marked_files) + len(budgeted_files)} over the {TRIGGER}-line trigger within budget, holding "
        f"{over_trigger_effective} of {total_effective} effective lines; "
        f"{len(marked_files)} with an in-file reason)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(scan())
