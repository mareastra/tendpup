#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
# uninstall_test.sh — shell test harness for deploy/uninstall.sh.
#
# Uses a fake HOME, fake `systemctl` and `id` on PATH, so no real
# systemd/user manager is touched.
# Cases from the SCENARIOS table below (id, banner, scenario function):
#   U1. Fresh tendpup removal keeps config and state.
#   U2. --purge removes config and state for both tendpup and quadletward.
#   U3. Legacy-only quadletward removal keeps legacy config and state.
#   U4. Both-names removal keeps config and state by default.
#   U5. Idempotent nothing-installed run exits 0.
#   U6. Refuses to run as root.
#   U7. Unknown argument exits 2.
#   U8. Non-tty stdin without --yes refuses; with --yes proceeds.
#   U9. --help exits 0.
#   U10. Stuck timer refuses to delete files.
#   U11. Interactive prompt: n/empty abort, y proceeds.
#   U12. Stuck service refuses to delete files.
#   U13. Legacy-only default removal prints rm -rf next steps only for existing legacy config/state.
# Exit non-zero on the first failed assertion. One temp root holds a
# per-scenario subdir; an EXIT trap removes it (set
# TENDPUP_UNINSTALL_TEST_KEEP=1 to preserve it for inspection).
set -u

ROOT="$(cd "$(dirname "$0")" && pwd)"
PASS=0
BASE_PATH="$PATH"
TEMP_ROOT="$(mktemp -d)"
trap 'if [ "${TENDPUP_UNINSTALL_TEST_KEEP:-0}" = "1" ]; then echo "kept $TEMP_ROOT" >&2; else rm -rf "$TEMP_ROOT"; fi' EXIT
SCN=0

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

setup() {
    SCN=$((SCN+1))
    WORK="$TEMP_ROOT/scenario-$SCN"
    HOME_DIR="$WORK/home"
    BIN_DIR="$HOME_DIR/.local/bin"
    UNIT_DIR="$HOME_DIR/.config/systemd/user"
    FAKEBIN="$WORK/fakebin"
    LOG="$WORK/systemctl.log"
    mkdir -p "$BIN_DIR" "$UNIT_DIR" "$FAKEBIN"
    : > "$LOG"
    echo inactive > "$WORK/tendpup-timer-state"
    echo inactive > "$WORK/tendpup-service-state"
    echo inactive > "$WORK/quadletward-timer-state"
    echo inactive > "$WORK/quadletward-service-state"

    # Fake systemctl: logs argv; is-active reads per-unit state files;
    # stop updates the matching unit state unless FAKE_STOP_FAIL names it.
    cat > "$FAKEBIN/systemctl" <<'EOS'
#!/bin/bash
echo "systemctl $*" >> "$LOG"
case "$*" in
    *"is-active"*)
        case "$*" in
            *tendpup.timer*) STATE="$(cat "$WORK/tendpup-timer-state")";;
            *tendpup.service*) STATE="$(cat "$WORK/tendpup-service-state")";;
            *quadletward.timer*) STATE="$(cat "$WORK/quadletward-timer-state")";;
            *quadletward.service*) STATE="$(cat "$WORK/quadletward-service-state")";;
            *) STATE="inactive";;
        esac
        echo "$STATE"; [ "$STATE" = "active" ];;
    *" stop "*)
        case "$*" in
            *tendpup.timer*)
                [ "${FAKE_STOP_FAIL:-}" = "tendpup.timer" ] || echo inactive > "$WORK/tendpup-timer-state";;
            *tendpup.service*)
                [ "${FAKE_STOP_FAIL:-}" = "tendpup.service" ] || echo inactive > "$WORK/tendpup-service-state";;
            *quadletward.timer*)
                [ "${FAKE_STOP_FAIL:-}" = "quadletward.timer" ] || echo inactive > "$WORK/quadletward-timer-state";;
            *quadletward.service*)
                [ "${FAKE_STOP_FAIL:-}" = "quadletward.service" ] || echo inactive > "$WORK/quadletward-service-state";;
        esac;;
    *"daemon-reload"*) ;;
esac
exit 0
EOS
    chmod +x "$FAKEBIN/systemctl"

    # Fake id: honours FAKE_ID_U (default 1000, non-root).
    cat > "$FAKEBIN/id" <<'EOS'
#!/bin/bash
if [ "${1:-}" = "-u" ]; then echo "${FAKE_ID_U:-1000}"; else echo "fake-id $*"; fi
EOS
    chmod +x "$FAKEBIN/id"

    export HOME="$HOME_DIR" PATH="$FAKEBIN:$BASE_PATH" WORK LOG
}

preinstall_tendpup() {
    mkdir -p "$BIN_DIR" "$UNIT_DIR" \
        "$HOME_DIR/.config/containers/systemd/tendpup/group" \
        "$HOME_DIR/.config/tendpup" "$HOME_DIR/.local/state/tendpup"
    echo tendpup > "$BIN_DIR/tendpup"
    echo "# service" > "$UNIT_DIR/tendpup.service"
    echo "# timer" > "$UNIT_DIR/tendpup.timer"
    echo "[Container]" > "$HOME_DIR/.config/containers/systemd/tendpup/group/web.container"
    echo '{}' > "$HOME_DIR/.config/tendpup/config.json"
    echo state > "$HOME_DIR/.local/state/tendpup/groups.json"
    echo lock > "$BIN_DIR/.tendpup-install.lock"
    mkdir -p "$BIN_DIR/.tendpup-stage.ABC" "$BIN_DIR/.tendpup-backup.DEF"
    echo active > "$WORK/tendpup-timer-state"
}

preinstall_legacy() {
    mkdir -p "$BIN_DIR" "$UNIT_DIR" \
        "$HOME_DIR/.config/containers/systemd/quadletward/group" \
        "$HOME_DIR/.config/quadletward" "$HOME_DIR/.local/state/quadletward"
    echo quadletward > "$BIN_DIR/quadletward"
    echo "# legacy service" > "$UNIT_DIR/quadletward.service"
    echo "# legacy timer" > "$UNIT_DIR/quadletward.timer"
    echo "[Container]" > "$HOME_DIR/.config/containers/systemd/quadletward/group/web.container"
    echo '{}' > "$HOME_DIR/.config/quadletward/config.json"
    echo state > "$HOME_DIR/.local/state/quadletward/groups.json"
    echo lock > "$BIN_DIR/.quadletward-install.lock"
    mkdir -p "$BIN_DIR/.quadletward-stage.ABC"
    echo active > "$WORK/quadletward-timer-state"
}

run_uninstall() {
    (cd "$WORK" && sh "$ROOT/uninstall.sh" "$@")
}

run_uninstall_tty() {
    # $1 = reply line; run uninstall.sh with stdin attached to a pty.
    UNINSTALL_TTY_INPUT="$1" python3 - "$ROOT" "$WORK" <<'EOS'
import os, pty, subprocess, sys
root, work = sys.argv[1], sys.argv[2]
master, slave = pty.openpty()
proc = subprocess.Popen(
    ["sh", os.path.join(root, "uninstall.sh")],
    cwd=work, stdin=slave, stdout=slave, stderr=slave, close_fds=True,
)
os.close(slave)
os.write(master, (os.environ["UNINSTALL_TTY_INPUT"] + "\n").encode())
out = b""
while True:
    try:
        chunk = os.read(master, 4096)
    except OSError:
        break
    if not chunk:
        break
    out += chunk
rc = proc.wait()
os.close(master)
sys.stdout.buffer.write(out)
sys.exit(rc)
EOS
}

_assert_in_file() {
    grep -q "$2" "$1" || fail "$3 (missing '$2' in $1: $(cat "$1"))"
}
assert_contains() { _assert_in_file "$@"; }

assert_not_contains() {
    if grep -q "$2" "$1"; then fail "$3 (unexpected '$2' in $1: $(cat "$1"))"; fi
}

scenario_U1() {
    setup
    preinstall_tendpup
    OUT="$(run_uninstall --yes 2>&1)" || fail "U1: uninstall exit != 0"
    [ ! -e "$BIN_DIR/tendpup" ] || fail "U1: binary not removed"
    [ ! -e "$UNIT_DIR/tendpup.service" ] || fail "U1: service not removed"
    [ ! -e "$UNIT_DIR/tendpup.timer" ] || fail "U1: timer not removed"
    [ ! -e "$HOME_DIR/.config/containers/systemd/tendpup" ] || fail "U1: mirror not removed"
    [ ! -e "$BIN_DIR/.tendpup-install.lock" ] || fail "U1: lock not removed"
    [ ! -e "$BIN_DIR/.tendpup-stage.ABC" ] || fail "U1: stage dir not removed"
    [ ! -e "$BIN_DIR/.tendpup-backup.DEF" ] || fail "U1: backup dir not removed"
    [ -f "$HOME_DIR/.config/tendpup/config.json" ] || fail "U1: config must be kept by default"
    [ -f "$HOME_DIR/.local/state/tendpup/groups.json" ] || fail "U1: state must be kept by default"
    assert_contains "$LOG" "stop tendpup.timer" "U1: timer stopped"
    assert_contains "$LOG" "disable tendpup.timer" "U1: timer disabled"
    assert_contains "$LOG" "daemon-reload" "U1: daemon-reload ran"
    [ "$(cat "$WORK/tendpup-timer-state")" = "inactive" ] || fail "U1: timer should be inactive"
    printf '%s' "$OUT" | grep -q "kept $HOME_DIR/.config/tendpup" || fail "U1: kept summary missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "Next steps" || fail "U1: Next steps missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "rm -rf $HOME_DIR/.config/tendpup" || fail "U1: config rm next step missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "rm -rf $HOME_DIR/.local/state/tendpup" || fail "U1: state rm next step missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_U2() {
    setup
    preinstall_tendpup
    preinstall_legacy
    OUT="$(run_uninstall --yes --purge 2>&1)" || fail "U2: purge uninstall exit != 0"
    for path in \
        "$HOME_DIR/.config/tendpup" "$HOME_DIR/.config/quadletward" \
        "$HOME_DIR/.local/state/tendpup" "$HOME_DIR/.local/state/quadletward"; do
        [ ! -e "$path" ] || fail "U2: purge left $path"
    done
    [ ! -e "$BIN_DIR/tendpup" ] || fail "U2: tendpup binary not removed"
    [ ! -e "$BIN_DIR/quadletward" ] || fail "U2: quadletward binary not removed"
    [ ! -e "$HOME_DIR/.config/containers/systemd/tendpup" ] || fail "U2: tendpup mirror not removed"
    [ ! -e "$HOME_DIR/.config/containers/systemd/quadletward" ] || fail "U2: quadletward mirror not removed"
    printf '%s' "$OUT" | grep -q "configuration and state removed (--purge)" || fail "U2: purge confirmation missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_U3() {
    setup
    preinstall_legacy
    run_uninstall --yes || fail "U3: legacy uninstall exit != 0"
    [ ! -e "$BIN_DIR/quadletward" ] || fail "U3: legacy binary not removed"
    [ ! -e "$UNIT_DIR/quadletward.service" ] || fail "U3: legacy service not removed"
    [ ! -e "$UNIT_DIR/quadletward.timer" ] || fail "U3: legacy timer not removed"
    [ ! -e "$HOME_DIR/.config/containers/systemd/quadletward" ] || fail "U3: legacy mirror not removed"
    [ ! -e "$BIN_DIR/.quadletward-install.lock" ] || fail "U3: legacy lock not removed"
    [ ! -e "$BIN_DIR/.quadletward-stage.ABC" ] || fail "U3: legacy stage not removed"
    [ -f "$HOME_DIR/.config/quadletward/config.json" ] || fail "U3: legacy config must be kept"
    [ -f "$HOME_DIR/.local/state/quadletward/groups.json" ] || fail "U3: legacy state must be kept"
    assert_contains "$LOG" "stop quadletward.timer" "U3: legacy timer stopped"
    [ "$(cat "$WORK/quadletward-timer-state")" = "inactive" ] || fail "U3: legacy timer should be inactive"
    PASS=$((PASS+1))
}

scenario_U4() {
    setup
    preinstall_tendpup
    preinstall_legacy
    OUT="$(run_uninstall --yes 2>&1)" || fail "U4: both-names uninstall exit != 0"
    for path in \
        "$BIN_DIR/tendpup" "$BIN_DIR/quadletward" \
        "$UNIT_DIR/tendpup.service" "$UNIT_DIR/tendpup.timer" \
        "$UNIT_DIR/quadletward.service" "$UNIT_DIR/quadletward.timer" \
        "$HOME_DIR/.config/containers/systemd/tendpup" \
        "$HOME_DIR/.config/containers/systemd/quadletward"; do
        [ ! -e "$path" ] || fail "U4: not removed: $path"
    done
    for path in \
        "$HOME_DIR/.config/tendpup/config.json" \
        "$HOME_DIR/.config/quadletward/config.json" \
        "$HOME_DIR/.local/state/tendpup/groups.json" \
        "$HOME_DIR/.local/state/quadletward/groups.json"; do
        [ -f "$path" ] || fail "U4: config/state must be kept: $path"
    done
    printf '%s' "$OUT" | grep -q "Next steps" || fail "U4: Next steps missing (output: $OUT)"
    for path in \
        "$HOME_DIR/.config/tendpup" "$HOME_DIR/.config/quadletward" \
        "$HOME_DIR/.local/state/tendpup" "$HOME_DIR/.local/state/quadletward"; do
        printf '%s' "$OUT" | grep -q "rm -rf $path" || fail "U4: rm next step missing for $path (output: $OUT)"
    done
    PASS=$((PASS+1))
}

scenario_U5() {
    setup
    OUT="$(run_uninstall --yes 2>&1)" || fail "U5: nothing-installed uninstall exit != 0"
    OUT="$(run_uninstall --yes 2>&1)" || fail "U5: second nothing-installed uninstall exit != 0"
    printf '%s' "$OUT" | grep -q "configuration and state preserved" || fail "U5: summary missing (output: $OUT)"
    if printf '%s' "$OUT" | grep -q "rm -rf"; then fail "U5: next steps must not list rm -rf when dirs are absent (output: $OUT)"; fi
    printf '%s' "$OUT" | grep -q "nothing to remove" || fail "U5: absent dirs note missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_U6() {
    setup
    OUT="$(FAKE_ID_U=0 run_uninstall --yes 2>&1)" && fail "U6: root uninstall should fail"
    status=$?
    [ "$status" = "1" ] || fail "U6: root refusal exit $status != 1"
    printf '%s' "$OUT" | grep -q "refusing to run as root" || fail "U6: root refusal not reported (output: $OUT)"
    [ ! -s "$LOG" ] || fail "U6: root refusal must not call systemctl"
    PASS=$((PASS+1))
}

scenario_U7() {
    setup
    OUT="$(run_uninstall --bogus 2>&1)" && fail "U7: unknown arg should fail"
    status=$?
    [ "$status" = "2" ] || fail "U7: unknown arg exit $status != 2"
    printf '%s' "$OUT" | grep -q "unknown argument" || fail "U7: unknown arg not reported (output: $OUT)"
    [ ! -s "$LOG" ] || fail "U7: unknown arg must not call systemctl"
    PASS=$((PASS+1))
}

scenario_U8() {
    setup
    preinstall_tendpup
    OUT="$(cd "$WORK" && sh "$ROOT/uninstall.sh" < /dev/null 2>&1)" && fail "U8: non-tty without --yes should fail"
    status=$?
    [ "$status" = "1" ] || fail "U8: non-tty refusal exit $status != 1"
    printf '%s' "$OUT" | grep -q "stdin is not a terminal" || fail "U8: non-tty refusal not reported (output: $OUT)"
    [ -e "$BIN_DIR/tendpup" ] || fail "U8: refusal must not delete binary"
    [ ! -s "$LOG" ] || fail "U8: refusal must happen before systemctl"
    OUT="$(cd "$WORK" && sh "$ROOT/uninstall.sh" --yes < /dev/null 2>&1)" || fail "U8: --yes with non-tty stdin exit != 0"
    [ ! -e "$BIN_DIR/tendpup" ] || fail "U8: --yes should remove binary"
    PASS=$((PASS+1))
}

scenario_U9() {
    setup
    OUT="$(run_uninstall --help 2>&1)" || fail "U9: --help exit != 0"
    printf '%s' "$OUT" | grep -q "usage:" || fail "U9: --help usage missing (output: $OUT)"
    OUT="$(run_uninstall -h 2>&1)" || fail "U9: -h exit != 0"
    printf '%s' "$OUT" | grep -q "usage:" || fail "U9: -h usage missing (output: $OUT)"
    [ ! -s "$LOG" ] || fail "U9: --help must not call systemctl"
    PASS=$((PASS+1))
}

scenario_U10() {
    setup
    preinstall_tendpup
    OUT="$(FAKE_STOP_FAIL=tendpup.timer run_uninstall --yes 2>&1)" && fail "U10: uninstall should fail when timer will not stop"
    status=$?
    [ "$status" = "1" ] || fail "U10: stuck timer exit $status != 1"
    printf '%s' "$OUT" | grep -q "tendpup.timer is still active" || fail "U10: stuck timer not reported (output: $OUT)"
    [ -e "$BIN_DIR/tendpup" ] || fail "U10: binary must not be deleted"
    [ -e "$UNIT_DIR/tendpup.service" ] || fail "U10: service unit must not be deleted"
    [ -e "$UNIT_DIR/tendpup.timer" ] || fail "U10: timer unit must not be deleted"
    PASS=$((PASS+1))
}

scenario_U11() {
    setup
    preinstall_tendpup
    OUT="$(run_uninstall_tty "n" 2>&1)" && fail "U11: n reply should abort"
    status=$?
    [ "$status" = "1" ] || fail "U11: n abort exit $status != 1"
    printf '%s' "$OUT" | grep -q "aborted" || fail "U11: n abort not reported (output: $OUT)"
    [ -e "$BIN_DIR/tendpup" ] || fail "U11: n must not delete binary"
    [ -e "$UNIT_DIR/tendpup.timer" ] || fail "U11: n must not delete timer"
    [ ! -s "$LOG" ] || fail "U11: n must not call systemctl"
    OUT="$(run_uninstall_tty "" 2>&1)" && fail "U11: empty reply should abort"
    status=$?
    [ "$status" = "1" ] || fail "U11: empty abort exit $status != 1"
    [ -e "$BIN_DIR/tendpup" ] || fail "U11: empty reply must not delete binary"
    [ -e "$UNIT_DIR/tendpup.service" ] || fail "U11: empty reply must not delete service"
    [ ! -s "$LOG" ] || fail "U11: empty reply must not call systemctl"
    OUT="$(run_uninstall_tty "y" 2>&1)" || fail "U11: y reply should proceed (output: $OUT)"
    [ ! -e "$BIN_DIR/tendpup" ] || fail "U11: y should delete binary"
    [ ! -e "$UNIT_DIR/tendpup.service" ] || fail "U11: y should delete service"
    [ ! -e "$UNIT_DIR/tendpup.timer" ] || fail "U11: y should delete timer"
    PASS=$((PASS+1))
}

scenario_U12() {
    setup
    preinstall_tendpup
    echo active > "$WORK/tendpup-service-state"
    OUT="$(FAKE_STOP_FAIL=tendpup.service run_uninstall --yes 2>&1)" && fail "U12: uninstall should fail when service will not stop"
    status=$?
    [ "$status" = "1" ] || fail "U12: stuck service exit $status != 1"
    printf '%s' "$OUT" | grep -q "tendpup.service is still active" || fail "U12: stuck service not reported (output: $OUT)"
    [ -e "$BIN_DIR/tendpup" ] || fail "U12: binary must not be deleted"
    [ -e "$UNIT_DIR/tendpup.service" ] || fail "U12: service unit must not be deleted"
    [ -e "$UNIT_DIR/tendpup.timer" ] || fail "U12: timer unit must not be deleted"
    PASS=$((PASS+1))
}

scenario_U13() {
    setup
    preinstall_legacy
    OUT="$(run_uninstall --yes 2>&1)" || fail "U13: legacy-only default uninstall exit != 0"
    [ ! -e "$BIN_DIR/quadletward" ] || fail "U13: legacy binary not removed"
    [ -f "$HOME_DIR/.config/quadletward/config.json" ] || fail "U13: legacy config file must be kept"
    [ -f "$HOME_DIR/.local/state/quadletward/groups.json" ] || fail "U13: legacy state file must be kept"
    printf '%s' "$OUT" | grep -q "rm -rf $HOME_DIR/.config/quadletward" || fail "U13: legacy config rm next step missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "rm -rf $HOME_DIR/.local/state/quadletward" || fail "U13: legacy state rm next step missing (output: $OUT)"
    if printf '%s' "$OUT" | grep -q "rm -rf $HOME_DIR/.config/tendpup"; then fail "U13: absent tendpup config must not have rm next step (output: $OUT)"; fi
    if printf '%s' "$OUT" | grep -q "rm -rf $HOME_DIR/.local/state/tendpup"; then fail "U13: absent tendpup state must not have rm next step (output: $OUT)"; fi
    PASS=$((PASS+1))
}

# Table of scenarios: id | banner | function. Banner text is the
# user-visible "=== <id>: <banner> ===" output; keep it stable.
SCENARIOS=(
    "U1|fresh tendpup removal keeps config and state|scenario_U1"
    "U2|--purge removes config and state for both names|scenario_U2"
    "U3|legacy-only removal keeps legacy config and state|scenario_U3"
    "U4|both-names removal keeps config and state|scenario_U4"
    "U5|idempotent nothing-installed exits 0|scenario_U5"
    "U6|refuses to run as root|scenario_U6"
    "U7|unknown argument exits 2|scenario_U7"
    "U8|non-tty requires --yes|scenario_U8"
    "U9|--help exits 0|scenario_U9"
    "U10|stuck timer refuses to delete files|scenario_U10"
    "U11|interactive prompt aborts on n/empty, proceeds on y|scenario_U11"
    "U12|stuck service refuses to delete files|scenario_U12"
    "U13|legacy-only default removal lists rm next steps only for existing legacy dirs|scenario_U13"
)

for row in "${SCENARIOS[@]}"; do
    IFS='|' read -r id banner fn <<< "$row"
    echo "=== $id: $banner ==="
    "$fn"
done

echo "uninstall_test: all $PASS scenarios passed"
