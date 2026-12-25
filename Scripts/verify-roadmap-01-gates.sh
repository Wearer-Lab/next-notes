#!/usr/bin/env bash
# O.N.E.S. verification script for Roadmap #1 Exit Gates 1–4.
# Non-destructive: never kills an already-running Next Notes instance and
# stores temporary fixtures strictly inside $STAGE/verify-gates-tmp.
#
# Usage:
#   STAGE=/Volumes/NextNotesBuild make verify-gates
#   bash Scripts/verify-roadmap-01-gates.sh [--skip-build | --incremental]
set -euo pipefail

STAGE="${STAGE:-$HOME/Library/Caches/NextNotesBuild}"
MODE="${1:-}"
TMP_DIR="$STAGE/verify-gates-tmp"
RELEASE_SCRATCH="${RELEASE_SCRATCH:-$STAGE/release-scratch}"
APP_BIN=""
APP_BUNDLE=""
APP_PID=""
SAMPLER_PID=""

cleanup() {
  if [[ -n "$SAMPLER_PID" ]] && kill -0 "$SAMPLER_PID" 2>/dev/null; then
    kill "$SAMPLER_PID" 2>/dev/null || true
    wait "$SAMPLER_PID" 2>/dev/null || true
  fi
  if [[ -n "$APP_PID" ]] && kill -0 "$APP_PID" 2>/dev/null; then
    kill -TERM "$APP_PID" 2>/dev/null || true
    for _ in $(seq 1 10); do
      kill -0 "$APP_PID" 2>/dev/null || break
      sleep 0.2
    done
    kill -KILL "$APP_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT INT TERM

mkdir -p "$TMP_DIR"

FAILURES=0
printf "\n=== Roadmap #1 Exit Gate Verification (STAGE=%s) ===\n\n" "$STAGE"

# Pre-flight: don't interfere with a running user session
if pgrep -x NextNotes >/dev/null 2>&1; then
  echo "PRE-FLIGHT ERROR: NextNotes is currently running. Quit it first so passive RAM/launch checks are clean."
  exit 2
fi

# ── Gate 1: Clean release build (< 120 s) & compiler RAM (< 2 GB) ─────────────
if [[ "$MODE" != "--skip-build" ]]; then
  if [[ "$MODE" == "--incremental" ]]; then
    echo "[Gate 1] Measuring incremental release build time & peak compiler RSS (live updates every 15s)..."
  else
    echo "[Gate 1] Measuring clean release build time & peak compiler RSS (live updates every 15s)..."
    rm -rf "$RELEASE_SCRATCH"
  fi
  mkdir -p "$TMP_DIR"
  : > "$TMP_DIR/build.log"
  : > "$TMP_DIR/time.log"
  PEAK_AGG_FILE="$TMP_DIR/peak-agg-rss-kb"
  echo 0 > "$PEAK_AGG_FILE"
  START_EPOCH="$(date +%s)"
  (
    tick=0
    while true; do
      agg_kb="$(ps -axo rss,comm 2>/dev/null | awk '$2 ~ /(swift-frontend|rustc|clang|ld)$/ { sum += $1 } END { print sum + 0 }')"
      prev="$(cat "$PEAK_AGG_FILE" 2>/dev/null || echo 0)"
      if [[ "${agg_kb:-0}" -gt "${prev:-0}" ]]; then
        echo "$agg_kb" > "$PEAK_AGG_FILE"
        prev="$agg_kb"
      fi
      tick=$((tick + 1))
      if (( tick % 60 == 0 )); then
        elapsed=$(( $(date +%s) - START_EPOCH ))
        cur_mb=$(( ${agg_kb:-0} / 1024 ))
        peak_mb=$(( ${prev:-0} / 1024 ))
        last_line="$(grep -E '^\[[0-9]+/[0-9]+\]|^(Building|Linking|Build complete|===)' "$TMP_DIR/build.log" 2>/dev/null | tail -n 1 || true)"
        printf "  ... %ds elapsed | compiler RSS: %d MB (peak %d MB) | %s\n" \
          "$elapsed" "$cur_mb" "$peak_mb" "${last_line:-planning build...}"
      fi
      sleep 0.25
    done
  ) &
  SAMPLER_PID=$!

  if /usr/bin/time -l make release STAGE="$STAGE" RELEASE_SCRATCH="$RELEASE_SCRATCH" >"$TMP_DIR/build.log" 2>"$TMP_DIR/time.log"; then
    kill "$SAMPLER_PID" 2>/dev/null || true
    wait "$SAMPLER_PID" 2>/dev/null || true
    SAMPLER_PID=""
    END_EPOCH="$(date +%s)"
    REAL_SEC="$(awk '/ real / { print $1; exit }' "$TMP_DIR/time.log")"
    if [[ -z "$REAL_SEC" ]]; then REAL_SEC="$((END_EPOCH - START_EPOCH))"; fi
    MAX_RSS_BYTES="$(awk '/maximum resident set size/ { print $1; exit }' "$TMP_DIR/time.log")"
    MAX_RSS_MB="$(python3 -c "print(f'{int(${MAX_RSS_BYTES:-0})/1048576:.1f}')")"
    AGG_RSS_MB="$(python3 -c "print(f'{int($(cat "$PEAK_AGG_FILE"))/1024:.1f}')")"
    WARN_THREADS="$( (grep -h 'ignoring -num-threads' "$TMP_DIR/build.log" "$TMP_DIR/time.log" 2>/dev/null || true) | wc -l | tr -d ' ' )"
    echo "  Build time: ${REAL_SEC}s (target < 120s) | Single-proc RSS: ${MAX_RSS_MB} MB | Aggregate RSS: ${AGG_RSS_MB} MB (target < 2048 MB) | -num-threads warnings: ${WARN_THREADS}"
    python3 -c "import sys; sys.exit(0 if float('${REAL_SEC:-9999}') < 120 and float('${AGG_RSS_MB:-9999}') < 2048 else 1)" \
      && echo "  Gate 1: PASS" || { echo "  Gate 1: FAIL"; FAILURES=$((FAILURES+1)); }
  else
    kill "$SAMPLER_PID" 2>/dev/null || true
    wait "$SAMPLER_PID" 2>/dev/null || true
    SAMPLER_PID=""
    echo "  Gate 1: FAIL (make release failed; see tail below)"
    tail -n 25 "$TMP_DIR/build.log" || true
    tail -n 15 "$TMP_DIR/time.log" || true
    FAILURES=$((FAILURES+1))
    echo ""
    echo "ABORTING Gates 2–4: refusing to measure a stale app bundle after a failed build."
    printf "\n=== Summary: %d automated gate failure(s) ===\n" "$FAILURES"
    exit 1
  fi
else
  echo "[Gate 1] SKIPPED (--skip-build)"
fi

# Locate newest built app bundle under $STAGE
APP_BUNDLE="$(ls -dt "$STAGE"/install-*/"Next Notes.app" "$STAGE"/"Next Notes.app" 2>/dev/null | head -n 1 || true)"
if [[ -z "$APP_BUNDLE" && -d "/Applications/Next Notes.app" ]]; then
  APP_BUNDLE="/Applications/Next Notes.app"
fi
if [[ -z "$APP_BUNDLE" ]]; then
  echo "PRE-FLIGHT ERROR: Could not find Next Notes.app under $STAGE or /Applications."
  exit 2
fi
APP_BIN="$APP_BUNDLE/Contents/MacOS/NextNotes"
echo "  Using bundle: $APP_BUNDLE"

# ── Gate 4: Zero shipping *SelfTest* artifacts in Release ─────────────────────
echo "[Gate 4] Checking Release binary & bundle for SelfTest artifacts..."
BUNDLE_HITS="$(find "$APP_BUNDLE" -iname '*selftest*' 2>/dev/null | wc -l | tr -d ' ')"
TRIMMED_LEAK_HITS=0
LINKLIST_HITS=0
if [[ -d "$RELEASE_SCRATCH" ]]; then
  LINKLIST_HITS="$(find -H "$RELEASE_SCRATCH" -name '*.LinkFileList' -exec grep -h 'SelfTest' {} + 2>/dev/null | wc -l | tr -d ' ' || true)"
  TRIMMED_LEAK_HITS="$(python3 - << 'PY' "$RELEASE_SCRATCH" "config/release-trim-excludes.txt"
import pathlib, sys
scratch = pathlib.Path(sys.argv[1])
excludes = [l.strip() for l in pathlib.Path(sys.argv[2]).read_text().splitlines() if l.strip() and not l.startswith('#')]
basenames = {pathlib.Path(e).stem + '.swift.o' for e in excludes}
leaks = 0
for ll in scratch.rglob('*.LinkFileList'):
    for line in ll.read_text(errors='ignore').splitlines():
        if pathlib.Path(line.strip().strip('"')).name in basenames:
            leaks += 1
print(leaks)
PY
)"
fi
RUNNER_SYM_HITS="$(nm -U "$APP_BIN" 2>/dev/null | grep -E 'SelfTest.*(runStandalone|runRequestedSelfTest)' | grep -v 'AppRuntimeEnvironment' | wc -l | tr -d ' ' || true)"
echo "  Bundle hits: $BUNDLE_HITS | Trimmed-file leaks: $TRIMMED_LEAK_HITS | Runner symbols (nm -U): $RUNNER_SYM_HITS | #else-stub LinkFileList entries: $LINKLIST_HITS"
if [[ "$BUNDLE_HITS" -eq 0 && "$TRIMMED_LEAK_HITS" -eq 0 && "$RUNNER_SYM_HITS" -eq 0 ]]; then
  echo "  Gate 4: PASS"
else
  echo "  Gate 4: FAIL"
  FAILURES=$((FAILURES+1))
fi

# ── Gate 2: Cold launch (< 500 ms) & passive RAM (< 250 MB) ───────────────────
# Gate 2b is cold process-entry first-frame (< 500 ms): the AppKit/dyld/WindowServer
# startup floor alone measures ~230-303 ms (minimal NSApplication + window probe).
# One untimed warm-up launch pages in the signed binary/LaunchServices cache; the gate
# then requires the median of three fresh-process cold launches (not a single noisy run).
echo "[Gate 2] Measuring cold launch (FIRST_FRAME_MS) & passive RAM (footprint + RSS)..."
WARM_LOG="$TMP_DIR/launch-warmup.log"
WARM_FF="$TMP_DIR/first-frame-warmup.txt"
NEXTNOTES_BENCHMARK_FIRST_FRAME=1 NEXTNOTES_BENCHMARK_FIRST_FRAME_OUT="$WARM_FF" "$APP_BIN" >"$WARM_LOG" 2>&1 &
APP_PID=$!
for _ in $(seq 1 120); do
  [[ -s "$WARM_FF" ]] && break
  kill -0 "$APP_PID" 2>/dev/null || break
  sleep 0.05
done
kill -TERM "$APP_PID" 2>/dev/null || true
wait "$APP_PID" 2>/dev/null || true
APP_PID=""

FF_CSV=""
RSS_CSV=""
FP_CSV=""
STAGES_LAST=""
FOOTPRINT_LAST="N/A"
GATE2_SETTLE_FAIL=0
for run in 1 2 3; do
  LAUNCH_LOG="$TMP_DIR/launch-$run.log"
  FF_FILE="$TMP_DIR/first-frame-$run.txt"
  : > "$LAUNCH_LOG"
  rm -f "$FF_FILE"
  NEXTNOTES_BENCHMARK_FIRST_FRAME=1 NEXTNOTES_BENCHMARK_FIRST_FRAME_OUT="$FF_FILE" "$APP_BIN" >"$LAUNCH_LOG" 2>&1 &
  APP_PID=$!
  for _ in $(seq 1 50); do
    [[ -s "$FF_FILE" ]] && break
    kill -0 "$APP_PID" 2>/dev/null || break
    sleep 0.1
  done
  sleep 2
  if kill -0 "$APP_PID" 2>/dev/null; then
    FIRST_FRAME_MS="$(awk -F= '/^FIRST_FRAME_MS=/ { print $2; exit }' "$FF_FILE" "$LAUNCH_LOG" 2>/dev/null || true)"
    FOOTPRINT_MB="N/A"
    if command -v footprint >/dev/null 2>&1; then
      FOOTPRINT_MB="$(footprint "$APP_PID" 2>/dev/null | awk '/phys_footprint:/ { print $2, $3; exit }' || echo "N/A")"
    fi
    RSS_KB="$(ps -o rss= -p "$APP_PID" 2>/dev/null | tr -d ' ' || echo 0)"
    RSS_MB="$(python3 -c "print(f'{int(${RSS_KB:-0})/1024:.1f}')")"
    echo "  run $run | PID $APP_PID | first-frame: ${FIRST_FRAME_MS:-N/A} ms | phys_footprint: $FOOTPRINT_MB | RSS: $RSS_MB MB"
    STAGES_LAST="$(grep "^LAUNCH_STAGE_" "$LAUNCH_LOG" 2>/dev/null | tr "\n" " " || true)"
    if [[ -z "$FIRST_FRAME_MS" && -s "$LAUNCH_LOG" ]]; then
      echo "  (launch-$run.log tail):"
      tail -n 10 "$LAUNCH_LOG" | sed 's/^/    /'
    fi
    FF_CSV="${FF_CSV:+$FF_CSV,}${FIRST_FRAME_MS:-9999}"
    RSS_CSV="${RSS_CSV:+$RSS_CSV,}$RSS_MB"
    FP_NUM="$(printf '%s\n' "$FOOTPRINT_MB" | awk '{print $1}')"
    if ! [[ "$FP_NUM" =~ ^[0-9]+([.][0-9]+)?$ ]]; then FP_NUM="$RSS_MB"; fi
    FP_CSV="${FP_CSV:+$FP_CSV,}$FP_NUM"
    FOOTPRINT_LAST="$FOOTPRINT_MB"
    kill -TERM "$APP_PID" 2>/dev/null || true
    for _ in $(seq 1 20); do kill -0 "$APP_PID" 2>/dev/null || break; sleep 0.05; done
    kill -KILL "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
    APP_PID=""
  else
    echo "  Gate 2: FAIL (run $run exited during settle window)"
    [[ -s "$LAUNCH_LOG" ]] && tail -n 10 "$LAUNCH_LOG" | sed 's/^/    /'
    GATE2_SETTLE_FAIL=1
    APP_PID=""
    break
  fi
done
if [[ "$GATE2_SETTLE_FAIL" -eq 0 ]]; then
  read -r MEDIAN_FF MEDIAN_RSS MEDIAN_FP <<< "$(python3 -c 'import sys,statistics; ff=[float(x) for x in sys.argv[1].split(",")]; rss=[float(x) for x in sys.argv[2].split(",")]; fp=[float(x) for x in sys.argv[3].split(",")]; print(round(statistics.median(ff),1), round(statistics.median(rss),1), round(statistics.median(fp),1))' "$FF_CSV" "$RSS_CSV" "$FP_CSV")"
  echo "  median of 3 | first-frame: ${MEDIAN_FF} ms (target < 500 ms) | phys_footprint: ${MEDIAN_FP} MB (target < 250 MB) | RSS: ${MEDIAN_RSS} MB (reported)"
  if [[ -n "$STAGES_LAST" ]]; then echo "  Launch stages (last run, ms): $STAGES_LAST"; fi
  # Passive RAM is gated on phys_footprint (actual owned memory); RSS includes
  # shared frameworks/page cache and is noisy between runs.
  python3 -c "import sys; ff = float('${MEDIAN_FF:-9999}'); fp = float('${MEDIAN_FP:-9999}'); sys.exit(0 if ff < 500 and fp < 250 else 1)" \
    && echo "  Gate 2: PASS" \
    || { echo "  Gate 2: FAIL"; FAILURES=$((FAILURES+1)); }
else
  FAILURES=$((FAILURES+1))
fi

# ── Gate 3: FileIndex incremental crawl write ratchet (< 10 MB / < 2 s) ───────
echo "[Gate 3] Measuring FileIndex incremental crawl write delta & wall time..."
FI_OUT="$("$APP_BIN" --benchmark-file-index 2>&1 || true)"
FI_MS="$(printf "%s\n" "$FI_OUT" | awk -F'FILE_INDEX_BENCHMARK_MS=' 'NF>1 { split($2, a, " "); print a[1]; exit }')"
FI_MB="$(printf "%s\n" "$FI_OUT" | awk -F'DELTA_MB=' 'NF>1 { split($2, a, " "); print a[1]; exit }')"
echo "  Incremental crawl (2,000 rows, 1,990 unchanged): ${FI_MS:-N/A} ms (target < 2000 ms) | WAL+DB delta: ${FI_MB:-N/A} MB (target < 10 MB)"
if [[ -n "$FI_MS" && -n "$FI_MB" ]] && python3 -c "import sys; sys.exit(0 if float('${FI_MS}') < 2000 and float('${FI_MB}') < 10 else 1)"; then
  echo "  Gate 3: PASS"
else
  echo "  Gate 3: FAIL ($FI_OUT)"
  FAILURES=$((FAILURES+1))
fi

printf "\n=== Summary: %d automated gate failure(s) ===\n" "$FAILURES"
exit $((FAILURES > 0 ? 1 : 0))
