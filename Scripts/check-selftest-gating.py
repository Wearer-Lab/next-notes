#!/usr/bin/env python3
"""Strict balanced #if/#endif gating ratchet for Swift self-test/probe files.

Scans all *.swift files under Sources/NextNotes (or --root) whose filename
contains SelfTest, Probe, or LiveEval (excluding LlamaLoadProbe.swift and
SelfTestSupport.swift) and verifies that:
  1. Only blank lines, comments (// or /* ... */), and top-level import lines
     appear before the opening `#if DEBUG || NEXTNOTES_SELFTEST`.
  2. The top-level conditional compilation directive is exactly
     `#if DEBUG || NEXTNOTES_SELFTEST`.
  3. All `#if` / `#else` / `#elseif` / `#endif` directives are balanced and
     nesting depth returns to exactly 0 at EOF.
  4. No `#elseif` appears at depth 1 (which could admit unguarded release code);
     minimal `#else` release stubs at depth 1 are allowed and counted.
  5. No non-comment, non-blank code (nor any second top-level `#if`) appears
     after the matching top-level `#endif`.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

REQUIRED_GUARD = "DEBUG || NEXTNOTES_SELFTEST"
TARGET_SUBSTRINGS = ("SelfTest", "Probe", "LiveEval")
EXCLUDED_FILENAMES = frozenset({"LlamaLoadProbe.swift", "SelfTestSupport.swift"})

IMPORT_RE = re.compile(
    r"^(?:@(?:preconcurrency|_exported|testable)\s+)*import\s+\S+"
)
DIRECTIVE_RE = re.compile(r"^#(if|elseif|else|endif)\b(.*)$")


class LexState:
    """Tracks multi-line Swift lexical state (nested block comments & strings)."""

    def __init__(self) -> None:
        self.block_comment_depth: int = 0
        self.in_multiline_string: bool = False
        self.multiline_raw_hashes: int = 0


def strip_comments(line: str, state: LexState) -> str:
    """Strip Swift line/block comments from a line, preserving string literals."""
    out: list[str] = []
    i = 0
    n = len(line)

    while i < n:
        if state.block_comment_depth > 0:
            if line.startswith("/*", i):
                state.block_comment_depth += 1
                i += 2
            elif line.startswith("*/", i):
                state.block_comment_depth -= 1
                i += 2
            else:
                i += 1
            continue

        if state.in_multiline_string:
            close_delim = '"""' + ("#" * state.multiline_raw_hashes)
            if line.startswith(close_delim, i):
                out.append(close_delim)
                i += len(close_delim)
                state.in_multiline_string = False
                state.multiline_raw_hashes = 0
            elif state.multiline_raw_hashes == 0 and line[i] == "\\":
                out.append(line[i : i + 2])
                i += 2
            else:
                out.append(line[i])
                i += 1
            continue

        if line.startswith("//", i):
            break

        if line.startswith("/*", i):
            state.block_comment_depth = 1
            i += 2
            continue

        if line[i] == "#":
            j = i
            while j < n and line[j] == "#":
                j += 1
            hashes = j - i
            if line.startswith('"""', j):
                delim = line[i : j + 3]
                out.append(delim)
                i = j + 3
                state.in_multiline_string = True
                state.multiline_raw_hashes = hashes
                continue
            if j < n and line[j] == '"':
                close_delim = '"' + ("#" * hashes)
                out.append(line[i : j + 1])
                i = j + 1
                while i < n:
                    if line.startswith(close_delim, i):
                        out.append(close_delim)
                        i += len(close_delim)
                        break
                    out.append(line[i])
                    i += 1
                continue

        if line.startswith('"""', i):
            out.append('"""')
            i += 3
            state.in_multiline_string = True
            state.multiline_raw_hashes = 0
            continue

        if line[i] == '"':
            out.append('"')
            i += 1
            while i < n:
                if line[i] == "\\":
                    out.append(line[i : i + 2])
                    i += 2
                    continue
                out.append(line[i])
                if line[i] == '"':
                    i += 1
                    break
                i += 1
            continue

        out.append(line[i])
        i += 1

    return "".join(out)


def normalize_ws(text: str) -> str:
    return " ".join(text.split())


def check_file(path: Path) -> tuple[list[str], bool]:
    """Validate a single Swift file. Returns (violations, has_else_stub)."""
    violations: list[str] = []
    has_else_stub = False
    state = LexState()

    try:
        content = path.read_text(encoding="utf-8")
    except OSError as exc:
        return [f"{path}:1: could not read file: {exc}"], False

    stack: list[tuple[int, str]] = []
    opened_top_guard = False
    closed_top_guard = False
    top_guard_close_line: int | None = None

    for lineno, raw_line in enumerate(content.splitlines(), start=1):
        was_in_multiline = state.in_multiline_string
        cleaned = strip_comments(raw_line, state)
        stripped = cleaned.strip()

        if was_in_multiline:
            continue

        if not stripped:
            continue

        m = DIRECTIVE_RE.match(stripped)
        if m:
            keyword = m.group(1)
            cond = normalize_ws(m.group(2))

            if keyword == "if":
                if not opened_top_guard:
                    if cond != REQUIRED_GUARD:
                        violations.append(
                            f"{path}:{lineno}: top-level guard must be "
                            f"`#if {REQUIRED_GUARD}`, found `#if {cond}`"
                        )
                    opened_top_guard = True
                    stack.append((lineno, cond))
                elif closed_top_guard:
                    violations.append(
                        f"{path}:{lineno}: unexpected `#if {cond}` after top-level "
                        f"`#endif` on line {top_guard_close_line}"
                    )
                    stack.append((lineno, cond))
                else:
                    stack.append((lineno, cond))
            elif keyword == "elseif":
                if not stack:
                    violations.append(
                        f"{path}:{lineno}: unmatched `#elseif {cond}` at depth 0"
                    )
                elif len(stack) == 1 and opened_top_guard and not closed_top_guard:
                    violations.append(
                        f"{path}:{lineno}: `#elseif {cond}` is not allowed at depth 1 "
                        f"inside top-level `#if {REQUIRED_GUARD}` (use `#else` for "
                        f"minimal release stubs)"
                    )
            elif keyword == "else":
                if not stack:
                    violations.append(f"{path}:{lineno}: unmatched `#else` at depth 0")
                elif len(stack) == 1 and opened_top_guard and not closed_top_guard:
                    has_else_stub = True
            elif keyword == "endif":
                if not stack:
                    violations.append(f"{path}:{lineno}: unmatched `#endif` at depth 0")
                else:
                    stack.pop()
                    if len(stack) == 0 and opened_top_guard and not closed_top_guard:
                        closed_top_guard = True
                        top_guard_close_line = lineno
            continue

        if len(stack) == 0:
            if not opened_top_guard:
                if IMPORT_RE.match(stripped):
                    continue
                violations.append(
                    f"{path}:{lineno}: unguarded code before opening "
                    f"`#if {REQUIRED_GUARD}`: {stripped[:80]}"
                )
            elif closed_top_guard:
                violations.append(
                    f"{path}:{lineno}: unguarded code after top-level `#endif` "
                    f"(line {top_guard_close_line}): {stripped[:80]}"
                )

    if state.block_comment_depth > 0:
        violations.append(f"{path}:EOF: unclosed block comment `/*`")

    if not opened_top_guard:
        violations.append(
            f"{path}:EOF: missing top-level `#if {REQUIRED_GUARD}` guard"
        )

    for open_line, open_cond in stack:
        violations.append(
            f"{path}:{open_line}: unclosed `#if {open_cond}` (depth={len(stack)} at EOF)"
        )

    return violations, has_else_stub


def find_target_files(root: Path) -> list[Path]:
    targets: list[Path] = []
    for path in sorted(root.rglob("*.swift")):
        name = path.name
        if name.startswith("._") or name in EXCLUDED_FILENAMES:
            continue
        if any(sub in name for sub in TARGET_SUBSTRINGS):
            targets.append(path)
    return targets


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify balanced #if DEBUG || NEXTNOTES_SELFTEST gating."
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=Path("Sources/NextNotes"),
        help="Directory to scan for Swift self-test/probe/live-eval files.",
    )
    args = parser.parse_args(argv)

    root: Path = args.root
    if not root.is_dir():
        print(f"ERROR: directory not found: {root}", file=sys.stderr)
        return 1

    targets = find_target_files(root)
    if not targets:
        print(
            f"ERROR: no matching *SelfTest*/*Probe*/*LiveEval* files under {root}",
            file=sys.stderr,
        )
        return 1

    all_violations: list[str] = []
    else_stub_files: list[Path] = []

    for path in targets:
        violations, has_else_stub = check_file(path)
        all_violations.extend(violations)
        if has_else_stub:
            else_stub_files.append(path)

    if all_violations:
        print(
            f"FAIL: {len(all_violations)} gating violation(s) across "
            f"{len(targets)} file(s) under {root}:",
            file=sys.stderr,
        )
        for v in all_violations:
            print(f"  {v}", file=sys.stderr)
        return 1

    print(
        f"PASS: {len(targets)} SelfTest/Probe/LiveEval files cleanly gated with balanced "
        f"`#if {REQUIRED_GUARD} ... #endif` "
        f"({len(else_stub_files)} with `#else` release stub(s))."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
