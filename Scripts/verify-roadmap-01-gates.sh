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
GATE1_EDIT_FILE=""
GATE1_EDIT_BACKUP=""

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
  if [[ -n "$GATE1_EDIT_FILE" && -n "$GATE1_EDIT_BACKUP" && -f "$GATE1_EDIT_BACKUP" ]]; then
    cp -p "$GATE1_EDIT_BACKUP" "$GATE1_EDIT_FILE" 2>/dev/null || true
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
# Real compilation is mandatory: RELEASE_CACHE_BYPASS=1 disables the
# content-addressed cache shortcut, so swift-frontend must actually run.
# The clean build uses a fresh scratch path; then a 1-line source edit is made
# and rebuilt incrementally to prove incremental rebuild cost, then restored.
BUILD_START_EPOCH=0
BUILD_EXIT_STATUS=0
BUILD_PEAK_AGG_FILE=""

run_release_build() {
  local label="$1" build_log="$2" time_log="$3"
  : > "$build_log"
  : > "$time_log"
  BUILD_PEAK_AGG_FILE="$TMP_DIR/peak-agg-rss-kb"
  echo 0 > "$BUILD_PEAK_AGG_FILE"
  BUILD_START_EPOCH="$(date +%s)"
  (
    tick=0
    while true; do
      agg_kb="$(ps -axo rss,comm 2>/dev/null | awk '$2 ~ /(swift-frontend|rustc|clang|ld)$/ { sum += $1 } END { print sum + 0 }')"
      prev="$(cat "$BUILD_PEAK_AGG_FILE" 2>/dev/null || echo 0)"
      if [[ "${agg_kb:-0}" -gt "${prev:-0}" ]]; then
        echo "$agg_kb" > "$BUILD_PEAK_AGG_FILE"
        prev="$agg_kb"
      fi
      tick=$((tick + 1))
      if (( tick % 60 == 0 )); then
        elapsed=$(( $(date +%s) - BUILD_START_EPOCH ))
        cur_mb=$(( ${agg_kb:-0} / 1024 ))
        peak_mb=$(( ${prev:-0} / 1024 ))
        last_line="$(grep -E '^\[[0-9]+/[0-9]+\]|^(Building|Linking|Build complete|===)' "$build_log" 2>/dev/null | tail -n 1 || true)"
        printf "  ... %s: %ds elapsed | compiler RSS: %d MB (peak %d MB) | %s\n" \
          "$label" "$elapsed" "$cur_mb" "$peak_mb" "${last_line:-planning build...}"
      fi
      sleep 0.25
    done
  ) &
  SAMPLER_PID=$!
  BUILD_EXIT_STATUS=0
  /usr/bin/time -l env RELEASE_CACHE_BYPASS=1 make release STAGE="$STAGE" RELEASE_SCRATCH="$RELEASE_SCRATCH" >"$build_log" 2>"$time_log" || BUILD_EXIT_STATUS=$?
  kill "$SAMPLER_PID" 2>/dev/null || true
  wait "$SAMPLER_PID" 2>/dev/null || true
  SAMPLER_PID=""
}

report_gate1_build() {
  local label="$1" build_log="$2" time_log="$3"
  local end_epoch elapsed real_sec max_rss_bytes max_rss_mb agg_rss_mb warn_threads compiler_steps
  end_epoch="$(date +%s)"
  elapsed=$((end_epoch - BUILD_START_EPOCH))
  real_sec="$(awk '/ real / { print $1; exit }' "$time_log")"
  if [[ -z "$real_sec" ]]; then real_sec="$elapsed"; fi
  max_rss_bytes="$(awk '/maximum resident set size/ { print $1; exit }' "$time_log")"
  max_rss_mb="$(python3 -c "print(f'{int(${max_rss_bytes:-0})/1048576:.1f}')")"
  agg_rss_mb="$(python3 -c "print(f'{int($(cat "$BUILD_PEAK_AGG_FILE" 2>/dev/null || echo 0))/1024:.1f}')")"
  warn_threads="$( (grep -h 'ignoring -num-threads' "$build_log" "$time_log" 2>/dev/null || true) | wc -l | tr -d ' ' )"
  compiler_steps="$(grep -cE '^\[[0-9]+/[0-9]+\] Compiling ' "$build_log" 2>/dev/null || true)"
  echo "  ${label}: ${real_sec}s (target < 120s) | single-proc RSS: ${max_rss_mb} MB | aggregate compiler RSS: ${agg_rss_mb} MB (target < 2048 MB) | compiler jobs: ${compiler_steps} | -num-threads warnings: ${warn_threads}"
  GATE1_REAL_SEC="$real_sec"
  GATE1_MAX_RSS_MB="$max_rss_mb"
  GATE1_AGG_RSS_MB="$agg_rss_mb"
  GATE1_COMPILER_STEPS="$compiler_steps"
  GATE1_WARN_THREADS="$warn_threads"
}

if [[ "$MODE" != "--skip-build" ]]; then
  # Always start Gate 1 from a real, empty scratch directory: a cache symlink
  # or cached .nextnotes-cache-complete entry must never yield a build PASS.
  rm -rf "$RELEASE_SCRATCH"
  echo "[Gate 1] Measuring real clean release build (cache bypassed)..."
  run_release_build "clean compile" "$TMP_DIR/build.log" "$TMP_DIR/time.log"
  if [[ "$BUILD_EXIT_STATUS" -eq 0 ]]; then
    report_gate1_build "Clean build" "$TMP_DIR/build.log" "$TMP_DIR/time.log"
    if python3 -c "import sys; sys.exit(0 if float('${GATE1_REAL_SEC:-9999}') < 120 and float('${GATE1_AGG_RSS_MB:-9999}') < 2048 and float('${GATE1_MAX_RSS_MB:-9999}') < 2048 and int('${GATE1_COMPILER_STEPS:-0}') > 0 else 1)"; then
      echo "  Gate 1 (clean): PASS"
    else
      echo "  Gate 1 (clean): FAIL"
      FAILURES=$((FAILURES+1))
    fi
  else
    echo "  Gate 1: FAIL (clean make release failed; see tail below)"
    tail -n 25 "$TMP_DIR/build.log" || true
    tail -n 15 "$TMP_DIR/time.log" || true
    FAILURES=$((FAILURES+1))
    echo ""
    echo "ABORTING Gates 2–4: refusing to measure a stale app bundle after a failed build."
    printf "\n=== Summary: %d automated gate failure(s) ===\n" "$FAILURES"
    exit 1
  fi

  # 1-line source edit incremental build check. Restored by cleanup trap too.
  GATE1_EDIT_FILE="Sources/NextNotes/Support/Log.swift"
  GATE1_EDIT_BACKUP="$TMP_DIR/gate1-edit-backup.swift"
  if [[ ! -f "$GATE1_EDIT_FILE" ]]; then
    GATE1_EDIT_FILE="Sources/NextNotesMain/main.swift"
  fi
  if [[ -f "$GATE1_EDIT_FILE" ]]; then
    cp -p "$GATE1_EDIT_FILE" "$GATE1_EDIT_BACKUP"
    printf '\n// Roadmap 01 Gate 1 incremental probe\n' >> "$GATE1_EDIT_FILE"
    echo "[Gate 1] Measuring 1-line-edit incremental release build (cache bypassed)..."
    run_release_build "incremental compile" "$TMP_DIR/build-incremental.log" "$TMP_DIR/time-incremental.log"
    cp -p "$GATE1_EDIT_BACKUP" "$GATE1_EDIT_FILE"
    GATE1_EDIT_FILE=""
    GATE1_EDIT_BACKUP=""
    if [[ "$BUILD_EXIT_STATUS" -eq 0 ]]; then
      report_gate1_build "Incremental build (1-line edit)" "$TMP_DIR/build-incremental.log" "$TMP_DIR/time-incremental.log"
      if python3 -c "import sys; sys.exit(0 if float('${GATE1_REAL_SEC:-9999}') < 120 and float('${GATE1_AGG_RSS_MB:-9999}') < 2048 and float('${GATE1_MAX_RSS_MB:-9999}') < 2048 and int('${GATE1_COMPILER_STEPS:-0}') > 0 else 1)"; then
        echo "  Gate 1 (incremental): PASS"
      else
        echo "  Gate 1 (incremental): FAIL"
        FAILURES=$((FAILURES+1))
      fi
    else
      echo "  Gate 1 (incremental): FAIL (make release failed after 1-line edit)"
      tail -n 25 "$TMP_DIR/build-incremental.log" || true
      FAILURES=$((FAILURES+1))
    fi
  else
    echo "  Gate 1 (incremental): FAIL (no shipping source file available for probe)"
    FAILURES=$((FAILURES+1))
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

# ── Gate 2: Cold interactive launch (< 200 ms) & passive RAM (< 250 MB) ──────
# Threshold remains the original < 200 ms; no unilateral warm-up/median weakening.
# Report true cold launch (first process after build) and warm launch (second
# fresh process) separately. Gate 2b requires interactive content attached
# (LAUNCH_STAGE_MAIN_WINDOW_CONTENT_ATTACHED), not the blank window shell.
echo "[Gate 2] Measuring cold/warm interactive launch (FIRST_FRAME + CONTENT_ATTACHED) & passive RAM..."
PROBE_OK=0
PROBE_FF="9999"
PROBE_CONTENT="9999"
PROBE_FOOTPRINT="9999"
PROBE_RSS="9999"
run_launch_probe() {
  local label="$1"
  local log="$TMP_DIR/launch-$label.log"
  local ff="$TMP_DIR/first-frame-$label.txt"
  PROBE_OK=0
  : > "$log"
  rm -f "$ff"
  NEXTNOTES_BENCHMARK_FIRST_FRAME=1 NEXTNOTES_BENCHMARK_FIRST_FRAME_OUT="$ff" "$APP_BIN" >"$log" 2>&1 &
  APP_PID=$!
  for _ in $(seq 1 50); do
    [[ -s "$ff" ]] && break
    kill -0 "$APP_PID" 2>/dev/null || break
    sleep 0.1
  done
  sleep 2
  if ! kill -0 "$APP_PID" 2>/dev/null; then
    echo "  $label: FAIL (app exited during settle window)"
    tail -n 10 "$log" 2>/dev/null | sed 's/^/    /' || true
    APP_PID=""
    return
  fi
  local ff_ms content_ms footprint_mb rss_kb rss_mb stages
  ff_ms="$(awk -F= '/^FIRST_FRAME_MS=/ { print $2; exit }' "$ff" "$log" 2>/dev/null || true)"
  content_ms="$(grep '^LAUNCH_STAGE_MAIN_WINDOW_CONTENT_ATTACHED=' "$log" 2>/dev/null | tail -1 | cut -d= -f2 || true)"
  footprint_mb="N/A"
  if command -v footprint >/dev/null 2>&1; then
    footprint_mb="$(footprint "$APP_PID" 2>/dev/null | awk '/phys_footprint:/ { print $2, $3; exit }' || echo "N/A")"
  fi
  rss_kb="$(ps -o rss= -p "$APP_PID" 2>/dev/null | tr -d ' ' || echo 0)"
  rss_mb="$(python3 -c "print(f'{int(${rss_kb:-0})/1024:.1f}')")"
  stages="$(grep '^LAUNCH_STAGE_' "$log" 2>/dev/null | tr '\n' ' ' || true)"
  echo "  $label | first-frame: ${ff_ms:-N/A} ms | interactive-content: ${content_ms:-N/A} ms | phys_footprint: ${footprint_mb} | RSS: ${rss_mb} MB"
  if [[ -n "$stages" ]]; then echo "    stages: $stages"; fi
  PROBE_FF="${ff_ms:-9999}"
  PROBE_CONTENT="${content_ms:-9999}"
  local fp_num
  fp_num="$(printf '%s\n' "$footprint_mb" | awk '{print $1}')"
  if [[ "$fp_num" =~ ^[0-9]+([.][0-9]+)?$ ]]; then PROBE_FOOTPRINT="$fp_num"; else PROBE_FOOTPRINT="$rss_mb"; fi
  PROBE_RSS="$rss_mb"
  PROBE_OK=1
  kill -TERM "$APP_PID" 2>/dev/null || true
  for _ in $(seq 1 40); do
    kill -0 "$APP_PID" 2>/dev/null || break
    sleep 0.05
  done
  kill -KILL "$APP_PID" 2>/dev/null || true
  wait "$APP_PID" 2>/dev/null || true
  APP_PID=""
}

run_launch_probe "cold"
COLD_OK="$PROBE_OK"
COLD_FF="$PROBE_FF"
COLD_CONTENT="$PROBE_CONTENT"
COLD_FOOTPRINT="$PROBE_FOOTPRINT"
COLD_RSS="$PROBE_RSS"
run_launch_probe "warm"
WARM_OK="$PROBE_OK"
WARM_FF="$PROBE_FF"
WARM_CONTENT="$PROBE_CONTENT"
WARM_FOOTPRINT="$PROBE_FOOTPRINT"
WARM_RSS="$PROBE_RSS"

if [[ "$COLD_OK" -eq 1 && "$WARM_OK" -eq 1 ]]; then
  echo "  Gate 2b (cold interactive content attach < 200 ms): ${COLD_CONTENT} ms; warm: ${WARM_CONTENT} ms (FIRST_FRAME cold ${COLD_FF} ms / warm ${WARM_FF} ms)"
  echo "  Gate 2a (cold/warm footprint and RSS < 250 MB): cold footprint ${COLD_FOOTPRINT} MB / RSS ${COLD_RSS} MB; warm footprint ${WARM_FOOTPRINT} MB / RSS ${WARM_RSS} MB"
  python3 -c "import sys; c=float('${COLD_CONTENT}'); cf=float('${COLD_FOOTPRINT}'); cr=float('${COLD_RSS}'); wf=float('${WARM_FOOTPRINT}'); wr=float('${WARM_RSS}'); sys.exit(0 if c < 200 and cf < 250 and cr < 250 and wf < 250 and wr < 250 else 1)" \
    && echo "  Gate 2: PASS" \
    || { echo "  Gate 2: FAIL"; FAILURES=$((FAILURES+1)); }
else
  echo "  Gate 2: FAIL (launch probe exited during settle window)"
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
