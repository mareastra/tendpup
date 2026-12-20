#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# tendpup install.sh — manual operator install/update.
# Verifies SHA256SUMS, installs the binary + units. By default the timer is
# left stopped and disabled on fresh installs and updates, existing config is
# never deleted, and Next steps are printed. --enable and --remove-legacy are
# opt-in. Rollback restores the prior state (undo).
# No self-update: re-running this script is the update path.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/install.sh | sh
#   ./install.sh [--enable] [--remove-legacy]   (from an extracted release directory)
#   ./install.sh --help
#   --enable         enable and start tendpup.timer after install
#   --remove-legacy  remove legacy quadletward binary/units/mirror after success
#   TENDPUP_VERSION=vYYYY.MM.DD.NN overrides the pinned default
#   release tag when bootstrapping (not a local payload install).
#
# Mode selection:
#   Local payload mode is an internal mechanism used by the bootstrap
#   re-exec and the manual verified-extracted-release flow. It is used
#   only when invoked as `install.sh` (e.g. ./install.sh or `sh install.sh`)
#   with all six release payload files beside it. If invoked as install.sh
#   with none of those files present (e.g. downloaded and run in an empty
#   directory), or invoked any other way (e.g. curl | sh), it bootstraps
#   the pinned release. A partial payload beside install.sh is refused
#   rather than bootstrapped over.
#   By default the timer is left stopped and disabled on fresh installs and
#   updates (active or paused), and Next steps are printed. --enable enables
#   and starts it; --remove-legacy opts into removing legacy quadletward files.
#   Unknown arguments are rejected before any check or install runs.
# Installer safety:
#  1. SHA256SUMS must list exactly the six payload files (no
#     omissions/extras) and verify first (integrity, not authenticity).
#  2. Architecture mapping verified before replacing anything.
#  3. Payloads are staged in a temp dir; the staged copies are
#     re-verified against the manifest and the staged binary's
#     `version` output is verified BEFORE the installed binary
#     is touched.
#  4. An exclusive flock serializes installers for the whole run
#     (a second concurrent install refuses).
#  5. The timer's prior active state is recorded before it is stopped so
#     rollback can restore it.
#  6. Previous binary+units are backed up before replacement; the
#     timer+service are stopped and verified inactive (drained)
#     before replacement; any failure after the stop point rolls
#     them back (EXIT trap) and restores the prior state (undo).
#  7. Files are installed by rename from the staging dir (atomic per
#     file on the same filesystem), never by writing in place.
set -eu

VERSION="${TENDPUP_VERSION:-v2026.12.20.03}"

# Single systemctl --user entry point (preserves argv exactly).
sys() {
    systemctl --user "$@"
}

# Bootstrap mode: run without an extracted release payload (e.g. curl | sh).
BOOT_DIR=""
BOOT_CHILD=""
bootstrap_cleanup() {
    status=$?
    trap - EXIT INT TERM HUP
    if [ -n "$BOOT_CHILD" ]; then
        kill "$BOOT_CHILD" 2>/dev/null || true
    fi
    if [ -n "$BOOT_DIR" ]; then
        rm -rf "$BOOT_DIR"
    fi
    exit "$status"
}
bootstrap_signal() {
    # $1 = conventional 128+signal exit status.
    trap - INT TERM HUP
    if [ -n "$BOOT_CHILD" ]; then
        kill "$BOOT_CHILD" 2>/dev/null || true
    fi
    exit "$1"
}
bootstrap() {
    for tool in curl tar sha256sum; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            echo "install.sh: $tool not found; cannot bootstrap release" >&2
            exit 1
        fi
    done
    case "$VERSION" in
        v[0-9][0-9][0-9][0-9].[0-9][0-9].[0-9][0-9].[0-9][0-9]) ;;
        *)
            echo "install.sh: invalid TENDPUP_VERSION: $VERSION (expected vYYYY.MM.DD.NN)" >&2
            exit 1
            ;;
    esac
    echo "install.sh: bootstrapping tendpup $VERSION (linux-$ARCH)"
    BOOT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tendpup-install.XXXXXX")"
    trap bootstrap_cleanup EXIT
    trap 'bootstrap_signal 130' INT
    trap 'bootstrap_signal 143' TERM
    trap 'bootstrap_signal 129' HUP
    base="https://github.com/mareastra/tendpup/releases/download/$VERSION"
    tarball="tendpup-$VERSION-linux-$ARCH.tar.gz"
    if ! curl -fsSL --connect-timeout 10 --max-time 120 -o "$BOOT_DIR/$tarball" "$base/$tarball"; then
        echo "install.sh: failed to download $base/$tarball" >&2
        exit 1
    fi
    if ! curl -fsSL --connect-timeout 10 --max-time 120 -o "$BOOT_DIR/SHA256SUMS" "$base/SHA256SUMS"; then
        echo "install.sh: failed to download $base/SHA256SUMS" >&2
        exit 1
    fi
    awk -v file="$tarball" '$2 == file || $2 == ("*" file) { print }' "$BOOT_DIR/SHA256SUMS" > "$BOOT_DIR/tarball.sha256"
    lines="$(wc -l < "$BOOT_DIR/tarball.sha256" | tr -d ' ')"
    if [ "$lines" != "1" ]; then
        if [ "$lines" = "0" ]; then
            echo "install.sh: SHA256SUMS missing entry for $tarball" >&2
        else
            echo "install.sh: SHA256SUMS has duplicate entries for $tarball" >&2
        fi
        exit 1
    fi
    if ! (cd "$BOOT_DIR" && sha256sum -c tarball.sha256 >/dev/null 2>&1); then
        echo "install.sh: checksum verification failed for $tarball" >&2
        exit 1
    fi
    if ! tar -xzf "$BOOT_DIR/$tarball" -C "$BOOT_DIR"; then
        echo "install.sh: failed to extract $tarball" >&2
        exit 1
    fi
    extracted="$BOOT_DIR/tendpup-$VERSION-linux-$ARCH"
    for f in config.json.example install.sh tendpup tendpup.service tendpup.timer uninstall.sh SHA256SUMS; do
        if [ ! -f "$extracted/$f" ]; then
            echo "install.sh: extracted release payload missing $f" >&2
            exit 1
        fi
    done
    # Run the child in the background so a trapped signal interrupts wait
    # and lets us kill the direct child before EXIT cleanup removes BOOT_DIR.
    # Assumes the signal is sent to this process; a grandchild can outlive
    # the killed child unless the whole process group is signalled.
    TENDPUP_BOOTSTRAPPED=1 sh "$extracted/install.sh" "$@" &
    BOOT_CHILD=$!
    if wait "$BOOT_CHILD"; then
        status=0
    else
        status=$?
    fi
    BOOT_CHILD=""
    exit "$status"
}

# Parse args BEFORE anything else (before root/checksum/install work).
usage() {
    echo "usage: ./install.sh [--enable] [--remove-legacy]"
    echo "  --enable         enable and start tendpup.timer after install"
    echo "  --remove-legacy  remove legacy quadletward binary/units/mirror after success"
}

ENABLE=0
REMOVE_LEGACY=0
for arg in "$@"; do
    case "$arg" in
        --enable) ENABLE=1 ;;
        --remove-legacy) REMOVE_LEGACY=1 ;;
        --help|-h) usage; exit 0 ;;
        *) echo "install.sh: unknown argument: $arg (note: --no-start was removed; the timer is only enabled with --enable)" >&2; usage >&2; exit 2 ;;
    esac
done
if [ "$(id -u)" = "0" ]; then
    echo "install.sh: refusing to run as root" >&2
    exit 1
fi

# --- Architecture, shared by bootstrap and local install ------------------
case "$(uname -m)" in
    x86_64) ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) echo "install.sh: unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac

# Local mode iff invoked as install.sh and sits beside the full payload.
# Six payload files besides the script itself; none -> bootstrap, some -> fail.
DIR="$(cd "$(dirname "$0")" && pwd)"
LOCAL_PAYLOAD=0
if [ "${0##*/}" = "install.sh" ]; then
    payload_count=0
    for f in tendpup tendpup.service tendpup.timer uninstall.sh config.json.example SHA256SUMS; do
        if [ -f "$DIR/$f" ]; then
            payload_count=$((payload_count+1))
        fi
    done
    if [ "$payload_count" = "6" ]; then
        LOCAL_PAYLOAD=1
    elif [ "$payload_count" != "0" ]; then
        echo "install.sh: partial payload in $DIR (found $payload_count of 6 payload files); refusing to bootstrap over it" >&2
        exit 1
    fi
fi

if [ "$LOCAL_PAYLOAD" != "1" ]; then
    if [ "${TENDPUP_BOOTSTRAPPED:-0}" = "1" ]; then
        echo "install.sh: extracted release payload missing" >&2
        exit 1
    fi
    bootstrap "$@"
fi

cd "$DIR"

# --- 1. SHA256SUMS first -------------------------------------------------
if [ ! -f SHA256SUMS ]; then
    echo "install.sh: SHA256SUMS missing; refusing to install unverified binary" >&2
    exit 1
fi
# Exact manifest: `sha256sum -c` alone would accept a manifest that
# omits or adds payload files (e.g. an unverified tendpup.timer).
# Require exactly the six bare filenames staged below.
if [ "$(awk '{print $2}' SHA256SUMS | sort | tr '\n' ' ')" != "config.json.example install.sh tendpup tendpup.service tendpup.timer uninstall.sh " ]; then
    echo "install.sh: SHA256SUMS must list exactly: config.json.example install.sh tendpup tendpup.service tendpup.timer uninstall.sh" >&2
    exit 1
fi
if ! sha256sum -c SHA256SUMS; then
    echo "install.sh: SHA256SUMS verification failed" >&2
    exit 1
fi

BIN_DIR="$HOME/.local/bin"
UNIT_DIR="$HOME/.config/systemd/user"
BIN_DEST="$BIN_DIR/tendpup"
SVC_DEST="$UNIT_DIR/tendpup.service"
TIMER_DEST="$UNIT_DIR/tendpup.timer"

mkdir -p "$BIN_DIR" "$UNIT_DIR"

# Exclusive installer lock for the whole run (fd 9 held until exit;
# nothing below runs unlocked). The lock file is deliberately left
# in place: unlinking it would race with a concurrent opener.
command -v flock >/dev/null 2>&1 || { echo "install.sh: flock not found; refusing to install without locking" >&2; exit 1; }
exec 9>>"$BIN_DIR/.tendpup-install.lock"
if ! flock -n 9; then
    echo "install.sh: another install is in progress (lock held); refusing to run concurrently" >&2
    exit 1
fi

# Staging dir lives in BIN_DIR so `mv` onto BIN_DEST is a rename on
# the same filesystem. Backup dir holds the previous files for rollback.
STAGE_DIR="$(mktemp -d "$BIN_DIR/.tendpup-stage.XXXXXX")"
BACKUP_DIR="$(mktemp -d "$BIN_DIR/.tendpup-backup.XXXXXX")"

ROLLOUT_STARTED=0
INSTALL_OK=0
PRIOR_TIMER_STATE=""
HAD_PRIOR=0
if [ -e "$BIN_DEST" ] || [ -e "$SVC_DEST" ] || [ -e "$TIMER_DEST" ]; then
    HAD_PRIOR=1
fi
# Legacy quadletward installation detection. Legacy presence is NOT a
# tendpup prior install: a fresh tendpup install still leaves its timer
# stopped and disabled. Legacy config/state directories are never touched.
LEGACY_BIN="$BIN_DIR/quadletward"
LEGACY_SVC="$UNIT_DIR/quadletward.service"
LEGACY_TIMER="$UNIT_DIR/quadletward.timer"
LEGACY_MIRROR="$HOME/.config/containers/systemd/quadletward"
LEGACY_PRESENT=0
if [ -e "$LEGACY_BIN" ] || [ -e "$LEGACY_SVC" ] || [ -e "$LEGACY_TIMER" ] || [ -e "$LEGACY_MIRROR" ]; then
    LEGACY_PRESENT=1
fi
LEGACY_TIMER_STATE=""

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
    # Fresh-install rollback (HAD_PRIOR=0) always ends stopped and disabled,
    # even if a stale timer was active before this run. Existing installs
    # preserve the timer's prior active state: active -> start it,
    # paused/inactive -> leave it stopped.
    if [ "$HAD_PRIOR" = "0" ]; then
        # With no prior payload files the timer must end stopped and disabled
        # so a stale enable cannot fire against a missing binary.
        sys stop tendpup.timer 2>/dev/null || true
        sys disable tendpup.timer 2>/dev/null || true
    elif [ "$PRIOR_TIMER_STATE" = "active" ]; then
        sys start tendpup.timer 2>/dev/null || true
    else
        sys stop tendpup.timer 2>/dev/null || true
    fi
    # Rollback leaves legacy files untouched; restore its timer only if it
    # was active before the drain and legacy removal was requested.
    if [ "$LEGACY_PRESENT" = "1" ] && [ "$REMOVE_LEGACY" = "1" ] && [ "$LEGACY_TIMER_STATE" = "active" ]; then
        sys start quadletward.timer 2>/dev/null || true
    fi
}

rollback() {
    echo "install.sh: rolling back previous installation..." >&2
    restore_file "$BACKUP_DIR/tendpup" "$BIN_DEST" 0755
    restore_file "$BACKUP_DIR/tendpup.service" "$SVC_DEST" 0644
    restore_file "$BACKUP_DIR/tendpup.timer" "$TIMER_DEST" 0644
    sys daemon-reload 2>/dev/null || true
    restore_timer
    echo "install.sh: rollback complete" >&2
}

legacy_cleanup() {
    # Best-effort cleanup after a successful tendpup install. Failures warn
    # and never roll back tendpup. Legacy config/state directories stay.
    if [ "$LEGACY_PRESENT" != "1" ]; then
        return 0
    fi
    LEGACY_WARN=0
    if ! sys stop quadletward.timer 2>/dev/null; then
        echo "install.sh: warning: failed to stop legacy quadletward.timer" >&2
        LEGACY_WARN=1
    fi
    if ! sys stop quadletward.service 2>/dev/null; then
        echo "install.sh: warning: failed to stop legacy quadletward.service" >&2
        LEGACY_WARN=1
    fi
    if ! sys disable quadletward.timer 2>/dev/null; then
        echo "install.sh: warning: failed to disable legacy quadletward.timer" >&2
        LEGACY_WARN=1
    fi
    if ! sys disable quadletward.service 2>/dev/null; then
        echo "install.sh: warning: failed to disable legacy quadletward.service" >&2
        LEGACY_WARN=1
    fi
    if ! rm -f "$LEGACY_SVC" "$LEGACY_TIMER" 2>/dev/null; then
        echo "install.sh: warning: failed to remove legacy quadletward unit files" >&2
        LEGACY_WARN=1
    fi
    if ! sys daemon-reload 2>/dev/null; then
        echo "install.sh: warning: failed to daemon-reload after legacy cleanup" >&2
        LEGACY_WARN=1
    fi
    if ! rm -f "$LEGACY_BIN" 2>/dev/null; then
        echo "install.sh: warning: failed to remove legacy quadletward binary" >&2
        LEGACY_WARN=1
    fi
    if ! rm -rf "$LEGACY_MIRROR" 2>/dev/null; then
        echo "install.sh: warning: failed to remove legacy quadletward mirror" >&2
        LEGACY_WARN=1
    fi
    if [ "$LEGACY_WARN" = "0" ]; then
        echo "install.sh: legacy quadletward installation removed (config and state preserved)"
    else
        echo "install.sh: legacy quadletward cleanup incomplete (warnings above); leftover files can be removed with deploy/uninstall.sh" >&2
    fi
}

cleanup() {
    status=$?
    trap - EXIT INT TERM HUP
    if [ "$INSTALL_OK" != "1" ] && [ "$ROLLOUT_STARTED" = "1" ]; then
        rollback || echo "install.sh: rollback failed; inspect $BIN_DEST $SVC_DEST $TIMER_DEST manually" >&2
    fi
    if [ "$INSTALL_OK" = "1" ] && [ "$REMOVE_LEGACY" = "1" ]; then
        legacy_cleanup
    fi
    rm -rf "$STAGE_DIR" "$BACKUP_DIR"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

# --- 3. Stage atomically + verify exec BEFORE replacing -------------------
# install.sh, config.json.example and SHA256SUMS are staged for
# verification only (staged copies are never executed or installed).
cp tendpup tendpup.service tendpup.timer install.sh uninstall.sh config.json.example SHA256SUMS "$STAGE_DIR/"
chmod 0755 "$STAGE_DIR/tendpup"
chmod 0644 "$STAGE_DIR/tendpup.service" "$STAGE_DIR/tendpup.timer"

# Verify what will actually be installed, not the pre-copy originals
# (closes the check-vs-copy window on the extracted tarball dir).
if ! (cd "$STAGE_DIR" && sha256sum -c SHA256SUMS >/dev/null); then
    echo "install.sh: staged payload verification failed; refusing to replace installed binary" >&2
    exit 1
fi

if ! "$STAGE_DIR/tendpup" version >/dev/null 2>&1; then
    echo "install.sh: staged binary failed to execute (tendpup version); refusing to replace installed binary" >&2
    exit 1
fi

# --- 4. Record prior timer state, BEFORE stopping anything ----------------
PRIOR_TIMER_STATE="$(sys is-active tendpup.timer 2>/dev/null || true)"
case "$PRIOR_TIMER_STATE" in
    "") echo "install.sh: could not determine prior timer state (systemctl error); refusing to install" >&2; exit 1 ;;
    active) ;;
    *) PRIOR_TIMER_STATE="inactive" ;;
esac
LEGACY_TIMER_STATE=""
if [ "$LEGACY_PRESENT" = "1" ] && [ "$REMOVE_LEGACY" = "1" ]; then
    LEGACY_TIMER_STATE="$(sys is-active quadletward.timer 2>/dev/null || true)"
    case "$LEGACY_TIMER_STATE" in
        active) ;;
        *) LEGACY_TIMER_STATE="inactive" ;;
    esac
fi

# --- 5. Back up previous files, then stop + replace -----------------------
if [ -f "$BIN_DEST" ]; then cp -p "$BIN_DEST" "$BACKUP_DIR/tendpup"; fi
if [ -f "$SVC_DEST" ]; then cp -p "$SVC_DEST" "$BACKUP_DIR/tendpup.service"; fi
if [ -f "$TIMER_DEST" ]; then cp -p "$TIMER_DEST" "$BACKUP_DIR/tendpup.timer"; fi

ROLLOUT_STARTED=1

# L6: drain the timer/service around the update so a tick cannot run
# against a half-replaced binary/units.
sys stop tendpup.timer 2>/dev/null || true
sys stop tendpup.service 2>/dev/null || true
if [ "$LEGACY_PRESENT" = "1" ] && [ "$REMOVE_LEGACY" = "1" ]; then
    sys stop quadletward.timer 2>/dev/null || true
    sys stop quadletward.service 2>/dev/null || true
fi
# Drain check: `stop` failures are tolerated above only for
# not-loaded units (fresh install); a still-active unit means a sync
# may be running against the binary/units about to be replaced.
for unit in tendpup.timer tendpup.service; do
    if [ "$(sys is-active "$unit" 2>/dev/null || true)" = "active" ]; then
        echo "install.sh: $unit still active after stop; refusing to replace files under a running sync" >&2
        exit 1
    fi
done
if [ "$LEGACY_PRESENT" = "1" ] && [ "$REMOVE_LEGACY" = "1" ]; then
    for unit in quadletward.timer quadletward.service; do
        if [ "$(sys is-active "$unit" 2>/dev/null || true)" = "active" ]; then
            echo "install.sh: $unit still active after stop; refusing to replace files under a running sync" >&2
            exit 1
        fi
    done
fi

# Atomic per file: rename from the staging dir onto the destination.
mv -f "$STAGE_DIR/tendpup" "$BIN_DEST"
# Verify the installed binary runs (again, now in place).
"$BIN_DEST" version >/dev/null
mv -f "$STAGE_DIR/tendpup.service" "$SVC_DEST"
mv -f "$STAGE_DIR/tendpup.timer" "$TIMER_DEST"

sys daemon-reload

# --- 6. Timer outcome + next steps -----------------------------------------
# Default leaves the timer stopped and disabled for every prior state (fresh,
# active, paused). Only --enable starts and enables it. Fresh installs still
# need config + a first manual sync before enabling.
if [ "$ENABLE" = "1" ]; then
    sys enable --now tendpup.timer
    echo "tendpup installed ($ARCH); timer enabled (--enable)"
    if [ "$HAD_PRIOR" = "0" ]; then
        echo "Next steps:"
        echo "  Configure ~/.config/tendpup/config.json (see config.json.example)"
        echo "  Run: tendpup sync"
    fi
else
    sys stop tendpup.timer 2>/dev/null || true
    sys disable tendpup.timer 2>/dev/null || true
    case "$HAD_PRIOR:$PRIOR_TIMER_STATE" in
        0:*)
            echo "tendpup installed ($ARCH); timer left stopped and disabled (fresh install)"
            echo "Next steps:"
            echo "  Configure ~/.config/tendpup/config.json (see config.json.example)"
            echo "  Run: tendpup sync"
            echo "  Enable the timer: systemctl --user enable --now tendpup.timer"
            ;;
        1:active)
            echo "tendpup installed ($ARCH); timer stopped and disabled (was active before install)"
            echo "Next steps:"
            echo "  Re-enable the timer: systemctl --user enable --now tendpup.timer"
            ;;
        1:inactive)
            echo "tendpup installed ($ARCH); timer stopped and disabled (was paused before install)"
            echo "Next steps (optional; timer was paused):"
            echo "  systemctl --user enable --now tendpup.timer"
            ;;
        *)
            echo "tendpup installed ($ARCH); timer stopped and disabled (prior state $PRIOR_TIMER_STATE)"
            echo "Next steps:"
            echo "  Enable the timer: systemctl --user enable --now tendpup.timer"
            ;;
    esac
fi

if [ "$LEGACY_PRESENT" = "1" ] && [ "$REMOVE_LEGACY" != "1" ]; then
    echo "Legacy quadletward installation detected and left untouched."
    echo "Next steps (optional, to remove legacy quadletward files):"
    echo "  systemctl --user disable --now quadletward.timer"
    echo "  rm -f $BIN_DIR/quadletward $UNIT_DIR/quadletward.service $UNIT_DIR/quadletward.timer"
    echo "  rm -rf $LEGACY_MIRROR"
    echo "  systemctl --user daemon-reload"
    if [ -e "$HOME/.config/quadletward" ]; then
        echo "  $HOME/.config/quadletward (untouched)"
    fi
    if [ -e "$HOME/.local/state/quadletward" ]; then
        echo "  $HOME/.local/state/quadletward (untouched)"
    fi
fi

INSTALL_OK=1
# Intentional tautology: explicit success exit works around ShellCheck SC2329.
if [ "$INSTALL_OK" = "1" ]; then
    exit 0
fi
