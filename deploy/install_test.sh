#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
# install_test.sh — shell test harness for deploy/install.sh.
#
# Uses a fake HOME, a fake `systemctl` and `uname` on PATH, and a fake
# `quadletward` binary, so no real systemd/user manager is touched.
# Cases from the SCENARIOS table below (id, banner, scenario function):
#   A. Fresh install, timer previously inactive  -> binary+units installed, timer enabled --now.
#   B. Update, timer previously active           -> timer restored active (enable --now).
#   C. Update, timer previously paused/inactive  -> timer left paused (no enable --now).
#   D. Post-stop failure (daemon-reload fails)   -> previous binary+units restored, timer prior state restored.
#   E. Staged binary fails `version`             -> nothing replaced, timer never stopped.
#   F. Unsupported arch / SHA mismatch           -> nothing replaced, timer never stopped.
#   G. Fresh install with --no-start             -> binary+units installed + daemon-reload, timer stopped
#      and NOT enabled (no enable --now), enable instructions printed.
#   H. Update with --no-start                    -> flag ignored, prior timer state preserved.
#   I. Installer lock held by another process    -> refuse, nothing replaced, timer never stopped.
#   J. quadletward.service will not stop (active)   -> drain check refuses to replace files.
#   K. SHA256SUMS omits a payload                -> exact-manifest check refuses, nothing replaced.
#   D3. Fresh-install post-stop failure          -> new files removed, timer stopped+disabled.
# Exit non-zero on the first failed assertion. One temp root holds a
# per-scenario subdir; an EXIT trap removes it (set
# QUADLETWARD_INSTALL_TEST_KEEP=1 to preserve it for inspection).
set -u

ROOT="$(cd "$(dirname "$0")" && pwd)"
PASS=0
BASE_PATH="$PATH"
TEMP_ROOT="$(mktemp -d)"
trap 'if [ "${QUADLETWARD_INSTALL_TEST_KEEP:-0}" = "1" ]; then echo "kept $TEMP_ROOT" >&2; else rm -rf "$TEMP_ROOT"; fi' EXIT
SCN=0

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

setup() {
    # $1 = initial timer state; sets WORK, HOME_DIR, BIN_DIR, UNIT_DIR, FAKEBIN, LOG
    SCN=$((SCN+1))
    WORK="$TEMP_ROOT/scenario-$SCN"
    HOME_DIR="$WORK/home"
    BIN_DIR="$HOME_DIR/.local/bin"
    UNIT_DIR="$HOME_DIR/.config/systemd/user"
    FAKEBIN="$WORK/fakebin"
    LOG="$WORK/systemctl.log"
    mkdir -p "$BIN_DIR" "$UNIT_DIR" "$FAKEBIN" "$WORK/pkg"
    : > "$LOG"
    echo "${1:-inactive}" > "$WORK/timer-state"
    echo inactive > "$WORK/service-state"

    # Fake systemctl: logs argv; is-active reads $WORK/timer-state
    # (or $WORK/service-state for quadletward.service); daemon-reload
    # honours FAKE_RELOAD_EXIT; start/stop/enable update the relevant
    # state file. FAKE_SERVICE_STUCK=1 leaves quadletward.service
    # active across `stop` (drain-failure scenario J).
    cat > "$FAKEBIN/systemctl" <<'EOS'
#!/bin/bash
echo "systemctl $*" >> "$LOG"
case "$*" in
    *"is-active"*)
        case "$*" in
            *quadletward.service*) STATE="$(cat "$WORK/service-state")";;
            *) STATE="$(cat "$WORK/timer-state")";;
        esac
        echo "$STATE"; [ "$STATE" = "active" ];;
    *"daemon-reload"*) exit ${FAKE_RELOAD_EXIT:-0};;
    *"enable --now"*) echo active > "$WORK/timer-state";;
    *" start "*)
        case "$*" in
            *quadletward.service*) echo active > "$WORK/service-state";;
            *) echo active > "$WORK/timer-state";;
        esac;;
    *" stop "*)
        case "$*" in
            *quadletward.service*)
                [ "${FAKE_SERVICE_STUCK:-0}" = "1" ] || echo inactive > "$WORK/service-state";;
            *) echo inactive > "$WORK/timer-state";;
        esac;;
esac
exit 0
EOS
    chmod +x "$FAKEBIN/systemctl"

    # Fake uname: honours FAKE_UNAME_M.
    cat > "$FAKEBIN/uname" <<'EOS'
#!/bin/bash
if [ "${1:-}" = "-m" ]; then echo "${FAKE_UNAME_M:-x86_64}"; else echo "fake-uname $*"; fi
EOS
    chmod +x "$FAKEBIN/uname"

    # Package dir mimicking the release tarball contents. The checksum
    # fixture mirrors `make release`: all five payload files are summed.
    cp "$ROOT/install.sh" "$WORK/pkg/install.sh"
    cp "$ROOT/systemd/quadletward.service" "$WORK/pkg/quadletward.service"
    cp "$ROOT/systemd/quadletward.timer" "$WORK/pkg/quadletward.timer"
    cp "$ROOT/config.json.example" "$WORK/pkg/config.json.example"
    make_binary "$WORK/pkg/quadletward" "new"
    (cd "$WORK/pkg" && sha256sum quadletward quadletward.service quadletward.timer install.sh config.json.example > SHA256SUMS)

    # Reset fake PATH from the saved base (never accumulate prepends).
    export HOME="$HOME_DIR" PATH="$FAKEBIN:$BASE_PATH" WORK LOG
    export FAKE_RELOAD_EXIT=0 FAKE_UNAME_M=x86_64
}

make_binary() {
    # $1 = path, $2 = version label (good) — separate helper for "bad".
    cat > "$1" <<EOS
#!/bin/bash
if [ "\${1:-}" = "version" ]; then echo "quadletward $2"; exit 0; fi
exit 0
EOS
    chmod +x "$1"
}

make_bad_binary() {
    cat > "$1" <<'EOS'
#!/bin/bash
echo "boom" >&2
exit 1
EOS
    chmod +x "$1"
}

run_install() {
    (cd "$WORK/pkg" && ./install.sh "$@")
}

# Single grep assertion; assert_contains and assert_content alias it.
_assert_in_file() {
    grep -q "$2" "$1" || fail "$3 (missing '$2' in $1: $(cat "$1"))"
}
assert_contains() { _assert_in_file "$@"; }
assert_content() { _assert_in_file "$@"; }
assert_not_contains() {
    if grep -q "$2" "$1"; then fail "$3 (unexpected '$2' in $1: $(cat "$1"))"; fi
}

preinstall_old() {
    make_binary "$BIN_DIR/quadletward" "old"
    echo "# old service" > "$UNIT_DIR/quadletward.service"
    echo "# old timer" > "$UNIT_DIR/quadletward.timer"
}

scenario_A() {
    setup inactive
    run_install || fail "A: fresh install exit != 0"
    assert_content "$BIN_DIR/quadletward" "quadletward new" "A: new binary installed"
    assert_content "$UNIT_DIR/quadletward.service" "quadletward" "A: service installed"
    assert_contains "$LOG" "enable --now quadletward.timer" "A: timer enabled"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "A: timer should be active"
    PASS=$((PASS+1))
}

scenario_B() {
    setup active
    preinstall_old
    run_install || fail "B: update exit != 0"
    assert_content "$BIN_DIR/quadletward" "quadletward new" "B: new binary installed"
    assert_contains "$LOG" "enable --now quadletward.timer" "B: timer re-enabled"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "B: timer should be active"
    PASS=$((PASS+1))
}

scenario_C() {
    setup inactive
    preinstall_old
    run_install || fail "C: update exit != 0"
    assert_content "$BIN_DIR/quadletward" "quadletward new" "C: new binary installed"
    assert_not_contains "$LOG" "enable --now quadletward.timer" "C: timer must not be enabled"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "C: timer should stay inactive"
    PASS=$((PASS+1))
}

scenario_D() {
    setup active
    preinstall_old
    FAKE_RELOAD_EXIT=1 run_install && fail "D: install should fail when daemon-reload fails"
    assert_content "$BIN_DIR/quadletward" "quadletward old" "D: old binary restored"
    assert_content "$UNIT_DIR/quadletward.service" "old service" "D: old service restored"
    assert_content "$UNIT_DIR/quadletward.timer" "old timer" "D: old timer restored"
    assert_contains "$LOG" "start quadletward.timer" "D: timer restored to active"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "D: timer should be active after rollback"
    PASS=$((PASS+1))
}

scenario_D2() {
    setup inactive
    preinstall_old
    FAKE_RELOAD_EXIT=1 run_install && fail "D2: install should fail"
    assert_content "$BIN_DIR/quadletward" "quadletward old" "D2: old binary restored"
    assert_not_contains "$LOG" "enable --now quadletward.timer" "D2: timer must not be enabled on rollback"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "D2: timer should stay inactive after rollback"
    PASS=$((PASS+1))
}

scenario_D3() {
    setup inactive
    FAKE_RELOAD_EXIT=1 run_install && fail "D3: fresh install should fail when daemon-reload fails"
    [ ! -e "$BIN_DIR/quadletward" ] || fail "D3: new binary must be removed on fresh rollback"
    [ ! -e "$UNIT_DIR/quadletward.service" ] || fail "D3: new service must be removed on fresh rollback"
    [ ! -e "$UNIT_DIR/quadletward.timer" ] || fail "D3: new timer must be removed on fresh rollback"
    assert_contains "$LOG" "disable quadletward.timer" "D3: timer must be disabled on fresh rollback"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "D3: timer should stay inactive after rollback"
    PASS=$((PASS+1))
}

scenario_E() {
    setup active
    preinstall_old
    make_bad_binary "$WORK/pkg/quadletward"
    (cd "$WORK/pkg" && sha256sum quadletward quadletward.service quadletward.timer install.sh config.json.example > SHA256SUMS)
    run_install && fail "E: install should fail for non-executable binary"
    assert_content "$BIN_DIR/quadletward" "quadletward old" "E: old binary preserved"
    assert_not_contains "$LOG" "stop quadletward.timer" "E: timer must never be stopped"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "E: timer state untouched"
    PASS=$((PASS+1))
}

scenario_F1() {
    setup active
    preinstall_old
    FAKE_UNAME_M=riscv64 run_install && fail "F1: install should fail for unsupported arch"
    assert_content "$BIN_DIR/quadletward" "quadletward old" "F1: old binary preserved"
    assert_not_contains "$LOG" "stop quadletward.timer" "F1: timer must never be stopped"
    PASS=$((PASS+1))
}

scenario_F2() {
    setup active
    preinstall_old
    echo "tamper" >> "$WORK/pkg/quadletward"
    run_install && fail "F2: install should fail on SHA mismatch"
    assert_content "$BIN_DIR/quadletward" "quadletward old" "F2: old binary preserved"
    assert_not_contains "$LOG" "stop quadletward.timer" "F2: timer must never be stopped"
    PASS=$((PASS+1))
}

scenario_G() {
    setup inactive
    OUT="$(run_install --no-start 2>&1)" || fail "G: fresh --no-start install exit != 0"
    assert_content "$BIN_DIR/quadletward" "quadletward new" "G: new binary installed"
    assert_content "$UNIT_DIR/quadletward.service" "quadletward" "G: service installed"
    assert_contains "$LOG" "daemon-reload" "G: daemon-reload ran"
    assert_not_contains "$LOG" "enable --now quadletward.timer" "G: timer must not be enabled with --no-start"
    assert_not_contains "$LOG" "systemctl enable" "G: timer must not be enabled with --no-start"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "G: timer should stay inactive"
    printf '%s' "$OUT" | grep -q "enable --now quadletward.timer" || fail "G: enable instructions missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_H() {
    setup active
    preinstall_old
    run_install --no-start || fail "H: update --no-start exit != 0"
    assert_content "$BIN_DIR/quadletward" "quadletward new" "H: new binary installed"
    assert_contains "$LOG" "enable --now quadletward.timer" "H: update ignores --no-start, timer re-enabled"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "H: timer should be active"
    PASS=$((PASS+1))
}

scenario_I() {
    setup active
    preinstall_old
    # Hold the installer lock in the background (ready-file handshake
    # keeps this deterministic); a concurrent install must refuse.
    ( flock -n 9 || exit 99; : > "$WORK/lock-held"; sleep 5 ) 9>"$BIN_DIR/.quadletward-install.lock" &
    HOLDER=$!
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        [ -e "$WORK/lock-held" ] && break
        sleep 0.1
    done
    [ -e "$WORK/lock-held" ] || fail "I: could not pre-hold installer lock"
    run_install && fail "I: install should fail while installer lock is held"
    kill "$HOLDER" 2>/dev/null || true
    wait "$HOLDER" 2>/dev/null || true
    assert_content "$BIN_DIR/quadletward" "quadletward old" "I: old binary preserved"
    assert_not_contains "$LOG" "stop quadletward.timer" "I: timer must never be stopped"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "I: timer state untouched"
    PASS=$((PASS+1))
}

scenario_J() {
    setup inactive
    preinstall_old
    echo active > "$WORK/service-state"
    FAKE_SERVICE_STUCK=1 run_install && fail "J: install should fail when quadletward.service will not stop"
    assert_content "$BIN_DIR/quadletward" "quadletward old" "J: old binary preserved"
    assert_content "$UNIT_DIR/quadletward.service" "old service" "J: old service preserved"
    PASS=$((PASS+1))
}

scenario_K() {
    setup active
    preinstall_old
    # Manifest omits quadletward.timer: `sha256sum -c` alone would pass,
    # the exact-manifest check must refuse before touching anything.
    (cd "$WORK/pkg" && sha256sum quadletward quadletward.service install.sh config.json.example > SHA256SUMS)
    run_install && fail "K: install should fail when SHA256SUMS omits a payload"
    assert_content "$BIN_DIR/quadletward" "quadletward old" "K: old binary preserved"
    assert_not_contains "$LOG" "stop quadletward.timer" "K: timer must never be stopped"
    PASS=$((PASS+1))
}

# Table of scenarios: id | banner | function. Banner text is the
# user-visible "=== <id>: <banner> ===" output; keep it stable.
SCENARIOS=(
    "A|fresh install enables timer|scenario_A"
    "B|update with timer active restores active|scenario_B"
    "C|update with timer paused stays paused|scenario_C"
    "D|daemon-reload failure rolls back (timer was active)|scenario_D"
    "D2|daemon-reload failure rolls back (timer was paused)|scenario_D2"
    "E|staged binary failing version replaces nothing|scenario_E"
    "F1|unsupported arch replaces nothing|scenario_F1"
    "F2|SHA mismatch replaces nothing|scenario_F2"
    "G|fresh install --no-start leaves timer stopped and not enabled|scenario_G"
    "H|update + --no-start ignores the flag (active stays active)|scenario_H"
    "I|installer lock held refuses concurrent install|scenario_I"
    "J|service that will not stop refuses to replace files|scenario_J"
    "K|manifest omitting a payload refuses to install|scenario_K"
    "D3|fresh-install failure removes new files and disables timer|scenario_D3"
)

for row in "${SCENARIOS[@]}"; do
    IFS='|' read -r id banner fn <<< "$row"
    echo "=== $id: $banner ==="
    "$fn"
done

echo "install_test: all $PASS scenarios passed"
