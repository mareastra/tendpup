#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# tendpup uninstall.sh — remove tendpup and any legacy quadletward install.
# By default configuration and state directories are kept and Next steps are
# printed with rm -rf commands for existing directories; --purge removes them.
# Idempotent: absent files are ignored and exit status is 0.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/uninstall.sh | sh -s -- [--yes] [--purge]
#   ./uninstall.sh [--yes] [--purge]
#   ./uninstall.sh --help
set -eu

ASSUME_YES=0
PURGE=0

usage() {
    echo "usage: ./uninstall.sh [--yes] [--purge]"
    echo "  --yes    do not prompt for confirmation (required when stdin is not a tty)"
    echo "  --purge  also remove ~/.config and ~/.local/state for tendpup and quadletward (default keeps them and prints next steps)"
}

for arg in "$@"; do
    case "$arg" in
        --help|-h) usage; exit 0 ;;
        --yes) ASSUME_YES=1 ;;
        --purge) PURGE=1 ;;
        *) echo "uninstall.sh: unknown argument: $arg" >&2; usage >&2; exit 2 ;;
    esac
done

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

if [ "$ASSUME_YES" = "0" ]; then
    if [ ! -t 0 ]; then
        echo "uninstall.sh: stdin is not a terminal; pass --yes to uninstall non-interactively" >&2
        exit 1
    fi
    printf 'Remove tendpup (and legacy quadletward) installation? [y/N] '
    reply=""
    IFS= read -r reply || reply=""
    case "$reply" in
        y|Y|yes|YES) ;;
        *) echo "uninstall.sh: aborted" >&2; exit 1 ;;
    esac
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

# Stop and disable current and legacy units; absent/not-loaded units are fine.
for unit in tendpup.timer tendpup.service quadletward.timer quadletward.service; do
    sys stop "$unit" 2>/dev/null || true
    sys disable "$unit" 2>/dev/null || true
done

# Fail closed before deleting anything if any unit is still active.
for unit in tendpup.timer tendpup.service quadletward.timer quadletward.service; do
    state="$(sys is-active "$unit" 2>/dev/null || true)"
    if [ "$state" = "active" ]; then
        echo "uninstall.sh: $unit is still active after stop; refusing to delete files" >&2
        exit 1
    fi
done

for unit in tendpup.timer tendpup.service quadletward.timer quadletward.service; do
    remove_file "$UNIT_DIR/$unit"
done
sys daemon-reload 2>/dev/null || true

remove_file "$BIN_DIR/tendpup"
remove_file "$BIN_DIR/quadletward"
# Lock file and staging/backup directories in ~/.local/bin.
for path in "$BIN_DIR"/.tendpup-* "$BIN_DIR"/.quadletward-*; do
    if [ -e "$path" ] || [ -L "$path" ]; then
        rm -rf "$path"
        echo "uninstall.sh: removed $path"
    fi
done

remove_dir "$MIRROR_ROOT/tendpup"
remove_dir "$MIRROR_ROOT/quadletward"

if [ "$PURGE" = "1" ]; then
    remove_dir "$HOME/.config/tendpup"
    remove_dir "$HOME/.config/quadletward"
    remove_dir "$HOME/.local/state/tendpup"
    remove_dir "$HOME/.local/state/quadletward"
    echo "uninstall.sh: configuration and state removed (--purge)"
else
    echo "uninstall.sh: configuration and state preserved (use --purge to remove):"
    for path in "$HOME/.config/tendpup" "$HOME/.config/quadletward" \
        "$HOME/.local/state/tendpup" "$HOME/.local/state/quadletward"; do
        if [ -e "$path" ] || [ -L "$path" ]; then
            echo "  kept $path"
        else
            echo "  (absent) $path"
        fi
    done
    echo "Next steps (optional, to remove preserved configuration and state):"
    FOUND_PRESERVED=0
    for path in "$HOME/.config/tendpup" "$HOME/.config/quadletward" \
        "$HOME/.local/state/tendpup" "$HOME/.local/state/quadletward"; do
        if [ -e "$path" ] || [ -L "$path" ]; then
            echo "  rm -rf $path"
            FOUND_PRESERVED=1
        fi
    done
    if [ "$FOUND_PRESERVED" = "0" ]; then
        echo "  (nothing to remove; configuration and state directories are absent)"
    fi
fi
