#!/usr/bin/env python3
"""Content-addressed cache for clean SwiftPM release builds.

``prepare`` computes a stable key from the repo checkout, toolchain and build
flags, then points the requested scratch path (a symlink) at an internal cache
entry:

    <cache-root>/<sha256-key>  <--  <scratch-path>

SwiftPM still receives the exact same logical ``--scratch-path`` string, so
paths embedded in build descriptions are stable across clean builds, while the
actual gigabytes live on the internal APFS cache root instead of a slow
external volume. On a cache hit the scratch symlink is re-pointed at the
existing entry; on a miss the entry is created and the normal release build
populates it in place.

Cache entries are never deleted by this script. Replacing a scratch path only
unlinks/replaces the scratch entry itself (a symlink or an old real directory),
never the cache target. ``save`` records metadata after a successful build and
``status`` lists the entries.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import sys
from pathlib import Path

CACHE_SCHEMA_VERSION = 1
DEFAULT_CACHE_ROOT = "~/Library/Caches/NextNotesBuild/release-cache"
COMPLETE_MARKER = ".nextnotes-cache-complete"

# Build-relevant working-tree inputs. The cache script itself is hashed
# separately so a logic change invalidates old entries too.
BUILD_INPUT_PATHS = (
    "Sources",
    "Package.swift",
    "Package.resolved",
    "config/release-trim-excludes.txt",
    "Makefile",
    "Vendor/PhononASR",
    "Tools",
)

SKIP_DIR_NAMES = frozenset({".git", ".build", "__pycache__"})
SKIP_FILE_NAMES = frozenset({".DS_Store"})
SKIP_FILE_SUFFIXES = (".pyc", ".pyo")

KEY_RE = re.compile(r"^[0-9a-f]{64}$")
CHUNK = 1024 * 1024


class CacheError(RuntimeError):
    pass


def _lexical_abs(value: str | Path) -> str:
    """Absolute, normalized path without resolving the final symlink."""
    return os.path.abspath(os.path.expanduser(os.fspath(value)))


def _is_within(path: Path, root: Path) -> bool:
    try:
        path.relative_to(root)
        return True
    except ValueError:
        return False


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _update_hash_with_file(h: "hashlib._Hash", path: Path, label: str) -> None:
    st = path.stat()
    h.update(b"F\0" + label.encode("utf-8", "surrogateescape") + b"\0")
    h.update(f"{st.st_size}\0{1 if st.st_mode & 0o111 else 0}\0".encode())
    with path.open("rb") as f:
        while True:
            chunk = f.read(CHUNK)
            if not chunk:
                break
            h.update(chunk)
    h.update(b"\0")


def hash_build_inputs(repo_root: Path) -> str:
    """Hash build inputs using git's index/diff (fast even on slow exFAT volumes).

    The previous implementation walked every build-input file and read its bytes on
    each cache lookup; on this repo's external USB source volume that took minutes
    under I/O contention. Git already stores content hashes for tracked files, so:
      - index entries (mode + blob hash + path) come from ``git ls-files -s``;
      - working-tree edits come from ``git diff HEAD --binary``;
      - untracked files (rare) are hashed by content.
    Outside a git worktree, fall back to the full content walk.
    """
    rc, out = _run_git(repo_root, ["rev-parse", "--is-inside-work-tree"])
    if rc != 0 or out != b"true":
        return _hash_build_inputs_walk(repo_root)

    h = hashlib.sha256()
    rc, index_raw = _run_git(
        repo_root,
        ["ls-files", "-s", "-z", "--", *BUILD_INPUT_PATHS],
        binary=True,
    )
    if rc != 0:
        return _hash_build_inputs_walk(repo_root)
    h.update(b"I\0" + index_raw + b"\0")

    rc, diff_raw = _run_git(
        repo_root,
        ["diff", "--binary", "--no-color", "--no-ext-diff", "--no-textconv", "HEAD", "--", *BUILD_INPUT_PATHS],
        binary=True,
    )
    if rc != 0:
        return _hash_build_inputs_walk(repo_root)
    h.update(b"W\0" + diff_raw + b"\0")

    rc, untracked_raw = _run_git(
        repo_root,
        ["ls-files", "--others", "--exclude-standard", "-z", "--", *BUILD_INPUT_PATHS],
        binary=True,
    )
    if rc != 0:
        return _hash_build_inputs_walk(repo_root)
    if untracked_raw:
        for raw_name in sorted(filter(None, untracked_raw.split(b"\0"))):
            rel = raw_name.decode("utf-8", "surrogateescape")
            path = repo_root / rel
            try:
                st = path.lstat()
            except OSError as exc:
                h.update(b"E\0" + raw_name + b"\0" + str(exc.errno).encode() + b"\0")
                continue
            if stat.S_ISLNK(st.st_mode):
                try:
                    target = os.readlink(path)
                except OSError:
                    target = "<unreadable>"
                h.update(b"L\0" + raw_name + b"\0" + target.encode("utf-8", "surrogateescape") + b"\0")
            elif stat.S_ISREG(st.st_mode):
                _update_hash_with_file(h, path, rel)
    return h.hexdigest()


def _hash_build_inputs_walk(repo_root: Path) -> str:
    """Fallback content walk for non-git checkouts."""
    h = hashlib.sha256()
    for rel in BUILD_INPUT_PATHS:
        path = repo_root / rel
        try:
            st = path.lstat()
        except FileNotFoundError:
            h.update(b"M\0" + rel.encode("utf-8", "surrogateescape") + b"\0")
            continue

        if stat.S_ISLNK(st.st_mode):
            target = os.readlink(path)
            h.update(
                b"L\0"
                + rel.encode("utf-8", "surrogateescape")
                + b"\0"
                + target.encode("utf-8", "surrogateescape")
                + b"\0"
            )
        elif stat.S_ISREG(st.st_mode):
            _update_hash_with_file(h, path, rel)
        elif stat.S_ISDIR(st.st_mode):
            h.update(b"D\0" + rel.encode("utf-8", "surrogateescape") + b"\0")
            _walk_directory(h, path, rel)
        else:
            h.update(b"X\0" + rel.encode("utf-8", "surrogateescape") + b"\0")

    return h.hexdigest()


def _walk_directory(h: "hashlib._Hash", directory: Path, rel_prefix: str) -> None:
    try:
        entries = sorted(os.scandir(directory), key=lambda e: e.name)
    except OSError as exc:
        h.update(
            b"E\0"
            + rel_prefix.encode("utf-8", "surrogateescape")
            + b"\0"
            + str(exc.errno).encode()
            + b"\0"
        )
        return

    for entry in entries:
        name = entry.name
        if name in SKIP_DIR_NAMES or name in SKIP_FILE_NAMES:
            continue
        if name.endswith(SKIP_FILE_SUFFIXES):
            continue
        rel = f"{rel_prefix}/{name}"
        try:
            st = entry.stat(follow_symlinks=False)
        except OSError as exc:
            h.update(
                b"E\0"
                + rel.encode("utf-8", "surrogateescape")
                + b"\0"
                + str(exc.errno).encode()
                + b"\0"
            )
            continue

        if stat.S_ISLNK(st.st_mode):
            try:
                target = os.readlink(entry.path)
            except OSError:
                target = "<unreadable>"
            h.update(
                b"L\0"
                + rel.encode("utf-8", "surrogateescape")
                + b"\0"
                + target.encode("utf-8", "surrogateescape")
                + b"\0"
            )
        elif stat.S_ISDIR(st.st_mode):
            h.update(b"D\0" + rel.encode("utf-8", "surrogateescape") + b"\0")
            _walk_directory(h, Path(entry.path), rel)
        elif stat.S_ISREG(st.st_mode):
            try:
                _update_hash_with_file(h, Path(entry.path), rel)
            except OSError as exc:
                h.update(
                    b"E\0"
                    + rel.encode("utf-8", "surrogateescape")
                    + b"\0"
                    + str(exc.errno).encode()
                    + b"\0"
                )
        else:
            h.update(b"X\0" + rel.encode("utf-8", "surrogateescape") + b"\0")


def _run_git(repo_root: Path, args: list[str], binary: bool = False):
    env = os.environ.copy()
    env["LC_ALL"] = "C"
    env["GIT_OPTIONAL_LOCKS"] = "0"
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo_root), *args],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            timeout=60,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return 1, exc.__class__.__name__.encode()
    return proc.returncode, (proc.stdout if binary else proc.stdout.strip())


def git_key_inputs(repo_root: Path) -> dict:
    rc, out = _run_git(repo_root, ["rev-parse", "--is-inside-work-tree"])
    if rc != 0 or out != b"true":
        return {"git_worktree": False, "reference": "no-git-head", "dirty_status_sha256": None, "diff_sha256": None}

    rc, head_raw = _run_git(repo_root, ["rev-parse", "--verify", "HEAD"])
    head = head_raw.decode("utf-8", "replace") if rc == 0 and head_raw else "NO_HEAD"

    pathspec = ["--", *BUILD_INPUT_PATHS]
    rc_status, status_raw = _run_git(
        repo_root,
        ["status", "--porcelain=v1", "-z", "--untracked-files=all", *pathspec],
        binary=True,
    )
    rc_diff, diff_raw = _run_git(
        repo_root,
        ["diff", "--binary", "--no-color", "--no-ext-diff", "--no-textconv", "HEAD", *pathspec],
        binary=True,
    )

    def digest_or_error(rc: int, raw: bytes) -> str:
        if rc != 0:
            return f"ERROR:{_sha256_bytes(raw)}" if raw else "ERROR"
        return _sha256_bytes(raw)

    return {
        "git_worktree": True,
        "head": head,
        "dirty_status_sha256": digest_or_error(rc_status, status_raw),
        "diff_sha256": digest_or_error(rc_diff, diff_raw),
    }


def _capture_version(command: list[str], cwd: Path) -> str:
    env = os.environ.copy()
    env["LC_ALL"] = "C"
    try:
        proc = subprocess.run(
            command,
            cwd=str(cwd),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            env=env,
            timeout=60,
            check=False,
        )
    except FileNotFoundError:
        return "<unavailable>"
    except subprocess.TimeoutExpired:
        return "<timeout>"
    except OSError as exc:
        return f"<error:{exc.__class__.__name__}>"
    text = proc.stdout.decode("utf-8", "replace").strip()
    if proc.returncode != 0:
        return f"<exit {proc.returncode}: {text}>"
    return text


def toolchain_inputs(repo_root: Path) -> dict:
    return {
        "swift_version": _capture_version(["swift", "--version"], repo_root),
        "xcode_version": _capture_version(["xcodebuild", "-version"], repo_root),
        "developer_dir": _capture_version(["xcode-select", "-p"], repo_root),
    }


def script_sha256() -> str:
    return _sha256_bytes(Path(__file__).resolve().read_bytes())


def key_material(args, repo_root: Path, scratch_abs: str, cache_root_abs: str) -> dict:
    material = {
        "schema": CACHE_SCHEMA_VERSION,
        "script_sha256": script_sha256(),
        "repo_root": os.path.realpath(repo_root),
        "scratch_path": scratch_abs,
        # The scratch string is already part of the key because SwiftPM embeds
        # it in build descriptions; cache_root is deliberately NOT part of the
        # key so a moved cache root can still reuse entries.
        "config": args.config,
        "release_trim": str(args.release_trim),
        "build_system": args.build_system,
        "swift_build_flags": args.swift_build_flags,
        "extra_key": list(args.extra_key or []),
        "tree_sha256": hash_build_inputs(repo_root),
        "git": git_key_inputs(repo_root),
        "toolchain": toolchain_inputs(repo_root),
    }
    return material


def compute_key(args, repo_root: Path, scratch_abs: str, cache_root_abs: str) -> tuple[str, dict]:
    material = key_material(args, repo_root, scratch_abs, cache_root_abs)
    payload = json.dumps(material, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    return _sha256_bytes(payload), material


def _resolve_cache_root(cache_root_arg: str) -> Path:
    raw = Path(os.path.expanduser(cache_root_arg))
    return Path(os.path.realpath(str(raw)))


def _guard_paths(scratch_abs: str, cache_root: Path) -> None:
    scratch = Path(scratch_abs)
    if str(scratch) == os.path.sep:
        raise CacheError("refusing to use '/' as the release scratch path")

    # Resolve the scratch's parent (but not the scratch leaf itself, which may
    # already be a symlink into the cache root). This catches cache roots nested
    # under scratch through either lexical paths or symlinked parents.
    parent_real = Path(os.path.realpath(str(scratch.parent)))
    scratch_location = parent_real / scratch.name

    if scratch_location == cache_root:
        raise CacheError(f"release scratch path and cache root are the same path: {scratch_location}")
    if _is_within(scratch_location, cache_root):
        raise CacheError(
            f"release scratch path ({scratch_location}) is inside the cache root ({cache_root}); "
            "choose a separate scratch location"
        )
    if _is_within(cache_root, scratch_location):
        raise CacheError(
            f"cache root ({cache_root}) is inside the release scratch path ({scratch_location}); "
            "choose a cache root outside the scratch tree"
        )


def _link_points_to(link: Path, target: Path) -> bool:
    try:
        raw = os.readlink(link)
    except OSError:
        return False
    if not os.path.isabs(raw):
        raw = os.path.join(str(link.parent), raw)
    if os.path.normpath(raw) == os.path.normpath(str(target)):
        return True
    try:
        return os.path.realpath(raw) == os.path.realpath(str(target))
    except OSError:
        return False


def _atomic_symlink(link: Path, target: Path) -> None:
    parent = link.parent
    parent.mkdir(parents=True, exist_ok=True)
    tmp = parent / f".{link.name}.release-cache-{os.getpid()}-{secrets.token_hex(4)}"
    try:
        os.symlink(str(target), str(tmp))
        os.replace(str(tmp), str(link))
    finally:
        if os.path.lexists(tmp):
            try:
                os.unlink(tmp)
            except OSError:
                pass


def _ensure_scratch_symlink(scratch: Path, entry: Path) -> str:
    """Point scratch at entry without following/deleting the cache target."""
    try:
        st = os.lstat(scratch)
    except FileNotFoundError:
        _atomic_symlink(scratch, entry)
        return "linked"

    mode = st.st_mode
    if stat.S_ISLNK(mode):
        if _link_points_to(scratch, entry):
            return "already-linked"
        _atomic_symlink(scratch, entry)
        return "relinked"

    if stat.S_ISDIR(mode):
        if os.path.ismount(scratch):
            raise CacheError(f"refusing to replace mount point at release scratch path: {scratch}")
        try:
            if os.path.samefile(scratch, entry):
                raise CacheError(
                    f"release scratch path is the cache entry itself: {scratch} -> {entry}"
                )
        except FileNotFoundError:
            pass

        parent = scratch.parent
        backup = parent / f".{scratch.name}.replaced-{os.getpid()}-{secrets.token_hex(4)}"
        os.rename(scratch, backup)
        try:
            _atomic_symlink(scratch, entry)
        except Exception:
            # Roll back the original directory if the symlink could not be laid down.
            if not os.path.lexists(scratch):
                try:
                    os.rename(backup, scratch)
                except OSError:
                    pass
            raise
        # shutil.rmtree unlinks symlinks inside the old directory instead of
        # following them, so an old scratch containing links to cache entries
        # cannot delete any cache target.
        try:
            shutil.rmtree(backup)
        except OSError as exc:
            print(
                f"warning: could not remove replaced scratch backup {backup}: {exc}",
                file=sys.stderr,
            )
        return "replaced-dir"

    if stat.S_ISREG(mode):
        _atomic_symlink(scratch, entry)
        return "replaced-file"

    raise CacheError(f"unsupported filesystem object at release scratch path: {scratch}")


def _entry_path(cache_root: Path, key: str) -> Path:
    return cache_root / key


def cmd_prepare(args) -> int:
    repo_root = Path(_lexical_abs(args.repo_root))
    if not repo_root.is_dir():
        raise CacheError(f"repo root is not a directory: {repo_root}")

    scratch_abs = _lexical_abs(args.scratch_path)
    cache_root = _resolve_cache_root(args.cache_root or DEFAULT_CACHE_ROOT)
    _guard_paths(scratch_abs, cache_root)

    key, material = compute_key(args, repo_root, scratch_abs, cache_root)
    cache_root.mkdir(parents=True, exist_ok=True)
    entry = _entry_path(cache_root, key)

    hit = False
    try:
        st = os.lstat(entry)
    except FileNotFoundError:
        try:
            entry.mkdir(mode=0o755)
        except FileExistsError:
            st = os.lstat(entry)
        else:
            hit = False
            st = None
    if st is not None:
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            raise CacheError(f"cache entry exists but is not a real directory: {entry}")
        hit = (entry / COMPLETE_MARKER).is_file()

    action = _ensure_scratch_symlink(Path(scratch_abs), entry)
    label = "HIT" if hit else "MISS"
    print(
        f"CACHE {label} key={key} path={entry} scratch={scratch_abs} action={action}",
        flush=True,
    )
    return 0


def cmd_mark_complete(args) -> int:
    repo_root = Path(_lexical_abs(args.repo_root))
    if not repo_root.is_dir():
        raise CacheError(f"repo root is not a directory: {repo_root}")
    scratch_abs = _lexical_abs(args.scratch_path)
    cache_root = _resolve_cache_root(args.cache_root or DEFAULT_CACHE_ROOT)
    _guard_paths(scratch_abs, cache_root)
    key, material = compute_key(args, repo_root, scratch_abs, cache_root)
    entry = _entry_path(cache_root, key)
    try:
        st = os.lstat(entry)
    except FileNotFoundError as exc:
        raise CacheError(f"cannot mark missing cache entry {entry}") from exc
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        raise CacheError(f"cache entry exists but is not a real directory: {entry}")
    record = {
        "key": key,
        "schema": material["schema"],
        "completed_at": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
        "repo_root": material["repo_root"],
        "scratch_path": material["scratch_path"],
        "git": material.get("git"),
    }
    marker = entry / COMPLETE_MARKER
    tmp = entry / f".{COMPLETE_MARKER}.{os.getpid()}.{secrets.token_hex(4)}"
    tmp.write_text(json.dumps(record, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, marker)
    print(f"CACHE COMPLETE key={key} path={entry} marker={marker}")
    return 0


def cmd_save(args) -> int:
    repo_root = Path(_lexical_abs(args.repo_root))
    if not repo_root.is_dir():
        raise CacheError(f"repo root is not a directory: {repo_root}")
    scratch_abs = _lexical_abs(args.scratch_path)
    cache_root = _resolve_cache_root(args.cache_root or DEFAULT_CACHE_ROOT)
    _guard_paths(scratch_abs, cache_root)

    key, material = compute_key(args, repo_root, scratch_abs, cache_root)
    entry = _entry_path(cache_root, key)
    try:
        st = os.lstat(entry)
    except FileNotFoundError as exc:
        raise CacheError(f"cannot save missing cache entry {entry}") from exc
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        raise CacheError(f"cache entry exists but is not a real directory: {entry}")

    meta_dir = cache_root / ".meta"
    meta_dir.mkdir(parents=True, exist_ok=True)
    record = {
        "key": key,
        "schema": material["schema"],
        "saved_at": dt.datetime.now(dt.timezone.utc).isoformat(timespec="seconds"),
        "repo_root": material["repo_root"],
        "scratch_path": material["scratch_path"],
        "inputs": material,
    }
    target = meta_dir / f"{key}.json"
    tmp = meta_dir / f".{key}.json.{os.getpid()}.{secrets.token_hex(4)}"
    tmp.write_text(json.dumps(record, sort_keys=True, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, target)
    print(f"CACHE SAVED key={key} path={entry} meta={target}")
    return 0


def _entry_bytes(path: Path) -> int:
    total = 0
    for root, dirs, files in os.walk(path, followlinks=False):
        for name in dirs:
            if os.path.islink(os.path.join(root, name)):
                total += 0
        for name in files:
            full = os.path.join(root, name)
            try:
                total += os.lstat(full).st_size
            except OSError:
                pass
    return total


def cmd_status(args) -> int:
    cache_root = _resolve_cache_root(args.cache_root or DEFAULT_CACHE_ROOT)
    if not cache_root.exists():
        print(f"CACHE STATUS root={cache_root} entries=0")
        return 0

    entries = []
    for child in sorted(cache_root.iterdir(), key=lambda p: p.name):
        if not KEY_RE.fullmatch(child.name):
            continue
        if args.key and child.name != args.key:
            continue
        try:
            st = child.lstat()
        except OSError:
            continue
        if stat.S_ISDIR(st.st_mode) and not stat.S_ISLNK(st.st_mode):
            entries.append(child)

    print(f"CACHE STATUS root={cache_root} entries={len(entries)}")
    meta_dir = cache_root / ".meta"
    for entry in entries:
        saved_at = "-"
        complete = (entry / COMPLETE_MARKER).is_file()
        meta_file = meta_dir / f"{entry.name}.json"
        if meta_file.is_file():
            try:
                saved_at = str(json.loads(meta_file.read_text(encoding="utf-8")).get("saved_at", "-"))
            except (OSError, ValueError):
                saved_at = "?"
        size_part = ""
        if args.sizes:
            size_part = f" bytes={_entry_bytes(entry)}"
        print(f"CACHE ENTRY key={entry.name} path={entry}{size_part} saved_at={saved_at} complete={complete}")
    return 0


def add_key_arguments(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--repo-root", default=".", help="repository root (default: current directory)")
    parser.add_argument("--scratch-path", required=True, help="release scratch path to symlink into the cache")
    parser.add_argument(
        "--cache-root",
        default=os.environ.get("NEXTNOTES_RELEASE_CACHE_ROOT", DEFAULT_CACHE_ROOT),
        help=f"cache root (default: {DEFAULT_CACHE_ROOT})",
    )
    parser.add_argument("--config", default="release", help="SwiftPM configuration (default: release)")
    parser.add_argument("--release-trim", default="1", help="NEXTNOTES_RELEASE_TRIM value used by the build")
    parser.add_argument("--build-system", default="native", help="SwiftPM build system (default: native)")
    parser.add_argument("--swift-build-flags", default="", help="exact SWIFT_BUILD_FLAGS passed to swift build")
    parser.add_argument(
        "--extra-key",
        action="append",
        default=[],
        help="additional key component (repeatable; order-sensitive)",
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    prepare = sub.add_parser("prepare", help="compute key and point scratch at the cache entry")
    add_key_arguments(prepare)
    prepare.set_defaults(func=cmd_prepare)

    complete = sub.add_parser("mark-complete", help="write the completed-cache marker after a successful build")
    add_key_arguments(complete)
    complete.set_defaults(func=cmd_mark_complete)

    save = sub.add_parser("save", help="record metadata for a populated cache entry")
    add_key_arguments(save)
    save.set_defaults(func=cmd_save)

    status = sub.add_parser("status", help="list cache entries")
    status.add_argument(
        "--cache-root",
        default=os.environ.get("NEXTNOTES_RELEASE_CACHE_ROOT", DEFAULT_CACHE_ROOT),
        help=f"cache root (default: {DEFAULT_CACHE_ROOT})",
    )
    status.add_argument("--key", default=None, help="show only this exact key")
    status.add_argument("--sizes", action="store_true", help="sum allocated file bytes per entry (can be slow)")
    status.set_defaults(func=cmd_status)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except CacheError as exc:
        print(f"release-build-cache: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
