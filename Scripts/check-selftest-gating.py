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

Also supports deterministic manifest-level release trimming:
  --write-release-trim <path>  Write all zero-stub gated files (relative to --root).
  --check-release-trim <path>  Fail if <path> drifts from the exact zero-stub set,
                               contains any #else-stub file, or lists missing files.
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
        if any(tok in name for tok in TARGET_SUBSTRINGS):
            targets.append(path)
    return targets


def format_trim_list(zero_stub_rels: list[str]) -> str:
    header = [
        "# Generated by: python3 Scripts/check-selftest-gating.py --write-release-trim config/release-trim-excludes.txt",
        "# Exact list of zero-stub #if DEBUG || NEXTNOTES_SELFTEST files excluded by",
        "# Package.swift when NEXTNOTES_RELEASE_TRIM=1 (make release).",
        "# Files with #else release stubs are intentionally NOT listed here.",
        "",
    ]
    return "\n".join(header + sorted(zero_stub_rels)) + "\n"


def read_trim_list(path: Path) -> list[str]:
    entries: list[str] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        entries.append(s)
    return entries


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
    parser.add_argument(
        "--write-release-trim",
        type=Path,
        default=None,
        help="Write exact zero-stub release-trim exclude list to this path.",
    )
    parser.add_argument(
        "--check-release-trim",
        type=Path,
        default=None,
        help="Verify release-trim exclude list matches exact zero-stub set.",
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
    zero_stub_rels: list[str] = []

    for path in targets:
        violations, has_else_stub = check_file(path)
        all_violations.extend(violations)
        if has_else_stub:
            else_stub_files.append(path)
        else:
            zero_stub_rels.append(path.relative_to(root).as_posix())

    if all_violations:
        print(
            f"FAIL: {len(all_violations)} gating violation(s) across "
            f"{len(targets)} file(s) under {root}:",
            file=sys.stderr,
        )
        for v in all_violations:
            print(f"  {v}", file=sys.stderr)
        return 1

    if args.write_release_trim is not None:
        args.write_release_trim.parent.mkdir(parents=True, exist_ok=True)
        args.write_release_trim.write_text(
            format_trim_list(zero_stub_rels), encoding="utf-8"
        )
        print(
            f"WROTE: {args.write_release_trim} ({len(zero_stub_rels)} zero-stub files; "
            f"{len(else_stub_files)} #else-stub files preserved)."
        )

    if args.check_release_trim is not None:
        if not args.check_release_trim.is_file():
            print(
                f"FAIL: release-trim list not found: {args.check_release_trim}",
                file=sys.stderr,
            )
            return 1
        actual = set(read_trim_list(args.check_release_trim))
        expected = set(zero_stub_rels)
        stub_set = {p.relative_to(root).as_posix() for p in else_stub_files}
        unsafe = sorted(actual & stub_set)
        missing_on_disk = sorted(r for r in actual if not (root / r).is_file())
        extra = sorted(actual - expected)
        missing = sorted(expected - actual)
        if unsafe or missing_on_disk or extra or missing:
            print(f"FAIL: release-trim drift in {args.check_release_trim}:", file=sys.stderr)
            for label, items in [
                ("contains #else-stub file(s) (unsafe!)", unsafe),
                ("missing on disk", missing_on_disk),
                ("unexpected entries", extra),
                ("missing zero-stub file(s)", missing),
            ]:
                if items:
                    print(f"  {label} ({len(items)}): {items[:5]}", file=sys.stderr)
            return 1
        print(
            f"PASS: release-trim list matches exact {len(expected)} zero-stub files "
            f"({len(stub_set)} #else-stub files preserved)."
        )

    print(
        f"PASS: {len(targets)} SelfTest/Probe/LiveEval files cleanly gated with balanced "
        f"`#if {REQUIRED_GUARD} ... #endif` "
        f"({len(else_stub_files)} with `#else` release stub(s))."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
