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

localize_thin_archive() {
  local archive="$1"
  if ! nm -gU "$archive" 2>/dev/null | grep -qE ' [A-Z] _rust_eh_personality$'; then
    return 0
  fi

  # Find exact archive member(s) exporting global `_rust_eh_personality`.
  # On macOS, `nm -gU` prints either `member.o:` or `archive.a(member.o):` headers.
  local members
  members="$(nm -gU "$archive" 2>/dev/null | awk '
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
      if (cur != "") print cur
    }
  ' | sort -u)"

  # Fallback for single-member archives where `nm -gU` may omit the header line.
  if [[ -z "$members" ]]; then
    members="$(ar t "$archive" 2>/dev/null | grep -v '^__.SYMDEF' | head -n 1 || true)"
  fi

  if [[ -z "$members" ]]; then
    return 0
  fi

  local orig_archive
  orig_archive="$(cd "$(dirname "$archive")" && pwd)/$(basename "$archive")"

  local tmpdir
  tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/dedup-rust-eh.XXXXXX")"
  local rc=0
  (
    cd "$tmpdir"
    while IFS= read -r member; do
      [[ -n "$member" ]] || continue
      ar x "$orig_archive" "$member"
      ld -r -unexported_symbol _rust_eh_personality "$member" -o "${member}.local"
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

  # Universal archive: split by arch, localize each slice, recombine.
  if ! nm -gU "$archive" 2>/dev/null | grep -qE ' [A-Z] _rust_eh_personality$'; then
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
