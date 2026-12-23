#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
# install_test.sh — shell test harness for deploy/install.sh.
#
# Uses a fake HOME, fake `systemctl`, `uname`, `curl` and `id` on PATH,
# and a fake `tendpup` binary, so no real systemd/user manager is
# touched.
# Cases from the SCENARIOS table below (id, banner, scenario function):
#   A. Fresh install, timer previously inactive  -> binary+units installed, timer untouched, Next steps printed.
#   B. Update, timer previously active             -> drained, files replaced, timer restarted (active), no Next steps.
#   C. Update, timer previously paused/inactive    -> drained, files replaced, timer left stopped, no Next steps.
#   D. Post-stop failure (daemon-reload fails)   -> previous binary+units restored, timer prior state restored.
#   E. Staged binary fails `version`             -> nothing replaced, timer never stopped.
#   F. Unsupported arch / SHA mismatch           -> nothing replaced, timer never stopped.
#   G. Fresh install with stale active timer     -> binary+units installed, timer untouched (remains active), no enable, instructions printed.
#   H. Any argument (--bogus, extra)              -> exits 2, usage on stderr, old binary preserved, timer untouched, no download.
#   I. Installer lock held by another process    -> refuse, nothing replaced, timer never stopped.
#   J. tendpup.service will not stop (active)   -> drain check refuses to replace files.
#   K. SHA256SUMS omits a payload                -> exact-manifest check refuses, nothing replaced.
#   D3. Fresh-install post-stop failure          -> new files removed, timer untouched.
#   D4. Fresh-install stale-active post-stop failure -> new files removed, timer remains active (untouched).
#   L. Bootstrap fresh install via `sh -s`       -> downloads default archive+manifest, installs, timer untouched, instructions printed, temp cleaned.
#   M. Bootstrap update with TENDPUP_VERSION + aarch64 (default) -> override arm64 URLs, timer restarted (active), no Next steps, temp cleaned.
#   N. Bootstrap checksum mismatch                -> refuses, old binary preserved, timer untouched, temp cleaned.
#   O. Bootstrap as root                          -> refuses before any download.
#   P. Bootstrap argument and version validation -> rejects arguments and invalid version before any download.
#   Q. Partial payload beside install.sh            -> refuses, no bootstrap/download.
#   R. Piped stdin with full payload in cwd         -> still bootstraps (not local mode).
#   S. Bootstrap curl failure                       -> refuses, old install preserved, temp cleaned.
#   T. Local install via `sh install.sh`            -> installs without downloading.
#   U. `sh ./install.sh` in empty dir               -> bootstraps pinned release.
#   V. Units present without binary                 -> treated as fresh, timer untouched, units replaced, Next steps printed.
#   Y. Piped bootstrap with slow/small-pipe producer -> producer exits 0, install succeeds.
# Exit non-zero on the first failed assertion. One temp root holds a
# per-scenario subdir; an EXIT trap removes it (set
# TENDPUP_INSTALL_TEST_KEEP=1 to preserve it for inspection).
set -u

ROOT="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
. "$ROOT/testlib.sh"
init_test_env TENDPUP_INSTALL_TEST_KEEP
# shellcheck disable=SC2016 # literal ${TENDPUP_VERSION:-...} pattern
DEFAULT_VERSION_MATCHES="$(grep -c '^VERSION="${TENDPUP_VERSION:-[^"]*}"$' "$ROOT/install.sh" || true)"
if [ "$DEFAULT_VERSION_MATCHES" != "1" ]; then
    echo "deploy/install.sh must contain exactly one default VERSION line (found $DEFAULT_VERSION_MATCHES)" >&2
    exit 1
fi
# shellcheck disable=SC2016 # literal ${TENDPUP_VERSION:-...} pattern
DEFAULT_VERSION="$(sed -n 's/^VERSION="${TENDPUP_VERSION:-\([^"]*\)}"$/\1/p' "$ROOT/install.sh")"
if [ -z "$DEFAULT_VERSION" ]; then
    echo "could not extract default VERSION from deploy/install.sh" >&2
    exit 1
fi
# The release pin lives only in deploy/install.sh; lock its shape here.
case "$DEFAULT_VERSION" in
    v[0-9][0-9][0-9][0-9].[0-9][0-9].[0-9][0-9].[0-9][0-9]) ;;
    *)
        echo "deploy/install.sh default VERSION ($DEFAULT_VERSION) does not match vYYYY.MM.DD.NN" >&2
        exit 1
        ;;
esac

setup() {
    # $1 = initial timer state; shared testlib sets WORK, HOME_DIR, BIN_DIR,
    # UNIT_DIR, FAKEBIN, LOG, CURL_LOG, FAKE_TIMER_STATE and FAKE_SERVICE_STATE.
    export FAKE_TIMER_STATE_NAME=timer-state
    export FAKE_SERVICE_STATE_NAME=service-state
    setup_scenario "$@"

    # Package dir mimicking the release tarball contents. The checksum
    # fixture mirrors `make release`: all six payload files are summed.
    cp "$ROOT/install.sh" "$WORK/pkg/install.sh"
    cp "$ROOT/uninstall.sh" "$WORK/pkg/uninstall.sh"
    cp "$ROOT/systemd/tendpup.service" "$WORK/pkg/tendpup.service"
    cp "$ROOT/systemd/tendpup.timer" "$WORK/pkg/tendpup.timer"
    cp "$ROOT/config.json.example" "$WORK/pkg/config.json.example"
    make_binary "$WORK/pkg/tendpup" "new"
    (cd "$WORK/pkg" && sha256sum config.json.example install.sh tendpup tendpup.service tendpup.timer uninstall.sh > SHA256SUMS)
}

make_binary() {
    # $1 = path, $2 = version label (good) — separate helper for "bad".
    cat > "$1" <<EOS
#!/bin/bash
if [ "\${1:-}" = "version" ]; then echo "tendpup $2"; exit 0; fi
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

prepare_bootstrap() {
    mkdir -p "$WORK/bootstrap" "$WORK/cwd"
    cp "$ROOT/install.sh" "$WORK/bootstrap/install.sh"
}

run_bootstrap() {
    (cd "$WORK/cwd" && sh -s -- "$@" < "$WORK/bootstrap/install.sh")
}

run_bootstrap_piped() {
    # $1 = script path; streams it through a 4 KiB throttled pipe into `sh`,
    # mimicking curl feeding a slow pipe. Sets PIPED_PRODUCER_STATUS and
    # PIPED_SH_STATUS. Producer exits 77 when F_SETPIPE_SZ is unsupported.
    pushd "$WORK/cwd" >/dev/null || return 1
    python3 - "$1" 2>"$WORK/producer.err" <<'PY' | sh >"$WORK/out" 2>"$WORK/err"
import fcntl, os, sys, time
# F_SETPIPE_SZ = 1031; shrink the pipe so the tail cannot be buffered.
try:
    fcntl.fcntl(1, 1031, 4096)
except (AttributeError, OSError) as exc:
    print(f"F_SETPIPE_SZ_UNSUPPORTED {exc}", file=sys.stderr)
    sys.exit(77)
data = open(sys.argv[1], "rb").read()
try:
    for i in range(0, len(data), 64):
        os.write(1, data[i:i + 64])
        # Slow enough that the pre-fix shell exits with unread tail still
        # queued, so the producer reliably observes EPIPE even on slow CI.
        time.sleep(0.010)
except BrokenPipeError:
    print("PRODUCER_EPIPE", file=sys.stderr)
    sys.exit(23)
PY
    local st=("${PIPESTATUS[@]}")
    PIPED_PRODUCER_STATUS="${st[0]}"
    PIPED_SH_STATUS="${st[1]}"
    popd >/dev/null || return 1
}

build_release() {
    # $1 = version tag, $2 = arch; writes tarball + outer SHA256SUMS line.
    version="$1"
    arch="$2"
    stage="$WORK/release-stage/tendpup-$version-linux-$arch"
    rm -rf "$WORK/release-stage"
    mkdir -p "$stage" "$WORK/release"
    cp "$ROOT/install.sh" "$stage/install.sh"
    cp "$ROOT/uninstall.sh" "$stage/uninstall.sh"
    cp "$ROOT/systemd/tendpup.service" "$stage/tendpup.service"
    cp "$ROOT/systemd/tendpup.timer" "$stage/tendpup.timer"
    cp "$ROOT/config.json.example" "$stage/config.json.example"
    make_binary "$stage/tendpup" "new"
    (cd "$stage" && sha256sum config.json.example install.sh tendpup tendpup.service tendpup.timer uninstall.sh > SHA256SUMS)
    COPYFILE_DISABLE=1 tar -czf "$WORK/release/tendpup-$version-linux-$arch.tar.gz" -C "$WORK/release-stage" "tendpup-$version-linux-$arch"
    (cd "$WORK/release" && sha256sum "tendpup-$version-linux-$arch.tar.gz" >> SHA256SUMS)
}

preinstall_old() {
    make_binary "$BIN_DIR/tendpup" "old"
    echo "# old service" > "$UNIT_DIR/tendpup.service"
    echo "# old timer" > "$UNIT_DIR/tendpup.timer"
}


scenario_A() {
    setup inactive
    OUT="$(run_install 2>&1)" || fail "A: fresh install exit != 0"
    [ ! -s "$CURL_LOG" ] || fail "A: local install must not download"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "A: new binary installed"
    assert_contains "$UNIT_DIR/tendpup.service" "tendpup" "A: service installed"
    assert_contains "$LOG" "daemon-reload" "A: daemon-reload ran"
    assert_not_contains "$LOG" "stop tendpup.timer" "A: timer must not be stopped"
    assert_not_contains "$LOG" "disable tendpup.timer" "A: timer must not be disabled"
    assert_not_contains "$LOG" "start tendpup.timer" "A: timer must not be started"
    assert_not_contains "$LOG" "enable" "A: timer must not be enabled"
    assert_not_contains "$LOG" "is-active" "A: fresh install must not query timer state"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "A: timer should be inactive"
    printf '%s' "$OUT" | grep -q "Next steps" || fail "A: Next steps missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "config.json.example" || fail "A: config guidance missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "tendpup sync" || fail "A: sync guidance missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "enable --now tendpup.timer" || fail "A: enable instructions missing (output: $OUT)"
    PASS=$((PASS+1))
}


scenario_B() {
    setup active
    preinstall_old
    OUT="$(run_install 2>&1)" || fail "B: update exit != 0"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "B: new binary installed"
    assert_contains "$LOG" "stop tendpup.timer" "B: drain stops timer"
    assert_contains "$LOG" "start tendpup.timer" "B: timer restarted after reload"
    assert_not_contains "$LOG" "disable tendpup.timer" "B: timer must not be disabled"
    assert_not_contains "$LOG" "enable" "B: timer must not be enabled"
    reload_line="$(grep -n 'daemon-reload' "$LOG" | cut -d: -f1 | head -n 1)"
    start_line="$(grep -n 'start tendpup.timer' "$LOG" | cut -d: -f1 | head -n 1)"
    [ "$reload_line" -lt "$start_line" ] || fail "B: timer start must happen after daemon-reload"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "B: timer should be active after update"
    printf '%s' "$OUT" | grep -q "restarted" || fail "B: restarted status missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "was active" || fail "B: prior active note missing (output: $OUT)"
    if printf '%s' "$OUT" | grep -q "Next steps"; then
        fail "B: Next steps must not be printed on update (output: $OUT)"
    fi
    PASS=$((PASS+1))
}


scenario_C() {
    setup inactive
    preinstall_old
    OUT="$(run_install 2>&1)" || fail "C: update exit != 0"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "C: new binary installed"
    assert_contains "$LOG" "stop tendpup.timer" "C: drain stops timer"
    assert_not_contains "$LOG" "start tendpup.timer" "C: timer must not be started"
    assert_not_contains "$LOG" "disable tendpup.timer" "C: timer must not be disabled"
    assert_not_contains "$LOG" "enable" "C: timer must not be enabled"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "C: timer should stay inactive"
    printf '%s' "$OUT" | grep -q "left stopped" || fail "C: left-stopped status missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "was paused" || fail "C: paused status missing (output: $OUT)"
    if printf '%s' "$OUT" | grep -q "Next steps"; then
        fail "C: Next steps must not be printed on update (output: $OUT)"
    fi
    PASS=$((PASS+1))
}

scenario_D() {
    setup active
    preinstall_old
    FAKE_RELOAD_EXIT=1 run_install && fail "D: install should fail when daemon-reload fails"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "D: old binary restored"
    assert_contains "$UNIT_DIR/tendpup.service" "old service" "D: old service restored"
    assert_contains "$UNIT_DIR/tendpup.timer" "old timer" "D: old timer restored"
    assert_contains "$LOG" "stop tendpup.timer" "D: drain stops timer before failure"
    assert_contains "$LOG" "start tendpup.timer" "D: timer restored to active"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "D: timer should be active after rollback"
    PASS=$((PASS+1))
}

scenario_D2() {
    setup inactive
    preinstall_old
    FAKE_RELOAD_EXIT=1 run_install && fail "D2: install should fail"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "D2: old binary restored"
    assert_contains "$LOG" "stop tendpup.timer" "D2: drain stops timer before failure"
    assert_not_contains "$LOG" "start tendpup.timer" "D2: timer must not be started on rollback"
    assert_not_contains "$LOG" "disable tendpup.timer" "D2: timer must not be disabled on rollback"
    assert_not_contains "$LOG" "enable" "D2: timer must not be enabled on rollback"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "D2: timer should stay inactive after rollback"
    PASS=$((PASS+1))
}

scenario_D3() {
    setup inactive
    FAKE_RELOAD_EXIT=1 run_install && fail "D3: fresh install should fail when daemon-reload fails"
    [ ! -e "$BIN_DIR/tendpup" ] || fail "D3: new binary must be removed on fresh rollback"
    [ ! -e "$UNIT_DIR/tendpup.service" ] || fail "D3: new service must be removed on fresh rollback"
    [ ! -e "$UNIT_DIR/tendpup.timer" ] || fail "D3: new timer must be removed on fresh rollback"
    assert_contains "$LOG" "daemon-reload" "D3: daemon-reload attempted"
    assert_not_contains "$LOG" "stop tendpup.timer" "D3: timer must not be stopped"
    assert_not_contains "$LOG" "disable tendpup.timer" "D3: timer must not be disabled"
    assert_not_contains "$LOG" "start tendpup.timer" "D3: timer must not be started"
    assert_not_contains "$LOG" "enable" "D3: timer must not be enabled"
    assert_not_contains "$LOG" "is-active" "D3: fresh install must not query timer state"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "D3: timer should stay inactive after rollback"
    PASS=$((PASS+1))
}

scenario_D4() {
    # Fresh install (no prior binary) with a stale active timer state and a
    # post-stop failure: rollback must leave the timer untouched (active) and
    # remove the new files.
    setup active
    FAKE_RELOAD_EXIT=1 run_install && fail "D4: fresh install with stale active timer should fail when daemon-reload fails"
    [ ! -e "$BIN_DIR/tendpup" ] || fail "D4: new binary must be removed on fresh rollback"
    [ ! -e "$UNIT_DIR/tendpup.service" ] || fail "D4: new service must be removed on fresh rollback"
    [ ! -e "$UNIT_DIR/tendpup.timer" ] || fail "D4: new timer must be removed on fresh rollback"
    assert_contains "$LOG" "daemon-reload" "D4: daemon-reload attempted"
    assert_not_contains "$LOG" "stop tendpup.timer" "D4: timer must not be stopped"
    assert_not_contains "$LOG" "disable tendpup.timer" "D4: timer must not be disabled"
    assert_not_contains "$LOG" "start tendpup.timer" "D4: timer must not be started"
    assert_not_contains "$LOG" "enable" "D4: timer must not be enabled"
    assert_not_contains "$LOG" "is-active" "D4: fresh install must not query timer state"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "D4: timer should remain active (untouched) after rollback"
    PASS=$((PASS+1))
}

scenario_E() {
    setup active
    preinstall_old
    make_bad_binary "$WORK/pkg/tendpup"
    (cd "$WORK/pkg" && sha256sum config.json.example install.sh tendpup tendpup.service tendpup.timer uninstall.sh > SHA256SUMS)
    run_install && fail "E: install should fail for non-executable binary"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "E: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "E: timer must never be stopped"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "E: timer state untouched"
    PASS=$((PASS+1))
}

scenario_F1() {
    setup active
    preinstall_old
    FAKE_UNAME_M=riscv64 run_install && fail "F1: install should fail for unsupported arch"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "F1: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "F1: timer must never be stopped"
    PASS=$((PASS+1))
}

scenario_F2() {
    setup active
    preinstall_old
    echo "tamper" >> "$WORK/pkg/tendpup"
    run_install && fail "F2: install should fail on SHA mismatch"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "F2: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "F2: timer must never be stopped"
    PASS=$((PASS+1))
}

scenario_G() {
    # Fresh install (no prior binary) with a stale active timer state:
    # must leave the timer untouched rather than stop/disable/enable it.
    setup active
    OUT="$(run_install 2>&1)" || fail "G: fresh install with stale active timer exit != 0"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "G: new binary installed"
    assert_contains "$UNIT_DIR/tendpup.service" "tendpup" "G: service installed"
    assert_contains "$LOG" "daemon-reload" "G: daemon-reload ran"
    assert_not_contains "$LOG" "stop tendpup.timer" "G: timer must not be stopped"
    assert_not_contains "$LOG" "disable tendpup.timer" "G: timer must not be disabled"
    assert_not_contains "$LOG" "start tendpup.timer" "G: timer must not be started"
    assert_not_contains "$LOG" "enable" "G: timer must not be enabled on fresh install"
    assert_not_contains "$LOG" "is-active" "G: fresh install must not query timer state"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "G: timer should remain active (untouched)"
    printf '%s' "$OUT" | grep -q "Next steps" || fail "G: Next steps missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "enable --now tendpup.timer" || fail "G: enable instructions missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "enable --now tendpup.timer" || fail "G: enable instructions missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_H() {
    setup active
    preinstall_old
    for arg in --bogus extra; do
        run_install "$arg" >"$WORK/out" 2>"$WORK/err"
        status=$?
        [ "$status" = "2" ] || fail "H: argument $arg exit $status != 2"
        assert_contains "$WORK/err" "usage:" "H: $arg usage must be on stderr"
        [ ! -s "$WORK/out" ] || fail "H: $arg must not write to stdout"
        assert_contains "$BIN_DIR/tendpup" "tendpup old" "H: $arg old binary preserved"
        assert_not_contains "$LOG" "stop tendpup.timer" "H: $arg timer must not be stopped"
        [ "$(cat "$WORK/timer-state")" = "active" ] || fail "H: $arg timer state untouched"
        [ ! -s "$CURL_LOG" ] || fail "H: $arg must not download"
    done
    PASS=$((PASS+1))
}

scenario_I() {
    setup active
    preinstall_old
    # Hold the installer lock in the background (ready-file handshake
    # keeps this deterministic); a concurrent install must refuse.
    ( flock -n 9 || exit 99; : > "$WORK/lock-held"; sleep 5 ) 9>"$BIN_DIR/.tendpup-install.lock" &
    HOLDER=$!
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        [ -e "$WORK/lock-held" ] && break
        sleep 0.1
    done
    [ -e "$WORK/lock-held" ] || fail "I: could not pre-hold installer lock"
    run_install && fail "I: install should fail while installer lock is held"
    kill "$HOLDER" 2>/dev/null || true
    wait "$HOLDER" 2>/dev/null || true
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "I: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "I: timer must never be stopped"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "I: timer state untouched"
    PASS=$((PASS+1))
}

scenario_J() {
    setup inactive
    preinstall_old
    echo active > "$WORK/service-state"
    OUT="$(FAKE_STOP_FAIL=tendpup.service FAKE_STOP_EXIT=1 FAKE_STOP_ERR="stop boom" run_install 2>&1)" && fail "J: install should fail when tendpup.service will not stop"
    printf '%s' "$OUT" | grep -q "tendpup.service" || fail "J: failing unit missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "active" || fail "J: running state missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "stop boom" || fail "J: stop stderr missing (output: $OUT)"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "J: old binary preserved"
    assert_contains "$UNIT_DIR/tendpup.service" "old service" "J: old service preserved"
    PASS=$((PASS+1))
}

scenario_K() {
    setup active
    preinstall_old
    # Manifest omits tendpup.timer: `sha256sum -c` alone would pass,
    # the exact-manifest check must refuse before touching anything.
    (cd "$WORK/pkg" && sha256sum config.json.example install.sh tendpup tendpup.service uninstall.sh > SHA256SUMS)
    run_install && fail "K: install should fail when SHA256SUMS omits a payload"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "K: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "K: timer must never be stopped"
    PASS=$((PASS+1))
}

scenario_L() {
    setup inactive
    prepare_bootstrap
    build_release "$DEFAULT_VERSION" amd64
    OUT="$(run_bootstrap 2>&1)" || fail "L: bootstrap fresh install exit != 0"
    assert_contains "$CURL_LOG" "https://github.com/mareastra/tendpup/releases/download/$DEFAULT_VERSION/tendpup-$DEFAULT_VERSION-linux-amd64.tar.gz" "L: bootstrap downloads default amd64 tarball"
    assert_contains "$CURL_LOG" "https://github.com/mareastra/tendpup/releases/download/$DEFAULT_VERSION/SHA256SUMS" "L: bootstrap downloads release SHA256SUMS"
    assert_contains "$CURL_LOG" "connect-timeout 10 --max-time 120" "L: bootstrap curl has timeouts"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "L: new binary installed"
    assert_contains "$LOG" "daemon-reload" "L: daemon-reload ran"
    assert_not_contains "$LOG" "stop tendpup.timer" "L: timer must not be stopped"
    assert_not_contains "$LOG" "disable tendpup.timer" "L: timer must not be disabled"
    assert_not_contains "$LOG" "start tendpup.timer" "L: timer must not be started"
    assert_not_contains "$LOG" "enable" "L: timer must not be enabled on fresh install"
    assert_not_contains "$LOG" "is-active" "L: fresh install must not query timer state"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "L: timer should stay inactive"
    printf '%s' "$OUT" | grep -q "bootstrapping tendpup $DEFAULT_VERSION (linux-amd64)" || fail "L: bootstrap version/arch not printed (output: $OUT)"
    printf '%s' "$OUT" | grep -q "Next steps" || fail "L: Next steps missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "enable --now tendpup.timer" || fail "L: enable instructions missing (output: $OUT)"
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "L: bootstrap temp dir not cleaned"
    PASS=$((PASS+1))
}

scenario_M() {
    setup active
    preinstall_old
    prepare_bootstrap
    OVERRIDE="v2099.01.02.03"
    build_release "$OVERRIDE" arm64
    OUT="$(cd "$WORK/cwd" && TENDPUP_VERSION="$OVERRIDE" FAKE_UNAME_M=aarch64 sh -s < "$WORK/bootstrap/install.sh" 2>&1)" || fail "M: bootstrap update exit != 0"
    assert_contains "$CURL_LOG" "https://github.com/mareastra/tendpup/releases/download/$OVERRIDE/tendpup-$OVERRIDE-linux-arm64.tar.gz" "M: bootstrap downloads override arm64 tarball"
    assert_contains "$CURL_LOG" "https://github.com/mareastra/tendpup/releases/download/$OVERRIDE/SHA256SUMS" "M: bootstrap downloads override SHA256SUMS"
    assert_not_contains "$CURL_LOG" "$DEFAULT_VERSION" "M: bootstrap must not use default version"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "M: new binary installed"
    assert_contains "$LOG" "stop tendpup.timer" "M: drain stops timer"
    assert_contains "$LOG" "start tendpup.timer" "M: timer restarted after reload"
    assert_not_contains "$LOG" "disable tendpup.timer" "M: timer must not be disabled"
    assert_not_contains "$LOG" "enable" "M: update must not enable timer by default"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "M: timer should be active after update"
    printf '%s' "$OUT" | grep -q "installed (arm64)" || fail "M: arm64 arch not printed (output: $OUT)"
    printf '%s' "$OUT" | grep -q "restarted" || fail "M: restarted status missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "was active" || fail "M: prior active note missing (output: $OUT)"
    if printf '%s' "$OUT" | grep -q "Next steps"; then
        fail "M: Next steps must not be printed on update (output: $OUT)"
    fi
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "M: bootstrap temp dir not cleaned"
    PASS=$((PASS+1))
}


scenario_N() {
    setup active
    preinstall_old
    prepare_bootstrap
    build_release "$DEFAULT_VERSION" amd64
    echo "tamper" >> "$WORK/release/tendpup-$DEFAULT_VERSION-linux-amd64.tar.gz"
    OUT="$(run_bootstrap 2>&1)" && fail "N: bootstrap should fail on checksum mismatch"
    printf '%s' "$OUT" | grep -q "checksum verification failed" || fail "N: checksum failure not reported (output: $OUT)"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "N: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "N: timer must never be stopped"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "N: timer state untouched"
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "N: bootstrap temp dir not cleaned"
    PASS=$((PASS+1))
}

scenario_O() {
    setup inactive
    prepare_bootstrap
    build_release "$DEFAULT_VERSION" amd64
    OUT="$(cd "$WORK/cwd" && FAKE_ID_U=0 sh -s < "$WORK/bootstrap/install.sh" 2>&1)" && fail "O: root bootstrap should fail"
    printf '%s' "$OUT" | grep -q "refusing to run as root" || fail "O: root refusal not reported (output: $OUT)"
    [ ! -s "$CURL_LOG" ] || fail "O: root refusal must happen before any curl call"
    [ ! -e "$BIN_DIR/tendpup" ] || fail "O: nothing installed as root"
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "O: no temp dir created"
    PASS=$((PASS+1))
}

scenario_P() {
    setup inactive
    prepare_bootstrap
    build_release "$DEFAULT_VERSION" amd64
    for arg in --bogus extra; do
        run_bootstrap "$arg" >"$WORK/out" 2>"$WORK/err"
        status=$?
        [ "$status" = "2" ] || fail "P: argument $arg exit $status != 2"
        assert_contains "$WORK/err" "usage:" "P: $arg usage must be on stderr"
        [ ! -s "$WORK/out" ] || fail "P: $arg must not write to stdout"
        [ ! -s "$CURL_LOG" ] || fail "P: $arg must not download"
    done
    OUT="$(cd "$WORK/cwd" && TENDPUP_VERSION=bad sh -s < "$WORK/bootstrap/install.sh" 2>&1)" && fail "P: invalid TENDPUP_VERSION should fail"
    printf '%s' "$OUT" | grep -q "invalid TENDPUP_VERSION" || fail "P: invalid version not reported (output: $OUT)"
    OUT="$(cd "$WORK/cwd" && TENDPUP_VERSION='../v2026.12.20.01' sh -s < "$WORK/bootstrap/install.sh" 2>&1)" && fail "P: path-traversal TENDPUP_VERSION should fail"
    printf '%s' "$OUT" | grep -q "invalid TENDPUP_VERSION" || fail "P: path-traversal version not reported (output: $OUT)"
    OUT="$(cd "$WORK/cwd" && TENDPUP_VERSION='v2026.12.20.01/../../x' sh -s < "$WORK/bootstrap/install.sh" 2>&1)" && fail "P: slash TENDPUP_VERSION should fail"
    printf '%s' "$OUT" | grep -q "invalid TENDPUP_VERSION" || fail "P: slash version not reported (output: $OUT)"
    [ ! -s "$CURL_LOG" ] || fail "P: invalid version must not download"
    PASS=$((PASS+1))
}

scenario_Q() {
    setup active
    preinstall_old
    rm -f "$WORK/pkg/SHA256SUMS"
    OUT="$(run_install 2>&1)" && fail "Q: partial payload install should fail"
    printf '%s' "$OUT" | grep -q "partial payload in" || fail "Q: partial payload not reported (output: $OUT)"
    [ ! -s "$CURL_LOG" ] || fail "Q: partial payload must not bootstrap/download"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "Q: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "Q: timer must never be stopped"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "Q: timer state untouched"
    PASS=$((PASS+1))
}

scenario_R() {
    setup inactive
    prepare_bootstrap
    cp -a "$WORK/pkg/." "$WORK/cwd/"
    build_release "$DEFAULT_VERSION" amd64
    OUT="$(run_bootstrap 2>&1)" || fail "R: piped bootstrap with payload in cwd exit != 0"
    assert_contains "$CURL_LOG" "https://github.com/mareastra/tendpup/releases/download/$DEFAULT_VERSION/tendpup-$DEFAULT_VERSION-linux-amd64.tar.gz" "R: piped invocation must bootstrap despite payload in cwd"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "R: new binary installed"
    assert_contains "$LOG" "daemon-reload" "R: daemon-reload ran"
    assert_not_contains "$LOG" "stop tendpup.timer" "R: timer must not be stopped"
    assert_not_contains "$LOG" "disable tendpup.timer" "R: timer must not be disabled"
    assert_not_contains "$LOG" "start tendpup.timer" "R: timer must not be started"
    assert_not_contains "$LOG" "enable" "R: timer must not be enabled on fresh install"
    assert_not_contains "$LOG" "is-active" "R: fresh install must not query timer state"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "R: timer should stay inactive"
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "R: bootstrap temp dir not cleaned"
    PASS=$((PASS+1))
}

scenario_S() {
    setup active
    preinstall_old
    prepare_bootstrap
    build_release "$DEFAULT_VERSION" amd64
    OUT="$(FAKE_CURL_EXIT=22 run_bootstrap 2>&1)" && fail "S: bootstrap curl failure should fail"
    printf '%s' "$OUT" | grep -q "failed to download" || fail "S: curl failure not reported (output: $OUT)"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "S: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "S: timer must never be stopped"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "S: timer state untouched"
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "S: bootstrap temp dir not cleaned"
    PASS=$((PASS+1))
}

scenario_T() {
    setup inactive
    OUT="$(cd "$WORK/pkg" && sh install.sh 2>&1)" || fail "T: local sh install.sh exit != 0"
    [ ! -s "$CURL_LOG" ] || fail "T: local sh install.sh must not download"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "T: new binary installed"
    assert_contains "$LOG" "daemon-reload" "T: daemon-reload ran"
    assert_not_contains "$LOG" "stop tendpup.timer" "T: timer must not be stopped"
    assert_not_contains "$LOG" "disable tendpup.timer" "T: timer must not be disabled"
    assert_not_contains "$LOG" "start tendpup.timer" "T: timer must not be started"
    assert_not_contains "$LOG" "enable" "T: timer must not be enabled on fresh install"
    assert_not_contains "$LOG" "is-active" "T: fresh install must not query timer state"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "T: timer should stay inactive"
    PASS=$((PASS+1))
}

scenario_U() {
    setup inactive
    prepare_bootstrap
    mkdir -p "$WORK/emptydir"
    cp "$ROOT/install.sh" "$WORK/emptydir/install.sh"
    build_release "$DEFAULT_VERSION" amd64
    OUT="$(cd "$WORK/emptydir" && sh ./install.sh 2>&1)" || fail "U: sh ./install.sh in empty dir exit != 0"
    assert_contains "$CURL_LOG" "https://github.com/mareastra/tendpup/releases/download/$DEFAULT_VERSION/tendpup-$DEFAULT_VERSION-linux-amd64.tar.gz" "U: install.sh with no payload must bootstrap pinned release"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "U: new binary installed"
    assert_contains "$LOG" "daemon-reload" "U: daemon-reload ran"
    assert_not_contains "$LOG" "stop tendpup.timer" "U: timer must not be stopped"
    assert_not_contains "$LOG" "disable tendpup.timer" "U: timer must not be disabled"
    assert_not_contains "$LOG" "start tendpup.timer" "U: timer must not be started"
    assert_not_contains "$LOG" "enable" "U: timer must not be enabled on fresh install"
    assert_not_contains "$LOG" "is-active" "U: fresh install must not query timer state"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "U: timer should stay inactive"
    PASS=$((PASS+1))
}

scenario_V() {
    # Units present but no binary: treated as fresh. Existing units are still
    # backed up/overwritten, timer stays untouched, Next steps printed.
    setup inactive
    echo "# old service" > "$UNIT_DIR/tendpup.service"
    echo "# old timer" > "$UNIT_DIR/tendpup.timer"
    OUT="$(run_install 2>&1)" || fail "V: units-only install exit != 0"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "V: new binary installed"
    assert_not_contains "$UNIT_DIR/tendpup.service" "old service" "V: old service replaced"
    assert_not_contains "$UNIT_DIR/tendpup.timer" "old timer" "V: old timer replaced"
    assert_contains "$LOG" "daemon-reload" "V: daemon-reload ran"
    assert_not_contains "$LOG" "stop tendpup.timer" "V: timer must not be stopped"
    assert_not_contains "$LOG" "disable tendpup.timer" "V: timer must not be disabled"
    assert_not_contains "$LOG" "start tendpup.timer" "V: timer must not be started"
    assert_not_contains "$LOG" "enable" "V: timer must not be enabled on fresh install"
    assert_not_contains "$LOG" "is-active" "V: fresh install must not query timer state"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "V: timer should stay inactive"
    printf '%s' "$OUT" | grep -q "Next steps" || fail "V: Next steps missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "fresh install" || fail "V: fresh install status missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_W() {
    setup activating
    preinstall_old
    OUT="$(run_install 2>&1)" || fail "W: update with activating timer exit != 0"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "W: new binary installed"
    assert_contains "$LOG" "stop tendpup.timer" "W: activating timer drained"
    assert_contains "$LOG" "start tendpup.timer" "W: activating timer treated as active and restarted"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "W: timer should be active after update"
    printf '%s' "$OUT" | grep -q "restarted" || fail "W: restarted status missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_Y() {
    setup inactive
    prepare_bootstrap
    build_release "$DEFAULT_VERSION" amd64
    run_bootstrap_piped "$WORK/bootstrap/install.sh"
    if [ "$PIPED_PRODUCER_STATUS" = "77" ]; then
        echo "SKIP Y: F_SETPIPE_SZ unsupported"
        return 0
    fi
    [ "$PIPED_PRODUCER_STATUS" = "0" ] || fail "Y: producer failed with status $PIPED_PRODUCER_STATUS ($(cat "$WORK/producer.err"))"
    [ "$PIPED_SH_STATUS" = "0" ] || fail "Y: piped bootstrap exit $PIPED_SH_STATUS != 0 ($(cat "$WORK/err"))"
    assert_contains "$CURL_LOG" "https://github.com/mareastra/tendpup/releases/download/$DEFAULT_VERSION/tendpup-$DEFAULT_VERSION-linux-amd64.tar.gz" "Y: piped bootstrap downloads pinned release"
    OUT="$(cat "$WORK/out")"
    printf '%s' "$OUT" | grep -q "tendpup installed" || fail "Y: installed message missing (output: $OUT)"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "Y: new binary installed"
    assert_contains "$LOG" "daemon-reload" "Y: daemon-reload ran"
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "Y: bootstrap temp dir not cleaned"
    PASS=$((PASS+1))
}

scenario_X() {
    for spec in activating:timer activating:service reloading:service deactivating:timer; do
        state="${spec%%:*}"
        unit="${spec##*:}"
        setup inactive
        preinstall_old
        if [ "$unit" = "timer" ]; then
            echo "$state" > "$WORK/timer-state"
        else
            echo "$state" > "$WORK/service-state"
        fi
        OUT="$(FAKE_STOP_FAIL="tendpup.$unit" FAKE_STOP_EXIT=1 FAKE_STOP_ERR="stop boom" run_install 2>&1)" && fail "X: $unit $state should refuse to replace files"
        printf '%s' "$OUT" | grep -q "tendpup.$unit" || fail "X: $unit $state unit missing (output: $OUT)"
        printf '%s' "$OUT" | grep -q "$state" || fail "X: $unit $state state missing (output: $OUT)"
        printf '%s' "$OUT" | grep -q "stop boom" || fail "X: $unit $state stop stderr missing (output: $OUT)"
        assert_contains "$BIN_DIR/tendpup" "tendpup old" "X: $unit $state old binary preserved"
        assert_contains "$UNIT_DIR/tendpup.service" "old service" "X: $unit $state old service preserved"
        assert_contains "$UNIT_DIR/tendpup.timer" "old timer" "X: $unit $state old timer preserved"
    done
    PASS=$((PASS+1))
}

scenario_HOME_INVALID() {
    setup inactive
    preinstall_old
    for mode in unset relative root; do
        case "$mode" in
            unset)
                OUT="$(cd "$WORK/pkg" && env -u HOME ./install.sh 2>&1)" && fail "HOME $mode: install should fail"
                printf '%s' "$OUT" | grep -q "HOME is not set" || fail "HOME $mode: refusal not reported (output: $OUT)"
                ;;
            relative)
                OUT="$(cd "$WORK/pkg" && env HOME=relative ./install.sh 2>&1)" && fail "HOME $mode: install should fail"
                printf '%s' "$OUT" | grep -q "HOME must be an absolute path" || fail "HOME $mode: refusal not reported (output: $OUT)"
                ;;
            root)
                OUT="$(cd "$WORK/pkg" && env HOME=/ ./install.sh 2>&1)" && fail "HOME $mode: install should fail"
                printf '%s' "$OUT" | grep -q "refusing to use HOME=/" || fail "HOME $mode: refusal not reported (output: $OUT)"
                ;;
        esac
        assert_contains "$BIN_DIR/tendpup" "tendpup old" "HOME $mode: old binary preserved"
        assert_contains "$UNIT_DIR/tendpup.service" "old service" "HOME $mode: old service preserved"
        [ ! -s "$LOG" ] || fail "HOME $mode: must not call systemctl"
        [ ! -e "$BIN_DIR/.tendpup-install.lock" ] || fail "HOME $mode: must not create lock"
    done
    prepare_bootstrap
    build_release "$DEFAULT_VERSION" amd64
    OUT="$(cd "$WORK/cwd" && env -u HOME sh -s < "$WORK/bootstrap/install.sh" 2>&1)" && fail "HOME unset bootstrap: should fail"
    [ ! -s "$CURL_LOG" ] || fail "HOME unset bootstrap: must not download"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "HOME unset bootstrap: old binary preserved"
    PASS=$((PASS+1))
}

scenario_UNAME_NOT_LINUX() {
    setup inactive
    preinstall_old
    OUT="$(FAKE_UNAME_S=Darwin run_install 2>&1)" && fail "UNAME: Darwin install should fail"
    printf '%s' "$OUT" | grep -q "unsupported operating system Darwin" || fail "UNAME: Darwin refusal not reported (output: $OUT)"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "UNAME: old binary preserved"
    assert_not_contains "$UNIT_DIR/tendpup.service" "tendpup new" "UNAME: old service preserved"
    [ ! -s "$LOG" ] || fail "UNAME: must not call systemctl"
    [ -z "$(find "$BIN_DIR" -maxdepth 1 \( -name '.tendpup-stage.*' -o -name '.tendpup-backup.*' \) -print)" ] || fail "UNAME: must refuse before staging"
    prepare_bootstrap
    build_release "$DEFAULT_VERSION" amd64
    OUT="$(FAKE_UNAME_S=Darwin run_bootstrap 2>&1)" && fail "UNAME: Darwin bootstrap should fail"
    printf '%s' "$OUT" | grep -q "unsupported operating system Darwin" || fail "UNAME: Darwin bootstrap refusal not reported (output: $OUT)"
    [ ! -s "$CURL_LOG" ] || fail "UNAME: Darwin bootstrap must not download"
    assert_contains "$BIN_DIR/tendpup" "tendpup old" "UNAME: bootstrap old binary preserved"
    PASS=$((PASS+1))
}

scenario_ROLLBACK_CP_FAIL() {
    setup active
    preinstall_old
    REAL_CP="$(command -v cp)"
    cat > "$FAKEBIN/cp" <<EOS
#!/bin/bash
last=""
for arg in "\$@"; do last="\$arg"; done
case "\$last" in
    *.tmp-rollback)
        printf 'partial' > "\$last"
        exit 1
        ;;
esac
exec "$REAL_CP" "\$@"
EOS
    chmod +x "$FAKEBIN/cp"
    OUT="$(FAKE_RELOAD_EXIT=1 run_install 2>&1)" && fail "ROLLBACK_CP: install should fail when daemon-reload fails"
    printf '%s' "$OUT" | grep -q "warning: could not restore" || fail "ROLLBACK_CP: cp failure warning missing (output: $OUT)"
    assert_contains "$BIN_DIR/tendpup" "tendpup new" "ROLLBACK_CP: destination binary preserved"
    assert_not_contains "$BIN_DIR/tendpup" "partial" "ROLLBACK_CP: binary not overwritten with partial tmp"
    assert_not_contains "$UNIT_DIR/tendpup.service" "partial" "ROLLBACK_CP: service not overwritten with partial tmp"
    assert_not_contains "$UNIT_DIR/tendpup.timer" "partial" "ROLLBACK_CP: timer not overwritten with partial tmp"
    [ -z "$(find "$BIN_DIR" "$UNIT_DIR" -name '*.tmp-rollback' -print)" ] || fail "ROLLBACK_CP: tmp-rollback files not cleaned"
    PASS=$((PASS+1))
}

# Table of scenarios: id | banner | function. Banner text is the
# user-visible "=== <id>: <banner> ===" output; keep it stable.
SCENARIOS=(
    "A|fresh install leaves timer untouched|scenario_A"
    "B|update with timer active restarts it|scenario_B"
    "C|update with timer paused leaves it stopped|scenario_C"
    "D|daemon-reload failure rolls back (timer was active)|scenario_D"
    "D2|daemon-reload failure rolls back (timer was paused)|scenario_D2"
    "E|staged binary failing version replaces nothing|scenario_E"
    "F1|unsupported arch replaces nothing|scenario_F1"
    "F2|SHA mismatch replaces nothing|scenario_F2"
    "G|fresh install with stale active timer leaves it untouched|scenario_G"
    "H|any argument exits 2 before touching install|scenario_H"
    "I|installer lock held refuses concurrent install|scenario_I"
    "J|service that will not stop refuses to replace files|scenario_J"
    "K|manifest omitting a payload refuses to install|scenario_K"
    "D3|fresh-install failure removes new files and leaves timer untouched|scenario_D3"
    "D4|fresh-install stale-active failure removes new files and leaves timer active|scenario_D4"
    "L|bootstrap fresh install leaves timer untouched|scenario_L"
    "M|bootstrap update with active timer restarts it|scenario_M"
    "N|bootstrap checksum mismatch refuses and cleans up|scenario_N"
    "O|bootstrap root refusal before any download|scenario_O"
    "P|bootstrap argument and version validation before download|scenario_P"
    "Q|partial payload beside install.sh refuses without bootstrap|scenario_Q"
    "R|piped stdin with payload in cwd still bootstraps|scenario_R"
    "S|bootstrap curl failure preserves old install and cleans up|scenario_S"
    "T|local payload works via sh install.sh|scenario_T"
    "U|sh ./install.sh in empty dir bootstraps pinned release|scenario_U"
    "V|units present without binary treated as fresh|scenario_V"
    "W|update with activating timer treats it as active and restarts|scenario_W"
    "X|running states with stop failure refuse preserving files|scenario_X"
    "Y|piped bootstrap drain lets slow producer finish|scenario_Y"
    "HOME|invalid HOME refused before any mutation|scenario_HOME_INVALID"
    "UNAME|non-Linux uname refused before staging/bootstrap|scenario_UNAME_NOT_LINUX"
    "CPFAIL|rollback cp failure preserves destination and cleans tmp|scenario_ROLLBACK_CP_FAIL"
)
export SCENARIOS

run_scenarios

echo "install_test: all $PASS scenarios passed"
