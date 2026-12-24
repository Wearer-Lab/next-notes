#!/usr/bin/env bash
# Remove macOS AppleDouble (._*) sidecar files across the repository (including .git/).
#
# External exFAT/FAT/SMB drives generate ._*.swift and ._pack-*.idx files that break
# SwiftPM/Clang scans and cause noisy "non-monotonic index" errors in git.
#
# Usage:
#   Scripts/clean-appledouble.sh                 # clean repo + .git/ and report count
#   Scripts/clean-appledouble.sh --quiet         # clean silently (for Makefile / git hooks)
#   Scripts/clean-appledouble.sh --dry-run       # list matching ._* files without deleting
#   Scripts/clean-appledouble.sh --install-hooks # install git hooks to run automatically

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
QUIET=0
DRY_RUN=0
INSTALL_HOOKS=0

for arg in "$@"; do
    case "$arg" in
        --quiet|-q) QUIET=1 ;;
        --dry-run|-n) DRY_RUN=1 ;;
        --install-hooks) INSTALL_HOOKS=1 ;;
        --help|-h)
            sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 2
            ;;
    esac
done

install_hooks() {
    local hooks_dir="$ROOT/.git/hooks"
    if [ ! -d "$hooks_dir" ]; then
        echo "No .git/hooks directory found at $hooks_dir" >&2
        exit 1
    fi

    local hook
    for hook in pre-commit pre-push post-checkout post-merge; do
        local target="$hooks_dir/$hook"
        cat > "$target" <<'EOF'
#!/usr/bin/env bash
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
if [ -x "$ROOT/Scripts/clean-appledouble.sh" ]; then
    "$ROOT/Scripts/clean-appledouble.sh" --quiet || true
fi
EOF
        chmod +x "$target"
    done

    if [ "$QUIET" -eq 0 ]; then
        echo "Installed AppleDouble cleanup git hooks (pre-commit, pre-push, post-checkout, post-merge)."
    fi
}

if [ "$INSTALL_HOOKS" -eq 1 ]; then
    install_hooks
fi

if [ "$DRY_RUN" -eq 1 ]; then
    find "$ROOT" \( -name node_modules -o -name .build -o -name .build-offload -o -name .scratch \) -prune -o -name '._*' -type f -print 2>/dev/null || true
    exit 0
fi

if [ "$QUIET" -eq 1 ]; then
    find "$ROOT" \( -name node_modules -o -name .build -o -name .build-offload -o -name .scratch \) -prune -o -name '._*' -type f -delete 2>/dev/null || true
else
    count="$(find "$ROOT" \( -name node_modules -o -name .build -o -name .build-offload -o -name .scratch \) -prune -o -name '._*' -type f -print -delete 2>/dev/null | wc -l | tr -d ' ')"
    echo "Removed $count AppleDouble (._*) file(s) from $ROOT."
fi
