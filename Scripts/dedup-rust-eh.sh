#!/usr/bin/env bash
# Localizes `_rust_eh_personality` inside `libptts_ffi.a` so linking both
# `xn-ptts` (Phonon31m) and `FluidAudio` (`libtext_processing_rs.a`) succeeds
# under Apple ld-prime without duplicate symbol errors.
#
# Idempotent: archives whose `_rust_eh_personality` is already localized are skipped.
set -euo pipefail

SCRATCH_DIR="${1:-}"
if [[ -z "$SCRATCH_DIR" || ! -d "$SCRATCH_DIR" ]]; then
  exit 0
fi

# Note: never pipe `nm -gU` into `grep -q` under `set -o pipefail` — on large
# multi-hundred-member Rust archives, `grep -q` closes the pipe on first match,
# causing `nm` to exit 141 (SIGPIPE) and silently skipping localization.
# `awk` always drains stdin to EOF so SIGPIPE cannot happen.
find_eh_members() {
  local archive="$1"
  nm -gU "$archive" 2>/dev/null | awk '
    /:$/ {
      hdr = $0
      sub(/:$/, "", hdr)
      if (hdr ~ /\(.*\)$/) {
        sub(/^.*\(/, "", hdr)
        sub(/\)$/, "", hdr)
      }
      cur = hdr
      next
    }
    / [A-Z] _rust_eh_personality$/ {
      if (cur != "") {
        print cur
      } else {
        print "__SINGLE_MEMBER__"
      }
    }
  ' | sort -u
}

has_global_eh_personality() {
  local archive="$1"
  nm -gU "$archive" 2>/dev/null | awk '
    / [A-Z] _rust_eh_personality$/ { found = 1 }
    END { exit(found ? 0 : 1) }
  '
}

localize_thin_archive() {
  local archive="$1"
  local members
  members="$(find_eh_members "$archive")"

  if [[ -z "$members" ]]; then
    return 0
  fi

  if [[ "$members" == "__SINGLE_MEMBER__" ]]; then
    members="$(ar t "$archive" 2>/dev/null | grep -v '^__.SYMDEF' | head -n 1 || true)"
    if [[ -z "$members" ]]; then
      return 0
    fi
  fi

  local orig_archive
  orig_archive="$(cd "$(dirname "$archive")" && pwd)/$(basename "$archive")"

  local tmpdir
  tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/dedup-rust-eh.XXXXXX")"
  local rc=0
  (
    cd "$tmpdir"
    while IFS= read -r member; do
      [[ -n "$member" && "$member" != "__SINGLE_MEMBER__" ]] || continue
      ar x "$orig_archive" "$member"
      ld -r -S -unexported_symbol _rust_eh_personality "$member" -o "${member}.local"
      mv "${member}.local" "$member"
      ar r "$orig_archive" "$member"
    done <<< "$members"
    ranlib "$orig_archive"
  ) || rc=$?
  rm -rf "$tmpdir"
  if [[ $rc -ne 0 ]]; then
    return "$rc"
  fi

  echo "dedup-rust-eh: localized _rust_eh_personality in $archive"
}

localize_archive() {
  local archive="$1"
  local info
  info="$(lipo -info "$archive" 2>/dev/null || true)"
  if [[ "$info" == *"Non-fat file"* || -z "$info" ]]; then
    localize_thin_archive "$archive"
    return 0
  fi

  if ! has_global_eh_personality "$archive"; then
    return 0
  fi

  local tmpdir
  tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/dedup-rust-eh-fat.XXXXXX")"
  local rc=0
  (
    local archs
    archs="$(lipo -archs "$archive")"
    local slices=()
    for arch in $archs; do
      local slice="$tmpdir/lib-${arch}.a"
      lipo -thin "$arch" "$archive" -output "$slice"
      localize_thin_archive "$slice"
      slices+=("$slice")
    done
    lipo -create "${slices[@]}" -output "$archive.new"
    mv "$archive.new" "$archive"
  ) || rc=$?
  rm -rf "$tmpdir"
  if [[ $rc -ne 0 ]]; then
    return "$rc"
  fi

  echo "dedup-rust-eh: localized _rust_eh_personality in universal archive $archive"
}

while IFS= read -r archive; do
  [[ -n "$archive" ]] || continue
  localize_archive "$archive"
done < <(find -L "$SCRATCH_DIR" -name 'libptts_ffi.a' -type f 2>/dev/null)
