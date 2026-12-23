#!/usr/bin/env python3
"""Generate BENCHMARKS.md deterministically from Benchmarks/runs/*.json.

Usage:
  python3 Scripts/generate-benchmarks-md.py          # write BENCHMARKS.md
  python3 Scripts/generate-benchmarks-md.py --check  # exit non-zero if BENCHMARKS.md is stale
"""

from __future__ import annotations

import argparse
import json
import sys
from collections import defaultdict
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
RUNS_DIR = REPO_ROOT / "Benchmarks" / "runs"
OUTPUT_PATH = REPO_ROOT / "BENCHMARKS.md"

WINNERS_TABLE = [
    ("ASR (English primary)", "Phonon-2 (`phonon`)", "Default EN live & file transcription"),
    ("ASR (Multilingual)", "Voz (`voz`)", "Default non-English / multilingual ASR"),
    ("TTS (Default)", "Phonon31m (`phonon31m`)", "Default local neural speech synthesis"),
    ("TTS (Fallback)", "PocketTTS (`pockettts`)", "Secondary local neural TTS fallback"),
    ("Local LLM", "MiniCPM5-2B (Metal Q4)", "Default on-device cleanup & agent model"),
    ("Emergency Fallback", "Apple Speech / AVSpeech / FM", "Zero-download fallback only (never primary)"),
]


def load_runs() -> list[dict]:
    runs = []
    if not RUNS_DIR.is_dir():
        return runs
    for path in sorted(RUNS_DIR.glob("*.json")):
        if path.name.startswith("._"):
            continue
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except Exception as exc:
            print(f"ERROR: failed to parse {path}: {exc}", file=sys.stderr)
            sys.exit(2)
        data["_file"] = path.name
        runs.append(data)
    return runs


def sanitize_cell(value: str, limit: int = 120) -> str:
    text = " ".join(str(value or "").split()).replace("|", "\\|")
    if len(text) > limit:
        text = text[: limit - 1].rstrip() + "…"
    return text


def render_markdown(runs: list[dict]) -> str:
    by_category: dict[str, list[dict]] = defaultdict(list)
    for run in runs:
        cat = str(run.get("category") or "uncategorized").strip().lower()
        by_category[cat].append(run)

    lines: list[str] = [
        "# Next Notes — Benchmark Ledger",
        "",
        "> **Auto-generated** by `Scripts/generate-benchmarks-md.py` from `Benchmarks/runs/*.json`.",
        "> Do not hand-edit this file; re-run `python3 Scripts/generate-benchmarks-md.py` after adding or updating benchmark runs.",
        "",
        "## Benchmark-Locked Shipping Engines (ADR 01)",
        "",
        "| Role | Locked Engine | Policy |",
        "| --- | --- | --- |",
    ]
    for role, engine, policy in WINNERS_TABLE:
        lines.append(f"| {role} | {engine} | {policy} |")

    lines.extend([
        "",
        "## Recorded Benchmark Runs Summary",
        "",
        f"Total recorded benchmark runs: **{len(runs)}** across **{len(by_category)}** categories.",
        "",
        "| Category | Runs | Latest Run Date |",
        "| --- | ---: | --- |",
    ])
    for cat in sorted(by_category):
        cat_runs = by_category[cat]
        latest = max(str(r.get("date") or "") for r in cat_runs)
        lines.append(f"| `{cat}` | {len(cat_runs)} | {latest} |")

    for cat in sorted(by_category):
        cat_runs = sorted(
            by_category[cat],
            key=lambda r: (str(r.get("date") or ""), str(r.get("id") or r.get("_file") or "")),
            reverse=True,
        )
        lines.extend([
            "",
            f"## Category: `{cat}`",
            "",
            "| Date | Run ID | Status | Title | Summary |",
            "| --- | --- | --- | --- | --- |",
        ])
        for run in cat_runs:
            date = sanitize_cell(run.get("date") or "", 20)
            run_id = sanitize_cell(run.get("id") or run.get("_file", ""), 64)
            status = sanitize_cell(run.get("status") or "", 24)
            title = sanitize_cell(run.get("title") or "", 72)
            summary = sanitize_cell(run.get("summary") or "", 120)
            lines.append(f"| {date} | `{run_id}` | {status} | {title} | {summary} |")

    lines.append("")
    return "\n".join(lines)


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate or check BENCHMARKS.md")
    parser.add_argument("--check", action="store_true", help="Verify BENCHMARKS.md is up to date")
    args = parser.parse_args()

    runs = load_runs()
    rendered = render_markdown(runs)

    if args.check:
        if not OUTPUT_PATH.is_file():
            print("ERROR: BENCHMARKS.md does not exist. Run: python3 Scripts/generate-benchmarks-md.py", file=sys.stderr)
            return 1
        existing = OUTPUT_PATH.read_text(encoding="utf-8")
        if existing != rendered:
            print("ERROR: BENCHMARKS.md is out of date. Run: python3 Scripts/generate-benchmarks-md.py", file=sys.stderr)
            return 1
        print(f"BENCHMARKS.md is up to date ({len(runs)} runs).")
        return 0

    OUTPUT_PATH.write_text(rendered, encoding="utf-8")
    print(f"Wrote {OUTPUT_PATH} ({len(runs)} runs).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
