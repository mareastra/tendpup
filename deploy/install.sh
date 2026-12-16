#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# quadletward install.sh — manual operator install/update.
# Verifies SHA256SUMS, installs the binary + units, enables the timer.
# No self-update: re-running this script is the update path.
#
# Usage: ./install.sh [--no-start]
#   --no-start (fresh installs only): install files, run daemon-reload,
#     leave the timer stopped and NOT enabled, and print the manual
#     enable sequence. Updates ignore --no-start and preserve the
#     timer's prior active/paused state as before.
#   Unknown arguments are rejected before any check or install runs.
#
# Installer safety:
#  1. SHA256SUMS must list exactly the five payload files (no
#     omissions/extras) and verify first (integrity, not authenticity).
#  2. Architecture mapping verified before replacing anything.
#  3. Payloads are staged in a temp dir; the staged copies are
#     re-verified against the manifest and the staged binary's
#     `version` output is verified BEFORE the installed binary
#     is touched.
#  4. An exclusive flock serializes installers for the whole run
#     (a second concurrent install refuses).
#  5. The timer's prior active state is recorded before it is stopped.
#  6. Previous binary+units are backed up before replacement; the
#     timer+service are stopped and verified inactive (drained)
#     before replacement; any failure after the stop point rolls
#     them back (EXIT trap) and restores the timer's prior state.
#  7. Files are installed by rename from the staging dir (atomic per
#     file on the same filesystem), never by writing in place.
set -eu

# Single systemctl --user entry point (preserves argv exactly).
sys() {
    systemctl --user "$@"
}

# Parse args BEFORE anything else (before root/checksum/install work).
NO_START=0
for arg in "$@"; do
    case "$arg" in
        --no-start) NO_START=1 ;;
        --help|-h) echo "usage: ./install.sh [--no-start]"; exit 0 ;;
        *) echo "install.sh: unknown argument: $arg" >&2; echo "usage: ./install.sh [--no-start]" >&2; exit 2 ;;
    esac
done

DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR"

if [ "$(id -u)" = "0" ]; then
    echo "install.sh: refusing to run as root" >&2
    exit 1
fi

# --- 1. SHA256SUMS first -------------------------------------------------
if [ ! -f SHA256SUMS ]; then
    echo "install.sh: SHA256SUMS missing; refusing to install unverified binary" >&2
    exit 1
fi
# Exact manifest: `sha256sum -c` alone would accept a manifest that
# omits or adds payload files (e.g. an unverified quadletward.timer).
# Require exactly the five bare filenames staged below.
if [ "$(awk '{print $2}' SHA256SUMS | sort | tr '\n' ' ')" != "config.json.example install.sh quadletward quadletward.service quadletward.timer " ]; then
    echo "install.sh: SHA256SUMS must list exactly: config.json.example install.sh quadletward quadletward.service quadletward.timer" >&2
    exit 1
fi
if ! sha256sum -c SHA256SUMS; then
    echo "install.sh: SHA256SUMS verification failed" >&2
    exit 1
fi

# --- 2. Architecture, before replacing anything --------------------------
case "$(uname -m)" in
    x86_64) ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) echo "install.sh: unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac

BIN_DIR="$HOME/.local/bin"
UNIT_DIR="$HOME/.config/systemd/user"
BIN_DEST="$BIN_DIR/quadletward"
SVC_DEST="$UNIT_DIR/quadletward.service"
TIMER_DEST="$UNIT_DIR/quadletward.timer"

mkdir -p "$BIN_DIR" "$UNIT_DIR"

# Exclusive installer lock for the whole run (fd 9 held until exit;
# nothing below runs unlocked). The lock file is deliberately left
# in place: unlinking it would race with a concurrent opener.
command -v flock >/dev/null 2>&1 || { echo "install.sh: flock not found; refusing to install without locking" >&2; exit 1; }
exec 9>>"$BIN_DIR/.quadletward-install.lock"
if ! flock -n 9; then
    echo "install.sh: another install is in progress (lock held); refusing to run concurrently" >&2
    exit 1
fi

# Staging dir lives in BIN_DIR so `mv` onto BIN_DEST is a rename on
# the same filesystem. Backup dir holds the previous files for rollback.
STAGE_DIR="$(mktemp -d "$BIN_DIR/.quadletward-stage.XXXXXX")"
BACKUP_DIR="$(mktemp -d "$BIN_DIR/.quadletward-backup.XXXXXX")"

ROLLOUT_STARTED=0
INSTALL_OK=0
PRIOR_TIMER_STATE=""
HAD_PRIOR=0
if [ -e "$BIN_DEST" ] || [ -e "$SVC_DEST" ] || [ -e "$TIMER_DEST" ]; then
    HAD_PRIOR=1
fi

restore_file() {
    # $1 = backup path, $2 = destination, $3 = mode.
    # Restore the backup, or remove the destination if there was
    # no previous file.
    if [ -f "$1" ]; then
        cp "$1" "$2.tmp-rollback" || true
        chmod "$3" "$2.tmp-rollback" 2>/dev/null || true
        mv -f "$2.tmp-rollback" "$2" || true
    else
        rm -f "$2"
    fi
}

restore_timer() {
    # Preserve the timer's prior active state: active -> start it,
    # paused/inactive on an existing install -> leave it stopped.
    if [ "$PRIOR_TIMER_STATE" = "active" ]; then
        sys start quadletward.timer 2>/dev/null || true
    elif [ "$HAD_PRIOR" = "1" ]; then
        sys stop quadletward.timer 2>/dev/null || true
    else
        # Fresh-install rollback: this run may have enabled the
        # timer; with no prior payload files it must end stopped
        # and disabled so it cannot fire against a missing binary.
        sys stop quadletward.timer 2>/dev/null || true
        sys disable quadletward.timer 2>/dev/null || true
    fi
}

rollback() {
    echo "install.sh: rolling back previous installation..." >&2
    restore_file "$BACKUP_DIR/quadletward" "$BIN_DEST" 0755
    restore_file "$BACKUP_DIR/quadletward.service" "$SVC_DEST" 0644
    restore_file "$BACKUP_DIR/quadletward.timer" "$TIMER_DEST" 0644
    sys daemon-reload 2>/dev/null || true
    restore_timer
    echo "install.sh: rollback complete" >&2
}

cleanup() {
    status=$?
    trap - EXIT INT TERM HUP
    if [ "$INSTALL_OK" != "1" ] && [ "$ROLLOUT_STARTED" = "1" ]; then
        rollback || echo "install.sh: rollback failed; inspect $BIN_DEST $SVC_DEST $TIMER_DEST manually" >&2
    fi
    rm -rf "$STAGE_DIR" "$BACKUP_DIR"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

# --- 3. Stage atomically + verify exec BEFORE replacing -------------------
# install.sh, config.json.example and SHA256SUMS are staged for
# verification only (staged copies are never executed or installed).
cp quadletward quadletward.service quadletward.timer install.sh config.json.example SHA256SUMS "$STAGE_DIR/"
chmod 0755 "$STAGE_DIR/quadletward"
chmod 0644 "$STAGE_DIR/quadletward.service" "$STAGE_DIR/quadletward.timer"

# Verify what will actually be installed, not the pre-copy originals
# (closes the check-vs-copy window on the extracted tarball dir).
if ! (cd "$STAGE_DIR" && sha256sum -c SHA256SUMS >/dev/null); then
    echo "install.sh: staged payload verification failed; refusing to replace installed binary" >&2
    exit 1
fi

if ! "$STAGE_DIR/quadletward" version >/dev/null 2>&1; then
    echo "install.sh: staged binary failed to execute (quadletward version); refusing to replace installed binary" >&2
    exit 1
fi

# --- 4. Record prior timer state, BEFORE stopping anything ----------------
PRIOR_TIMER_STATE="$(sys is-active quadletward.timer 2>/dev/null || true)"
case "$PRIOR_TIMER_STATE" in
    "") echo "install.sh: could not determine prior timer state (systemctl error); refusing to install" >&2; exit 1 ;;
    active) ;;
    *) PRIOR_TIMER_STATE="inactive" ;;
esac

# --- 5. Back up previous files, then stop + replace -----------------------
if [ -f "$BIN_DEST" ]; then cp -p "$BIN_DEST" "$BACKUP_DIR/quadletward"; fi
if [ -f "$SVC_DEST" ]; then cp -p "$SVC_DEST" "$BACKUP_DIR/quadletward.service"; fi
if [ -f "$TIMER_DEST" ]; then cp -p "$TIMER_DEST" "$BACKUP_DIR/quadletward.timer"; fi

ROLLOUT_STARTED=1

# L6: drain the timer/service around the update so a tick cannot run
# against a half-replaced binary/units.
sys stop quadletward.timer 2>/dev/null || true
sys stop quadletward.service 2>/dev/null || true
# Drain check: `stop` failures are tolerated above only for
# not-loaded units (fresh install); a still-active unit means a sync
# may be running against the binary/units about to be replaced.
for unit in quadletward.timer quadletward.service; do
    if [ "$(sys is-active "$unit" 2>/dev/null || true)" = "active" ]; then
        echo "install.sh: $unit still active after stop; refusing to replace files under a running sync" >&2
        exit 1
    fi
done

# Atomic per file: rename from the staging dir onto the destination.
mv -f "$STAGE_DIR/quadletward" "$BIN_DEST"
# Verify the installed binary runs (again, now in place).
"$BIN_DEST" version >/dev/null
mv -f "$STAGE_DIR/quadletward.service" "$SVC_DEST"
mv -f "$STAGE_DIR/quadletward.timer" "$TIMER_DEST"

sys daemon-reload

# --- 6. Restore the timer's prior active state -----------------------------
# --no-start (fresh installs only): leave the timer stopped and NOT
# enabled so the operator can configure and sync once manually first.
# Updates ignore --no-start and preserve prior active/paused state.
# One case on (NO_START, HAD_PRIOR, PRIOR_TIMER_STATE) decides the
# timer outcome; active/fresh-enabled fall through to the final echo.
case "$NO_START:$HAD_PRIOR:$PRIOR_TIMER_STATE" in
    1:0:*)
        sys stop quadletward.timer 2>/dev/null || true
        sys disable quadletward.timer 2>/dev/null || true
        # Timer must NOT be enabled: disable covers a leftover enable
        # symlink from a partially removed install (HAD_PRIOR checks
        # payload files only).
        echo "quadletward installed ($ARCH); timer left stopped (--no-start, fresh install)"
        echo "Configure the repo and root, sync, then enable the timer:"
        echo "  quadletward sync"
        echo "  systemctl --user enable --now quadletward.timer"
        INSTALL_OK=1
        exit 0
        ;;
    *:*:active)
        sys enable --now quadletward.timer
        ;;
    *:1:inactive)
        # Update of an existing install whose timer was paused: keep it paused.
        sys stop quadletward.timer 2>/dev/null || true
        echo "quadletward installed ($ARCH); timer left paused (was inactive before install)"
        INSTALL_OK=1
        exit 0
        ;;
    *)
        # Fresh install: enable the timer.
        sys enable --now quadletward.timer
        ;;
esac

INSTALL_OK=1
echo "quadletward installed ($ARCH); timer enabled"
