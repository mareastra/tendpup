#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# tendpup uninstall.sh — remove the tendpup installation.
# Removes the binary, user units, mirror and staging leftovers. Configuration
# and state directories are always kept and Next steps are printed with rm -rf
# commands for existing directories.
# Idempotent: absent files are ignored and exit status is 0.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/uninstall.sh | sh
#   ./uninstall.sh
set -eu

usage() {
    echo "usage: ./uninstall.sh"
}

if [ "$#" -ne 0 ]; then
    usage >&2
    exit 2
fi

if [ "$(id -u)" = "0" ]; then
    echo "uninstall.sh: refusing to run as root" >&2
    exit 1
fi

if [ -z "${HOME:-}" ]; then
    echo "uninstall.sh: HOME is not set" >&2
    exit 1
fi
case "$HOME" in
    /*) ;;
    *) echo "uninstall.sh: HOME must be an absolute path: $HOME" >&2; exit 1 ;;
esac
if [ "$HOME" = "/" ]; then
    echo "uninstall.sh: refusing to use HOME=/" >&2
    exit 1
fi

# Single systemctl --user entry point (preserves argv exactly).
sys() {
    systemctl --user "$@"
}

BIN_DIR="$HOME/.local/bin"
UNIT_DIR="$HOME/.config/systemd/user"
MIRROR_ROOT="$HOME/.config/containers/systemd"

remove_file() {
    if [ -e "$1" ] || [ -L "$1" ]; then
        rm -f "$1"
        echo "uninstall.sh: removed $1"
    fi
}

remove_dir() {
    if [ -e "$1" ] || [ -L "$1" ]; then
        rm -rf "$1"
        echo "uninstall.sh: removed $1"
    fi
}

# Acquire the installer lock before stopping/deleting anything, matching
# install.sh. If BIN_DIR is absent there is nothing installed; skip the lock
# so the idempotent nothing-installed path works.
if [ -d "$BIN_DIR" ]; then
    command -v flock >/dev/null 2>&1 || { echo "uninstall.sh: flock not found; refusing to run without locking" >&2; exit 1; }
    exec 9>>"$BIN_DIR/.tendpup-install.lock"
    if ! flock -n 9; then
        echo "uninstall.sh: another install or uninstall is in progress (lock held); refusing to run concurrently" >&2
        exit 1
    fi
fi

# Stop and disable units; absent/not-loaded units are fine.
for unit in tendpup.timer tendpup.service; do
    sys stop "$unit" 2>/dev/null || true
    sys disable "$unit" 2>/dev/null || true
done

# Fail closed before deleting anything if any unit is running or its state
# is empty/unexpected. Stop failures are tolerated only for inactive|failed|
# unknown (not loaded or already stopped).
for unit in tendpup.timer tendpup.service; do
    state="$(sys is-active "$unit" 2>/dev/null || true)"
    case "$state" in
        inactive|failed|unknown) ;;
        *)
            echo "uninstall.sh: $unit is still ${state:-empty} after stop; refusing to delete files" >&2
            exit 1
            ;;
    esac
done

for unit in tendpup.timer tendpup.service; do
    remove_file "$UNIT_DIR/$unit"
done

remove_file "$BIN_DIR/tendpup"
# Lock file and staging/backup directories in ~/.local/bin.
for path in "$BIN_DIR"/.tendpup-*; do
    if [ -e "$path" ] || [ -L "$path" ]; then
        rm -rf "$path"
        echo "uninstall.sh: removed $path"
    fi
done
remove_dir "$MIRROR_ROOT/tendpup"
sys daemon-reload 2>/dev/null || true
echo "uninstall.sh: configuration and state preserved:"
for path in "$HOME/.config/tendpup" "$HOME/.local/state/tendpup"; do
    if [ -e "$path" ] || [ -L "$path" ]; then
        echo "  kept $path"
    else
        echo "  (absent) $path"
    fi
done
echo "Next steps (optional, to remove preserved configuration and state):"
FOUND_PRESERVED=0
for path in "$HOME/.config/tendpup" "$HOME/.local/state/tendpup"; do
    if [ -e "$path" ] || [ -L "$path" ]; then
        echo "  rm -rf $path"
        FOUND_PRESERVED=1
    fi
done
if [ "$FOUND_PRESERVED" = "0" ]; then
    echo "  (nothing to remove; configuration and state directories are absent)"
fi
