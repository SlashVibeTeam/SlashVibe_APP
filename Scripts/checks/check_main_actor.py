#!/usr/bin/env python3
"""Check explicit main-executor dependencies outside SlashVibeApp (ADR 0014).

This is a source check. Review inherited isolation and test progress with a busy UI.
"""

from __future__ import annotations

import argparse
import re
import sys
from collections import Counter
from pathlib import Path

SOURCES = Path(__file__).resolve().parents[2] / "Sources"
BASELINE = Path(__file__).with_name("main_actor_baseline.txt")

GUIDANCE = """Choose isolation for the operation (docs/adr/0014-host-state-ownership-and-isolation.md).
  Can the business transitions run and be tested without a UI dispatcher?
  Who owns the system resource from acquisition through retry and release?
  Could C# preserve this order and cancellation without a global business scheduler?

  P1   Pure rules                   Use ordinary functions and Sendable values.
  P2   Shared mutable state         Reuse its owner or use an actor. Recheck identity after await.
  P3   Ordered async commands       Await in order, or use one bounded AsyncStream reader.
                                    Define overflow and cancellation. Independent Tasks have no FIFO guarantee.
  P4   Replacement chains           Cancel in input order. Have an actor await the prior task's exit, even
                                    when an intermediate chain is cancelled. Recheck before each effect.
  P5   Latest UI state              Publish committed snapshots, one bufferingNewest(1) stream per observer.
                                    Never coalesce releases, approvals or cancellations as snapshots.
  Backpressure depends on whether the source can pause and what may be lost.
    P6-A  Pausable, lossless        Await each write in order. Consider AsyncChannel between independent stages.
    P6-B  Live, lossless            Drain independently. Bound the queue and report overflow explicitly.
                                    For audio, keep recording locally even if the bounded upload buffer fills.
    P6-C  Live, replaceable         Keep the newest pending value per consumer, e.g. bufferingNewest(1).
    P6-D  Completion required       Await the result or an explicit ACK. Channel send can return on cancellation
                                    or close without delivery. Only finalize after all writes succeed.
  P7   Synchronous callback         Use a short withLock for shared facts. Never hold it across await or I/O.
  P8   Ordered blocking file I/O    Run synchronous work on a dedicated serial DispatchQueue.
  P9   Revocable operation          Check the generation, target and permission after waits and before delivery.
  P10  AppKit or main run loop      Keep the smallest synchronous UI or platform boundary.
                                    Explain what must stay together and what waits while the UI is busy."""

# Ignore comments and literal text, including raw and multiline literals. Re-enter
# code in string interpolations. Preserve offsets for diagnostics.
TOKEN = re.compile(r'//|/\*|\*/|#*"""|#*"|\\#*.|[()]|\n')


def code_only(text: str) -> str:
    code = list(text)
    stack = []
    end = 0
    for match in TOKEN.finditer(text):
        token = match.group()
        mode = stack[-1] if stack else None
        if mode == "*/":
            if token == "/*":
                stack.append(mode)
            elif token == "*/":
                stack.pop()
        elif mode == "\n":
            if token == "\n":
                stack.pop()
        elif mode and mode.startswith('"'):
            if text.startswith(mode, match.start()):
                stack.pop()
            elif token == "\\" + mode.strip('"') + "(":
                stack.append(")")
        elif token == "//":
            stack.append("\n")
        elif token == "/*":
            stack.append("*/")
        elif token.endswith('"') and not token.startswith("\\"):
            stack.append(token[::-1])
        elif mode == ")":
            if token == "(":
                stack.append(")")
            elif token == ")":
                stack.pop()
        if mode and mode != ")":
            code[end:match.end()] = re.sub(r"[^\n]", " ", text[end:match.end()])
        elif stack and stack[-1] != ")":
            code[match.start():match.end()] = " " * len(token)
        end = match.end()
    if stack and stack[-1] != ")":
        code[end:] = " " * (len(text) - end)
    return "".join(code)


MAIN = re.compile(
    r"\bMainActor\b(?:\s*\.\s*\w+)?"
    r"|\b(?:DispatchQueue|OperationQueue|RunLoop)\s*\.\s*main\b"
    r"|\bCFRunLoopGetMain\b|\b(?:queue|target|on|scheduler)\s*:\s*\.main\b"
)
DECL = re.compile(r"\b(?:class|protocol|actor|struct|enum|extension|func|typealias)\s+(\w+)"
                  r"|(?<!\.)\b(init|deinit)\b|\b(?:var|let)\s+(\w+)")


def sites(text: str):
    if not MAIN.search(text):
        return
    code = code_only(text)
    # A declaration attribute belongs to the following declaration. A callback
    # type belongs to its parameter. A hop is anchored to the last named
    # function or type, independent of local variables and line numbers.
    declarations = iter(DECL.finditer(code))
    following = next(declarations, None)
    previous = "file"
    for match in MAIN.finditer(code):
        while following and following.start() < match.start():
            if not following[3]:
                previous = following[1] or following[2]
            following = next(declarations, None)
        prefix = code[code.rfind("\n", 0, match.start()) + 1:match.start()].strip()
        name = previous
        kind = "".join(match.group().split())
        if prefix in ("@", "@Swift.") and following:
            name = following[1] or following[2] or following[3]
        elif kind == "MainActor" and ":" in prefix:
            label = re.search(r"(\w+)\s*:[^:]*$", prefix)
            if label:
                name = label[1]
        yield text.count("\n", 0, match.start()) + 1, f"{kind}/{name}"


def check(sources: Path, baseline: Path) -> int:
    expected = Counter()
    for line in baseline.read_text(encoding="utf-8").splitlines():
        if line.strip() and not line.startswith("#"):
            path, markers = line.split(" | ")
            expected.update((path, marker) for marker in markers.split())

    added = 0
    if not sources.is_dir():
        print(f"Missing Swift sources at {sources}", file=sys.stderr)
        return 1
    for file in sorted(sources.rglob("*.swift")):
        rel = file.relative_to(sources)
        if rel.parts[0] == "SlashVibeApp":
            continue
        for number, marker in sites(file.read_text(encoding="utf-8")):
            key = (rel.as_posix(), marker)
            if expected[key]:
                expected[key] -= 1
            else:
                print(f"Sources/{rel}:{number}: unreviewed main-thread dependency {marker}", file=sys.stderr)
                added += 1
    stale = +expected
    for (path, marker), count in stale.items():
        print(f"{baseline.name}: remove {count} stale {marker} from {path}", file=sys.stderr)
    if added:
        print(GUIDANCE, file=sys.stderr)
    return int(bool(added or stale))


if __name__ == "__main__":
    argparse.ArgumentParser(description=__doc__, epilog=GUIDANCE,
                            formatter_class=argparse.RawDescriptionHelpFormatter).parse_args()
    sys.exit(check(SOURCES, BASELINE))
