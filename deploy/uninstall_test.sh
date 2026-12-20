#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
# uninstall_test.sh — shell test harness for deploy/uninstall.sh.
#
# Uses a fake HOME, fake `systemctl` and `id` on PATH, so no real
# systemd/user manager is touched.
# Cases from the SCENARIOS table below (id, banner, scenario function):
#   U1. Fresh tendpup removal keeps config and state.
#   U4. Tendpup-only partial dirs: rm next step only for existing dir.
#   U5. Idempotent nothing-installed run exits 0.
#   U6. Refuses to run as root.
#   U7. Any argument exits 2 with usage on stderr.
#   U8. Non-tty stdin with no args proceeds and removes binary.
#   U10. Stuck timer refuses to delete files.
#   U12. Stuck service refuses to delete files.
# Exit non-zero on the first failed assertion. One temp root holds a
# per-scenario subdir; an EXIT trap removes it (set
# TENDPUP_UNINSTALL_TEST_KEEP=1 to preserve it for inspection).
set -u

ROOT="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
. "$ROOT/testlib.sh"
init_test_env TENDPUP_UNINSTALL_TEST_KEEP

setup() {
    export FAKE_TIMER_STATE_NAME=tendpup-timer-state
    export FAKE_SERVICE_STATE_NAME=tendpup-service-state
    setup_scenario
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

run_uninstall() {
    (cd "$WORK" && sh "$ROOT/uninstall.sh" "$@")
}

scenario_U1() {
    setup
    preinstall_tendpup
    OUT="$(run_uninstall 2>&1)" || fail "U1: uninstall exit != 0"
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

scenario_U4() {
    setup
    preinstall_tendpup
    rm -rf "$HOME_DIR/.local/state/tendpup"
    OUT="$(run_uninstall 2>&1)" || fail "U4: partial-dir uninstall exit != 0"
    [ -f "$HOME_DIR/.config/tendpup/config.json" ] || fail "U4: existing config must be kept"
    printf '%s' "$OUT" | grep -q "kept $HOME_DIR/.config/tendpup" || fail "U4: kept config summary missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "(absent) $HOME_DIR/.local/state/tendpup" || fail "U4: absent state summary missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "rm -rf $HOME_DIR/.config/tendpup" || fail "U4: config rm next step missing (output: $OUT)"
    if printf '%s' "$OUT" | grep -q "rm -rf $HOME_DIR/.local/state/tendpup"; then
        fail "U4: absent state must not have rm next step (output: $OUT)"
    fi
    PASS=$((PASS+1))
}

scenario_U5() {
    setup
    OUT="$(run_uninstall 2>&1)" || fail "U5: nothing-installed uninstall exit != 0"
    OUT="$(run_uninstall 2>&1)" || fail "U5: second nothing-installed uninstall exit != 0"
    printf '%s' "$OUT" | grep -q "configuration and state preserved" || fail "U5: summary missing (output: $OUT)"
    if printf '%s' "$OUT" | grep -q "rm -rf"; then fail "U5: next steps must not list rm -rf when dirs are absent (output: $OUT)"; fi
    printf '%s' "$OUT" | grep -q "nothing to remove" || fail "U5: absent dirs note missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_U6() {
    setup
    OUT="$(FAKE_ID_U=0 run_uninstall 2>&1)" && fail "U6: root uninstall should fail"
    status=$?
    [ "$status" = "1" ] || fail "U6: root refusal exit $status != 1"
    printf '%s' "$OUT" | grep -q "refusing to run as root" || fail "U6: root refusal not reported (output: $OUT)"
    [ ! -s "$LOG" ] || fail "U6: root refusal must not call systemctl"
    PASS=$((PASS+1))
}

scenario_U7() {
    setup
    for arg in --bogus extra; do
        run_uninstall "$arg" >"$WORK/out" 2>"$WORK/err"
        status=$?
        [ "$status" = "2" ] || fail "U7: argument $arg exit $status != 2"
        assert_contains "$WORK/err" "usage:" "U7: $arg usage must be on stderr"
        [ ! -s "$WORK/out" ] || fail "U7: $arg must not write to stdout"
        [ ! -s "$LOG" ] || fail "U7: $arg must not call systemctl"
    done
    PASS=$((PASS+1))
}

scenario_U8() {
    setup
    preinstall_tendpup
    OUT="$(cd "$WORK" && sh "$ROOT/uninstall.sh" < /dev/null 2>&1)" || fail "U8: non-tty no-args uninstall exit != 0"
    [ ! -e "$BIN_DIR/tendpup" ] || fail "U8: binary not removed"
    printf '%s' "$OUT" | grep -q "configuration and state preserved" || fail "U8: preserved summary missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_U10() {
    setup
    preinstall_tendpup
    OUT="$(FAKE_STOP_FAIL=tendpup.timer run_uninstall 2>&1)" && fail "U10: uninstall should fail when timer will not stop"
    status=$?
    [ "$status" = "1" ] || fail "U10: stuck timer exit $status != 1"
    printf '%s' "$OUT" | grep -q "tendpup.timer is still active" || fail "U10: stuck timer not reported (output: $OUT)"
    [ -e "$BIN_DIR/tendpup" ] || fail "U10: binary must not be deleted"
    [ -e "$UNIT_DIR/tendpup.service" ] || fail "U10: service unit must not be deleted"
    [ -e "$UNIT_DIR/tendpup.timer" ] || fail "U10: timer unit must not be deleted"
    PASS=$((PASS+1))
}

scenario_U12() {
    setup
    preinstall_tendpup
    echo active > "$WORK/tendpup-service-state"
    OUT="$(FAKE_STOP_FAIL=tendpup.service run_uninstall 2>&1)" && fail "U12: uninstall should fail when service will not stop"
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
    preinstall_tendpup
    ( flock -n 9 || exit 99; : > "$WORK/lock-held"; sleep 5 ) 9>"$BIN_DIR/.tendpup-install.lock" &
    HOLDER=$!
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        [ -e "$WORK/lock-held" ] && break
        sleep 0.1
    done
    [ -e "$WORK/lock-held" ] || fail "U13: could not pre-hold installer lock"
    OUT="$(run_uninstall 2>&1)" && fail "U13: uninstall should fail while installer lock is held"
    kill "$HOLDER" 2>/dev/null || true
    wait "$HOLDER" 2>/dev/null || true
    printf '%s' "$OUT" | grep -q "lock held" || fail "U13: lock refusal not reported (output: $OUT)"
    [ -e "$BIN_DIR/tendpup" ] || fail "U13: binary must remain"
    [ -e "$UNIT_DIR/tendpup.service" ] || fail "U13: service unit must remain"
    [ -e "$UNIT_DIR/tendpup.timer" ] || fail "U13: timer unit must remain"
    [ -e "$HOME_DIR/.config/containers/systemd/tendpup" ] || fail "U13: mirror must remain"
    assert_not_contains "$LOG" "stop tendpup.timer" "U13: refusal must happen before stopping units"
    PASS=$((PASS+1))
}

scenario_U14() {
    for spec in activating:timer activating:service reloading:timer deactivating:service empty:timer; do
        state="${spec%%:*}"
        unit="${spec##*:}"
        setup
        preinstall_tendpup
        if [ "$unit" = "timer" ]; then
            if [ "$state" = "empty" ]; then
                : > "$WORK/tendpup-timer-state"
            else
                echo "$state" > "$WORK/tendpup-timer-state"
            fi
            echo inactive > "$WORK/tendpup-service-state"
        else
            echo inactive > "$WORK/tendpup-timer-state"
            echo "$state" > "$WORK/tendpup-service-state"
        fi
        OUT="$(FAKE_STOP_FAIL="tendpup.$unit" FAKE_STOP_EXIT=1 run_uninstall 2>&1)" && fail "U14: $unit $state should refuse to delete files"
        printf '%s' "$OUT" | grep -q "tendpup.$unit is still ${state}" || fail "U14: $unit $state state missing (output: $OUT)"
        [ -e "$BIN_DIR/tendpup" ] || fail "U14: $unit $state binary must not be deleted"
        [ -e "$UNIT_DIR/tendpup.service" ] || fail "U14: $unit $state service must not be deleted"
        [ -e "$UNIT_DIR/tendpup.timer" ] || fail "U14: $unit $state timer must not be deleted"
        [ -e "$HOME_DIR/.config/containers/systemd/tendpup" ] || fail "U14: $unit $state mirror must not be deleted"
    done
    PASS=$((PASS+1))
}

scenario_U15() {
    setup
    preinstall_tendpup
    MIRROR="$HOME_DIR/.config/containers/systemd/tendpup"
    OUT="$(FAKE_RELOAD_CHECK_PATH="$MIRROR" run_uninstall 2>&1)" || fail "U15: uninstall exit != 0"
    [ ! -e "$MIRROR" ] || fail "U15: mirror not removed"
    assert_contains "$LOG" "daemon-reload" "U15: daemon-reload ran"
    assert_contains "$LOG" "reload mirror absent" "U15: daemon-reload must run after mirror removal"
    PASS=$((PASS+1))
}

# Table of scenarios: id | banner | function. Banner text is the
# user-visible "=== <id>: <banner> ===" output; keep it stable.
SCENARIOS=(
    "U1|fresh tendpup removal keeps config and state|scenario_U1"
    "U4|tendpup-only partial dirs list rm next step only for existing dir|scenario_U4"
    "U5|idempotent nothing-installed exits 0|scenario_U5"
    "U6|refuses to run as root|scenario_U6"
    "U7|any argument exits 2 with usage on stderr|scenario_U7"
    "U8|non-tty stdin with no args proceeds and removes binary|scenario_U8"
    "U10|stuck timer refuses to delete files|scenario_U10"
    "U12|stuck service refuses to delete files|scenario_U12"
    "U13|installer lock held refuses uninstall|scenario_U13"
    "U14|running or empty unit states refuse to delete files|scenario_U14"
    "U15|daemon-reload runs after mirror removal|scenario_U15"
)
export SCENARIOS

run_scenarios

echo "uninstall_test: all $PASS scenarios passed"
