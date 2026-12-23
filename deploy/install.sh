#!/bin/sh
# SPDX-License-Identifier: MPL-2.0
# tendpup install.sh — manual operator install/update.
# Verifies SHA256SUMS, installs the binary + units. Fresh installs leave the
# timer untouched and print Next steps. Updates drain the timer/service,
# replace files, reload systemd, and restart the timer only if it was active
# before (a paused timer stays stopped); enablement is never changed. Existing
# config is never deleted. Rollback restores the prior state (undo).
# No self-update: re-running this script is the update path.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/mareastra/tendpup/main/deploy/install.sh | sh
#   ./install.sh   (from an extracted release directory)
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
#   Fresh installs leave the timer untouched and print Next steps; updates
#   restore the timer's prior running state (active restarts, paused stays
#   stopped) and never change enablement.
#   Any argument is rejected before any check or install runs.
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
#  5. On updates (existing binary present), the timer's prior active state
#     is recorded before it is stopped so rollback and post-reload restart can
#     restore it. Fresh installs never stop or query the timer.
#  6. Previous binary+units are backed up before replacement. On updates the
#     timer+service are stopped and verified inactive (drained) before
#     replacement; fresh installs only run daemon-reload. Any failure after
#     the stop point rolls back (EXIT trap) and restores the prior state
#     (undo).
#  7. Files are installed by rename from the staging dir (atomic per
#     file on the same filesystem), never by writing in place.
set -eu

VERSION="${TENDPUP_VERSION:-v2026.12.23.01}"
PAYLOAD_FILES="config.json.example install.sh tendpup tendpup.service tendpup.timer uninstall.sh"

# Single systemctl --user entry point (preserves argv exactly).
sys() {
    systemctl --user "$@"
}

# Bootstrap mode: run without an extracted release payload (e.g. curl | sh).
BOOT_DIR=""
bootstrap_cleanup() {
    status=$?
    trap - EXIT
    if [ -n "$BOOT_DIR" ]; then
        rm -rf "$BOOT_DIR"
    fi
    exit "$status"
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
    for f in $PAYLOAD_FILES SHA256SUMS; do
        if [ ! -f "$extracted/$f" ]; then
            echo "install.sh: extracted release payload missing $f" >&2
            exit 1
        fi
    done
    # The outer shell exits after the re-exec below without reading the rest
    # of a piped script; drain stdin until the producer closes it (curl/wget
    # close stdin after the body) so it does not hit EPIPE / "Failed writing
    # body" after a successful install.
    if [ -p /dev/stdin ]; then
        cat >/dev/null 2>&1 || true
    fi
    if TENDPUP_BOOTSTRAPPED=1 sh "$extracted/install.sh" </dev/null; then
        status=0
    else
        status=$?
    fi
    exit "$status"
}

# Reject any argument BEFORE root/checksum/install work.
usage() {
    echo "usage: ./install.sh"
}

if [ "$#" -ne 0 ]; then
    usage >&2
    exit 2
fi
if [ "$(id -u)" = "0" ]; then
    echo "install.sh: refusing to run as root" >&2
    exit 1
fi

if [ -z "${HOME:-}" ]; then
    echo "install.sh: HOME is not set" >&2
    exit 1
fi
case "$HOME" in
    /*) ;;
    *) echo "install.sh: HOME must be an absolute path: $HOME" >&2; exit 1 ;;
esac
if [ "$HOME" = "/" ]; then
    echo "install.sh: refusing to use HOME=/" >&2
    exit 1
fi

# --- Architecture, shared by bootstrap and local install ------------------
OS="$(uname -s)"
if [ "$OS" != "Linux" ]; then
    echo "install.sh: unsupported operating system $OS (Linux required)" >&2
    exit 1
fi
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
    for f in $PAYLOAD_FILES SHA256SUMS; do
        if [ "$f" = "install.sh" ]; then
            continue
        fi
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
    bootstrap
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
expected_manifest="$(for f in $PAYLOAD_FILES; do printf '%s\n' "$f"; done | sort | tr '\n' ' ')"
if [ "$(awk '{print $2}' SHA256SUMS | sort | tr '\n' ' ')" != "$expected_manifest" ]; then
    echo "install.sh: SHA256SUMS must list exactly: $PAYLOAD_FILES" >&2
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
EXISTING_INSTALL=0
if [ -f "$BIN_DEST" ]; then
    EXISTING_INSTALL=1
fi

restore_file() {
    # $1 = backup path, $2 = destination, $3 = mode.
    # Restore the backup, or remove the destination if there was
    # no previous file.
    if [ -f "$1" ]; then
        if cp "$1" "$2.tmp-rollback"; then
            chmod "$3" "$2.tmp-rollback" 2>/dev/null || true
            mv -f "$2.tmp-rollback" "$2" || true
        else
            rm -f "$2.tmp-rollback"
            echo "install.sh: warning: could not restore $2 from $1; preserving existing file" >&2
        fi
    else
        rm -f "$2"
    fi
}

restore_timer() {
    # Fresh-install rollback (EXISTING_INSTALL=0): the success path never
    # touched the timer, so rollback does not either (no stop/disable/start).
    # Existing installs preserve the timer's prior active state: active ->
    # start it, paused/inactive -> leave it stopped. Enablement is never
    # changed.
    if [ "$EXISTING_INSTALL" = "0" ]; then
        return 0
    elif [ "$PRIOR_TIMER_STATE" = "active" ]; then
        sys start tendpup.timer 2>/dev/null || true
    else
        sys stop tendpup.timer 2>/dev/null || true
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
for f in $PAYLOAD_FILES; do
    cp "$f" "$STAGE_DIR/"
done
cp SHA256SUMS "$STAGE_DIR/"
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
if [ "$EXISTING_INSTALL" = "1" ]; then
    PRIOR_TIMER_STATE="$(sys is-active tendpup.timer 2>/dev/null || true)"
    case "$PRIOR_TIMER_STATE" in
        "") echo "install.sh: could not determine prior timer state (systemctl error); refusing to install" >&2; exit 1 ;;
        active|activating|reloading|deactivating) PRIOR_TIMER_STATE="active" ;;
        inactive|failed|unknown) PRIOR_TIMER_STATE="inactive" ;;
        *) echo "install.sh: unexpected prior timer state: $PRIOR_TIMER_STATE; refusing to install" >&2; exit 1 ;;
    esac
fi

# --- 5. Back up previous files, then stop + replace -----------------------
if [ -f "$BIN_DEST" ]; then cp -p "$BIN_DEST" "$BACKUP_DIR/tendpup"; fi
if [ -f "$SVC_DEST" ]; then cp -p "$SVC_DEST" "$BACKUP_DIR/tendpup.service"; fi
if [ -f "$TIMER_DEST" ]; then cp -p "$TIMER_DEST" "$BACKUP_DIR/tendpup.timer"; fi

ROLLOUT_STARTED=1

# L6: on updates, drain the timer/service around the update so a tick
# cannot run against a half-replaced binary/units. Fresh installs never
# stop the timer.
if [ "$EXISTING_INSTALL" = "1" ]; then
    for unit in tendpup.timer tendpup.service; do
        if sys stop "$unit" >/dev/null 2>"$STAGE_DIR/stop-${unit}.err"; then
            : > "$STAGE_DIR/stop-${unit}.ok"
        fi
    done
    # Drain check: a stop failure is tolerated only when the unit is already
    # safely stopped (inactive|failed|unknown). Running states, empty or
    # unexpected states mean a sync may be running against files about to be
    # replaced, so refuse with the observed state and stop stderr.
    for unit in tendpup.timer tendpup.service; do
        state="$(sys is-active "$unit" 2>/dev/null || true)"
        case "$state" in
            inactive|failed|unknown) ;;
            *)
                stop_err="$(cat "$STAGE_DIR/stop-${unit}.err" 2>/dev/null || true)"
                if [ ! -f "$STAGE_DIR/stop-${unit}.ok" ]; then
                    echo "install.sh: $unit still ${state:-empty} after stop (stop failed: ${stop_err:-no stderr}); refusing to replace files under a running sync" >&2
                else
                    echo "install.sh: $unit still ${state:-empty} after stop; refusing to replace files under a running sync" >&2
                fi
                exit 1
                ;;
        esac
    done
fi

# Atomic per file: rename from the staging dir onto the destination.
mv -f "$STAGE_DIR/tendpup" "$BIN_DEST"
# Verify the installed binary runs (again, now in place).
"$BIN_DEST" version >/dev/null
mv -f "$STAGE_DIR/tendpup.service" "$SVC_DEST"
mv -f "$STAGE_DIR/tendpup.timer" "$TIMER_DEST"

sys daemon-reload
if [ "$EXISTING_INSTALL" = "1" ] && [ "$PRIOR_TIMER_STATE" = "active" ]; then
    sys start tendpup.timer
fi

# --- 6. Timer outcome + next steps -----------------------------------------
# Fresh installs leave the timer untouched and print Next steps. Updates
# restore the timer's prior running state without changing enablement.
case "$EXISTING_INSTALL:$PRIOR_TIMER_STATE" in
    0:*)
        echo "tendpup installed ($ARCH); timer left unchanged (fresh install)"
        echo "Next steps:"
        echo "  Configure ~/.config/tendpup/config.json (see config.json.example)"
        echo "  Run: tendpup sync"
        echo "  Enable the timer: systemctl --user enable --now tendpup.timer"
        ;;
    1:active)
        echo "tendpup installed ($ARCH); timer restarted (was active before install)"
        ;;
    1:inactive)
        echo "tendpup installed ($ARCH); timer left stopped (was paused before install)"
        ;;
    *)
        echo "tendpup installed ($ARCH); timer left unchanged (prior state $PRIOR_TIMER_STATE)"
        ;;
esac
INSTALL_OK=1
# Intentional tautology: explicit success exit works around ShellCheck SC2329.
if [ "$INSTALL_OK" = "1" ]; then
    exit 0
fi
