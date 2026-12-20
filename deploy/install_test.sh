#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
# install_test.sh — shell test harness for deploy/install.sh.
#
# Uses a fake HOME, fake `systemctl`, `uname`, `curl` and `id` on PATH,
# and a fake `tendpup` binary, so no real systemd/user manager is
# touched.
# Cases from the SCENARIOS table below (id, banner, scenario function):
#   A. Fresh install, timer previously inactive  -> binary+units installed, timer stopped+disabled, Next steps printed.
#   A2. Fresh install --enable                     -> timer enabled+started, config/sync Next steps printed.
#   B. Update, timer previously active (default)   -> timer stopped+disabled, Next steps printed.
#   B2. Update, timer previously active --enable   -> timer enabled+started.
#   C. Update, timer previously paused/inactive    -> timer stopped+disabled, optional Next steps printed.
#   D. Post-stop failure (daemon-reload fails)   -> previous binary+units restored, timer prior state restored.
#   E. Staged binary fails `version`             -> nothing replaced, timer never stopped.
#   F. Unsupported arch / SHA mismatch           -> nothing replaced, timer never stopped.
#   G. Fresh install with stale active timer     -> binary+units installed, timer stopped+disabled, no enable, instructions printed.
#   H. Unknown argument (--bogus, removed --no-start) -> exits 2, old binary preserved, timer untouched, no download.
#   I. Installer lock held by another process    -> refuse, nothing replaced, timer never stopped.
#   J. tendpup.service will not stop (active)   -> drain check refuses to replace files.
#   K. SHA256SUMS omits a payload                -> exact-manifest check refuses, nothing replaced.
#   D3. Fresh-install post-stop failure          -> new files removed, timer stopped+disabled.
#   D4. Fresh-install stale-active post-stop failure -> new files removed, timer stopped+disabled (not started).
#   L. Bootstrap fresh install via `sh -s`       -> downloads default archive+manifest, installs, timer not enabled, instructions printed, temp cleaned.
#   M. Bootstrap update with TENDPUP_VERSION + aarch64 (default) -> override arm64 URLs, args pass through, timer stopped+disabled, Next steps, temp cleaned.
#   M2. Bootstrap --enable passthrough            -> enable --now logged, timer active, temp cleaned.
#   N. Bootstrap checksum mismatch                -> refuses, old binary preserved, timer untouched, temp cleaned.
#   O. Bootstrap as root                          -> refuses before any download.
#   P. Bootstrap --help/unknown arg/invalid version -> exits before any download.
#   Q. Partial payload beside install.sh            -> refuses, no bootstrap/download.
#   R. Piped stdin with full payload in cwd         -> still bootstraps (not local mode).
#   S. Bootstrap curl failure                       -> refuses, old install preserved, temp cleaned.
#   T. Local install via `sh install.sh`            -> installs without downloading.
#   U. `sh ./install.sh` in empty dir               -> bootstraps pinned release.
#   W. Legacy quadletward active install + fresh tendpup bootstrap (default) -> legacy untouched (timer still active), config/state preserved, Next steps printed, tendpup timer stopped.
#   W2. Legacy quadletward active install + --remove-legacy -> legacy removed, config/state preserved, tendpup timer stopped.
#   X. Legacy quadletward active + --remove-legacy + tendpup daemon-reload failure -> rollback restores legacy timer active, legacy files intact, tendpup removed.
#   Y. Legacy quadletward service will not stop (active) with --remove-legacy -> drain check refuses, tendpup not installed, legacy files/timer preserved.
# Exit non-zero on the first failed assertion. One temp root holds a
# per-scenario subdir; an EXIT trap removes it (set
# TENDPUP_INSTALL_TEST_KEEP=1 to preserve it for inspection).
set -u

ROOT="$(cd "$(dirname "$0")" && pwd)"
PASS=0
BASE_PATH="$PATH"
TEMP_ROOT="$(mktemp -d)"
trap 'if [ "${TENDPUP_INSTALL_TEST_KEEP:-0}" = "1" ]; then echo "kept $TEMP_ROOT" >&2; else rm -rf "$TEMP_ROOT"; fi' EXIT
SCN=0

DEFAULT_VERSION="$(sed -n "s/^VERSION=\"\${TENDPUP_VERSION:-\(.*\)}\"\$/\\1/p" "$ROOT/install.sh")"
if [ -z "$DEFAULT_VERSION" ]; then
    echo "could not extract default VERSION from deploy/install.sh" >&2
    exit 1
fi
# Regression lock for the default pin: update this literal (and deploy/install.sh)
# when bumping VERSION for a release, per the README release checklist.
EXPECTED_DEFAULT_VERSION="v2026.12.20.04"
if [ "$DEFAULT_VERSION" != "$EXPECTED_DEFAULT_VERSION" ]; then
    echo "deploy/install.sh default VERSION ($DEFAULT_VERSION) != EXPECTED_DEFAULT_VERSION ($EXPECTED_DEFAULT_VERSION); update deploy/install_test.sh when bumping the pin" >&2
    exit 1
fi
if [ ! -r "$ROOT/../README.md" ]; then
    echo "README.md missing or unreadable at $ROOT/../README.md" >&2
    exit 1
fi
README_TAGS="$(grep -oE '\bv[0-9]{4}\.[0-9]{2}\.[0-9]{2}\.[0-9]{2}\b' "$ROOT/../README.md" | sort -u || true)"
if [ -n "$README_TAGS" ]; then
    echo "README.md must not contain digit-form release tags (found: $(printf '%s' "$README_TAGS" | tr '\n' ' ')); remove literal tags and use vYYYY.MM.DD.NN" >&2
    exit 1
fi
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
    CURL_LOG="$WORK/curl.log"
    mkdir -p "$BIN_DIR" "$UNIT_DIR" "$FAKEBIN" "$WORK/pkg" "$WORK/tmp"
    : > "$LOG"
    : > "$CURL_LOG"
    TMPDIR="$WORK/tmp"
    echo "${1:-inactive}" > "$WORK/timer-state"
    echo inactive > "$WORK/service-state"
    echo inactive > "$WORK/legacy-timer-state"
    echo inactive > "$WORK/legacy-service-state"

    # Fake systemctl: logs argv; is-active reads per-unit state files
    # (timer-state/service-state for tendpup, legacy-timer-state/
    # legacy-service-state for quadletward); daemon-reload honours
    # FAKE_RELOAD_EXIT; start/stop/enable update the relevant state file.
    # FAKE_SERVICE_STUCK=1 leaves tendpup.service active across `stop`
    # (drain-failure scenario J).
    cat > "$FAKEBIN/systemctl" <<'EOS'
#!/bin/bash
echo "systemctl $*" >> "$LOG"
case "$*" in
    *"is-active"*)
        case "$*" in
            *tendpup.service*) STATE="$(cat "$WORK/service-state")";;
            *quadletward.service*) STATE="$(cat "$WORK/legacy-service-state")";;
            *quadletward.timer*) STATE="$(cat "$WORK/legacy-timer-state")";;
            *) STATE="$(cat "$WORK/timer-state")";;
        esac
        echo "$STATE"; [ "$STATE" = "active" ];;
    *"daemon-reload"*) exit ${FAKE_RELOAD_EXIT:-0};;
    *"enable --now"*)
        case "$*" in
            *quadletward.timer*) echo active > "$WORK/legacy-timer-state";;
            *) echo active > "$WORK/timer-state";;
        esac;;
    *" start "*)
        case "$*" in
            *tendpup.service*) echo active > "$WORK/service-state";;
            *quadletward.service*) echo active > "$WORK/legacy-service-state";;
            *quadletward.timer*) echo active > "$WORK/legacy-timer-state";;
            *) echo active > "$WORK/timer-state";;
        esac;;
    *" stop "*)
        case "$*" in
            *tendpup.service*)
                [ "${FAKE_SERVICE_STUCK:-0}" = "1" ] || echo inactive > "$WORK/service-state";;
            *quadletward.service*)
                [ "${FAKE_LEGACY_SERVICE_STUCK:-0}" = "1" ] || echo inactive > "$WORK/legacy-service-state";;
            *quadletward.timer*) echo inactive > "$WORK/legacy-timer-state";;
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

    # Fake id: honours FAKE_ID_U (default 1000, non-root).
    cat > "$FAKEBIN/id" <<'EOS'
#!/bin/bash
if [ "${1:-}" = "-u" ]; then echo "${FAKE_ID_U:-1000}"; else echo "fake-id $*"; fi
EOS
    chmod +x "$FAKEBIN/id"

    # Fake curl: logs argv to $CURL_LOG, parses -o <path> and URL,
    # serves the basename from $WORK/release/. FAKE_CURL_EXIT forces failure.
    cat > "$FAKEBIN/curl" <<'EOS'
#!/bin/bash
echo "curl $*" >> "$CURL_LOG"
out=""
url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o)
            shift
            out="${1:-}"
            ;;
        --connect-timeout|--max-time)
            shift
            ;;
        http://*|https://*)
            url="$1"
            ;;
    esac
    shift
done
if [ -n "${FAKE_CURL_EXIT:-}" ] && [ "$FAKE_CURL_EXIT" != "0" ]; then
    exit "$FAKE_CURL_EXIT"
fi
if [ -z "$out" ] || [ -z "$url" ]; then
    echo "fake curl: expected -o <path> and URL" >&2
    exit 2
fi
src="$WORK/release/$(basename "$url")"
if [ ! -f "$src" ]; then
    echo "fake curl: missing fixture $src" >&2
    exit 22
fi
cp "$src" "$out"
EOS
    chmod +x "$FAKEBIN/curl"

    # Package dir mimicking the release tarball contents. The checksum
    # fixture mirrors `make release`: all five payload files are summed.
    cp "$ROOT/install.sh" "$WORK/pkg/install.sh"
    cp "$ROOT/uninstall.sh" "$WORK/pkg/uninstall.sh"
    cp "$ROOT/systemd/tendpup.service" "$WORK/pkg/tendpup.service"
    cp "$ROOT/systemd/tendpup.timer" "$WORK/pkg/tendpup.timer"
    cp "$ROOT/config.json.example" "$WORK/pkg/config.json.example"
    make_binary "$WORK/pkg/tendpup" "new"
    (cd "$WORK/pkg" && sha256sum config.json.example install.sh tendpup tendpup.service tendpup.timer uninstall.sh > SHA256SUMS)

    # Reset fake PATH from the saved base (never accumulate prepends).
    export HOME="$HOME_DIR" PATH="$FAKEBIN:$BASE_PATH" WORK LOG CURL_LOG TMPDIR
    export FAKE_RELOAD_EXIT=0 FAKE_UNAME_M=x86_64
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
    make_binary "$BIN_DIR/tendpup" "old"
    echo "# old service" > "$UNIT_DIR/tendpup.service"
    echo "# old timer" > "$UNIT_DIR/tendpup.timer"
}

preinstall_legacy() {
    make_binary "$BIN_DIR/quadletward" "legacy"
    echo "# legacy service" > "$UNIT_DIR/quadletward.service"
    echo "# legacy timer" > "$UNIT_DIR/quadletward.timer"
    mkdir -p "$HOME_DIR/.config/containers/systemd/quadletward/group"
    echo "[Container]" > "$HOME_DIR/.config/containers/systemd/quadletward/group/web.container"
    mkdir -p "$HOME_DIR/.config/quadletward" "$HOME_DIR/.local/state/quadletward"
    echo '{"repo":"legacy","root":"bundles"}' > "$HOME_DIR/.config/quadletward/config.json"
    echo state > "$HOME_DIR/.local/state/quadletward/groups.json"
}

scenario_A() {
    setup inactive
    OUT="$(run_install 2>&1)" || fail "A: fresh install exit != 0"
    [ ! -s "$CURL_LOG" ] || fail "A: local install must not download"
    assert_content "$BIN_DIR/tendpup" "tendpup new" "A: new binary installed"
    assert_content "$UNIT_DIR/tendpup.service" "tendpup" "A: service installed"
    assert_contains "$LOG" "daemon-reload" "A: daemon-reload ran"
    assert_contains "$LOG" "disable tendpup.timer" "A: timer disabled"
    assert_not_contains "$LOG" "enable --now tendpup.timer" "A: timer must not be enabled"
    assert_not_contains "$LOG" "systemctl --user enable" "A: timer must not be enabled"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "A: timer should be inactive"
    printf '%s' "$OUT" | grep -q "Next steps" || fail "A: Next steps missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "config.json.example" || fail "A: config guidance missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "enable --now tendpup.timer" || fail "A: enable instructions missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_A2() {
    setup inactive
    OUT="$(run_install --enable 2>&1)" || fail "A2: fresh --enable exit != 0"
    [ ! -s "$CURL_LOG" ] || fail "A2: local install must not download"
    assert_content "$BIN_DIR/tendpup" "tendpup new" "A2: new binary installed"
    assert_content "$UNIT_DIR/tendpup.service" "tendpup" "A2: service installed"
    assert_contains "$LOG" "enable --now tendpup.timer" "A2: timer enabled"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "A2: timer should be active"
    printf '%s' "$OUT" | grep -q "timer enabled" || fail "A2: enabled message missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "Next steps" || fail "A2: Next steps missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "config.json" || fail "A2: config guidance missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "tendpup sync" || fail "A2: sync guidance missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_B() {
    setup active
    preinstall_old
    OUT="$(run_install 2>&1)" || fail "B: update exit != 0"
    assert_content "$BIN_DIR/tendpup" "tendpup new" "B: new binary installed"
    assert_not_contains "$LOG" "enable --now tendpup.timer" "B: timer must not be enabled by default"
    assert_contains "$LOG" "disable tendpup.timer" "B: timer disabled"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "B: timer should be stopped and disabled"
    printf '%s' "$OUT" | grep -q "Next steps" || fail "B: Next steps missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "enable --now tendpup.timer" || fail "B: enable next step missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "was active" || fail "B: prior active note missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_B2() {
    setup active
    preinstall_old
    run_install --enable || fail "B2: update --enable exit != 0"
    assert_content "$BIN_DIR/tendpup" "tendpup new" "B2: new binary installed"
    assert_contains "$LOG" "enable --now tendpup.timer" "B2: timer enabled"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "B2: timer should be active"
    PASS=$((PASS+1))
}

scenario_C() {
    setup inactive
    preinstall_old
    OUT="$(run_install 2>&1)" || fail "C: update exit != 0"
    assert_content "$BIN_DIR/tendpup" "tendpup new" "C: new binary installed"
    assert_contains "$LOG" "disable tendpup.timer" "C: timer disabled"
    assert_not_contains "$LOG" "enable --now tendpup.timer" "C: timer must not be enabled"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "C: timer should stay inactive"
    printf '%s' "$OUT" | grep -q "Next steps" || fail "C: Next steps missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "optional" || fail "C: optional next step note missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_D() {
    setup active
    preinstall_old
    FAKE_RELOAD_EXIT=1 run_install && fail "D: install should fail when daemon-reload fails"
    assert_content "$BIN_DIR/tendpup" "tendpup old" "D: old binary restored"
    assert_content "$UNIT_DIR/tendpup.service" "old service" "D: old service restored"
    assert_content "$UNIT_DIR/tendpup.timer" "old timer" "D: old timer restored"
    assert_contains "$LOG" "start tendpup.timer" "D: timer restored to active"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "D: timer should be active after rollback"
    PASS=$((PASS+1))
}

scenario_D2() {
    setup inactive
    preinstall_old
    FAKE_RELOAD_EXIT=1 run_install && fail "D2: install should fail"
    assert_content "$BIN_DIR/tendpup" "tendpup old" "D2: old binary restored"
    assert_not_contains "$LOG" "enable --now tendpup.timer" "D2: timer must not be enabled on rollback"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "D2: timer should stay inactive after rollback"
    PASS=$((PASS+1))
}

scenario_D3() {
    setup inactive
    FAKE_RELOAD_EXIT=1 run_install && fail "D3: fresh install should fail when daemon-reload fails"
    [ ! -e "$BIN_DIR/tendpup" ] || fail "D3: new binary must be removed on fresh rollback"
    [ ! -e "$UNIT_DIR/tendpup.service" ] || fail "D3: new service must be removed on fresh rollback"
    [ ! -e "$UNIT_DIR/tendpup.timer" ] || fail "D3: new timer must be removed on fresh rollback"
    assert_contains "$LOG" "disable tendpup.timer" "D3: timer must be disabled on fresh rollback"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "D3: timer should stay inactive after rollback"
    PASS=$((PASS+1))
}

scenario_D4() {
    # Fresh install (no prior payload) with a stale active timer state and a
    # post-stop failure: rollback must stop+disable, never start the timer,
    # and remove the new files.
    setup active
    FAKE_RELOAD_EXIT=1 run_install && fail "D4: fresh install with stale active timer should fail when daemon-reload fails"
    [ ! -e "$BIN_DIR/tendpup" ] || fail "D4: new binary must be removed on fresh rollback"
    [ ! -e "$UNIT_DIR/tendpup.service" ] || fail "D4: new service must be removed on fresh rollback"
    [ ! -e "$UNIT_DIR/tendpup.timer" ] || fail "D4: new timer must be removed on fresh rollback"
    assert_contains "$LOG" "disable tendpup.timer" "D4: timer must be disabled on fresh rollback"
    assert_not_contains "$LOG" "start tendpup.timer" "D4: timer must not be started on fresh rollback"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "D4: timer should end inactive after rollback"
    PASS=$((PASS+1))
}

scenario_E() {
    setup active
    preinstall_old
    make_bad_binary "$WORK/pkg/tendpup"
    (cd "$WORK/pkg" && sha256sum config.json.example install.sh tendpup tendpup.service tendpup.timer uninstall.sh > SHA256SUMS)
    run_install && fail "E: install should fail for non-executable binary"
    assert_content "$BIN_DIR/tendpup" "tendpup old" "E: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "E: timer must never be stopped"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "E: timer state untouched"
    PASS=$((PASS+1))
}

scenario_F1() {
    setup active
    preinstall_old
    FAKE_UNAME_M=riscv64 run_install && fail "F1: install should fail for unsupported arch"
    assert_content "$BIN_DIR/tendpup" "tendpup old" "F1: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "F1: timer must never be stopped"
    PASS=$((PASS+1))
}

scenario_F2() {
    setup active
    preinstall_old
    echo "tamper" >> "$WORK/pkg/tendpup"
    run_install && fail "F2: install should fail on SHA mismatch"
    assert_content "$BIN_DIR/tendpup" "tendpup old" "F2: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "F2: timer must never be stopped"
    PASS=$((PASS+1))
}

scenario_G() {
    # Fresh install (no prior payload) with a stale active timer state:
    # must stop and disable it rather than enable it.
    setup active
    OUT="$(run_install 2>&1)" || fail "G: fresh install with stale active timer exit != 0"
    assert_content "$BIN_DIR/tendpup" "tendpup new" "G: new binary installed"
    assert_content "$UNIT_DIR/tendpup.service" "tendpup" "G: service installed"
    assert_contains "$LOG" "daemon-reload" "G: daemon-reload ran"
    assert_contains "$LOG" "stop tendpup.timer" "G: stale timer stopped"
    assert_contains "$LOG" "disable tendpup.timer" "G: stale timer disabled"
    assert_not_contains "$LOG" "enable --now tendpup.timer" "G: timer must not be enabled on fresh install"
    assert_not_contains "$LOG" "systemctl --user enable" "G: timer must not be enabled on fresh install"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "G: timer should be inactive"
    printf '%s' "$OUT" | grep -q "enable --now tendpup.timer" || fail "G: enable instructions missing (output: $OUT)"
    PASS=$((PASS+1))
}

scenario_H() {
    setup active
    preinstall_old
    run_install --bogus >/dev/null 2>&1
    status=$?
    [ "$status" = "2" ] || fail "H: unknown argument exit $status != 2"
    assert_content "$BIN_DIR/tendpup" "tendpup old" "H: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "H: timer must not be stopped"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "H: timer state untouched"
    [ ! -s "$CURL_LOG" ] || fail "H: unknown argument must not download"
    # Regression lock: the removed --no-start flag must still be rejected as
    # an unknown argument before any download or install work.
    run_install --no-start >/dev/null 2>&1
    status=$?
    [ "$status" = "2" ] || fail "H: removed --no-start exit $status != 2"
    assert_content "$BIN_DIR/tendpup" "tendpup old" "H: old binary preserved after --no-start"
    assert_not_contains "$LOG" "stop tendpup.timer" "H: timer must not be stopped by --no-start"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "H: timer state untouched after --no-start"
    [ ! -s "$CURL_LOG" ] || fail "H: --no-start must not download"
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
    assert_content "$BIN_DIR/tendpup" "tendpup old" "I: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "I: timer must never be stopped"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "I: timer state untouched"
    PASS=$((PASS+1))
}

scenario_J() {
    setup inactive
    preinstall_old
    echo active > "$WORK/service-state"
    FAKE_SERVICE_STUCK=1 run_install && fail "J: install should fail when tendpup.service will not stop"
    assert_content "$BIN_DIR/tendpup" "tendpup old" "J: old binary preserved"
    assert_content "$UNIT_DIR/tendpup.service" "old service" "J: old service preserved"
    PASS=$((PASS+1))
}

scenario_K() {
    setup active
    preinstall_old
    # Manifest omits tendpup.timer: `sha256sum -c` alone would pass,
    # the exact-manifest check must refuse before touching anything.
    (cd "$WORK/pkg" && sha256sum config.json.example install.sh tendpup tendpup.service uninstall.sh > SHA256SUMS)
    run_install && fail "K: install should fail when SHA256SUMS omits a payload"
    assert_content "$BIN_DIR/tendpup" "tendpup old" "K: old binary preserved"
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
    assert_content "$BIN_DIR/tendpup" "tendpup new" "L: new binary installed"
    assert_not_contains "$LOG" "enable --now tendpup.timer" "L: timer must not be enabled on fresh install"
    assert_not_contains "$LOG" "systemctl --user enable" "L: timer must not be enabled on fresh install"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "L: timer should stay inactive"
    printf '%s' "$OUT" | grep -q "bootstrapping tendpup $DEFAULT_VERSION (linux-amd64)" || fail "L: bootstrap version/arch not printed (output: $OUT)"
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
    assert_content "$BIN_DIR/tendpup" "tendpup new" "M: new binary installed"
    assert_not_contains "$LOG" "enable --now tendpup.timer" "M: update must not enable timer by default"
    assert_contains "$LOG" "disable tendpup.timer" "M: timer disabled"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "M: timer should be stopped and disabled"
    printf '%s' "$OUT" | grep -q "installed (arm64)" || fail "M: arm64 arch not printed (output: $OUT)"
    printf '%s' "$OUT" | grep -q "Next steps" || fail "M: Next steps missing (output: $OUT)"
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "M: bootstrap temp dir not cleaned"
    PASS=$((PASS+1))
}

scenario_M2() {
    setup active
    preinstall_old
    prepare_bootstrap
    build_release "$DEFAULT_VERSION" amd64
    OUT="$(run_bootstrap --enable 2>&1)" || fail "M2: bootstrap --enable exit != 0"
    assert_contains "$CURL_LOG" "https://github.com/mareastra/tendpup/releases/download/$DEFAULT_VERSION/tendpup-$DEFAULT_VERSION-linux-amd64.tar.gz" "M2: bootstrap downloads default tarball"
    assert_content "$BIN_DIR/tendpup" "tendpup new" "M2: new binary installed"
    assert_contains "$LOG" "enable --now tendpup.timer" "M2: --enable passed through to staged child"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "M2: timer should be active"
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "M2: bootstrap temp dir not cleaned"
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
    assert_content "$BIN_DIR/tendpup" "tendpup old" "N: old binary preserved"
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
    OUT="$(run_bootstrap --help 2>&1)" || fail "P: --help exit != 0"
    printf '%s' "$OUT" | grep -q "usage:" || fail "P: --help usage missing (output: $OUT)"
    [ ! -s "$CURL_LOG" ] || fail "P: --help must not download"
    OUT="$(run_bootstrap --bogus 2>&1)"
    status=$?
    [ "$status" = "2" ] || fail "P: unknown argument exit $status != 2"
    printf '%s' "$OUT" | grep -q -- "--no-start was removed" || fail "P: unknown argument message missing removed --no-start note (output: $OUT)"
    [ ! -s "$CURL_LOG" ] || fail "P: unknown argument must not download"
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
    assert_content "$BIN_DIR/tendpup" "tendpup old" "Q: old binary preserved"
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
    assert_content "$BIN_DIR/tendpup" "tendpup new" "R: new binary installed"
    assert_not_contains "$LOG" "enable --now tendpup.timer" "R: timer must not be enabled on fresh install"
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
    assert_content "$BIN_DIR/tendpup" "tendpup old" "S: old binary preserved"
    assert_not_contains "$LOG" "stop tendpup.timer" "S: timer must never be stopped"
    [ "$(cat "$WORK/timer-state")" = "active" ] || fail "S: timer state untouched"
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "S: bootstrap temp dir not cleaned"
    PASS=$((PASS+1))
}

scenario_T() {
    setup inactive
    OUT="$(cd "$WORK/pkg" && sh install.sh 2>&1)" || fail "T: local sh install.sh exit != 0"
    [ ! -s "$CURL_LOG" ] || fail "T: local sh install.sh must not download"
    assert_content "$BIN_DIR/tendpup" "tendpup new" "T: new binary installed"
    assert_not_contains "$LOG" "systemctl --user enable" "T: timer must not be enabled on fresh install"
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
    assert_content "$BIN_DIR/tendpup" "tendpup new" "U: new binary installed"
    assert_not_contains "$LOG" "systemctl --user enable" "U: timer must not be enabled on fresh install"
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "U: bootstrap temp dir not cleaned"
    PASS=$((PASS+1))
}
scenario_W() {
    # Legacy active timer + binary + units + mirror, fresh tendpup bootstrap
    # with default flags: legacy install is left untouched and removal
    # commands are printed; legacy config/state preserved; tendpup timer
    # stopped and disabled.
    setup inactive
    preinstall_legacy
    echo active > "$WORK/legacy-timer-state"
    prepare_bootstrap
    build_release "$DEFAULT_VERSION" amd64
    OUT="$(run_bootstrap 2>&1)" || fail "W: fresh bootstrap with legacy install exit != 0"
    assert_content "$BIN_DIR/tendpup" "tendpup new" "W: new binary installed"
    assert_content "$UNIT_DIR/tendpup.service" "tendpup" "W: new service installed"
    [ -e "$BIN_DIR/quadletward" ] || fail "W: legacy binary must be left untouched by default"
    [ -e "$UNIT_DIR/quadletward.service" ] || fail "W: legacy service must be left untouched by default"
    [ -e "$UNIT_DIR/quadletward.timer" ] || fail "W: legacy timer must be left untouched by default"
    [ -e "$HOME_DIR/.config/containers/systemd/quadletward" ] || fail "W: legacy mirror must be left untouched by default"
    [ -f "$HOME_DIR/.config/quadletward/config.json" ] || fail "W: legacy config dir must be preserved"
    [ -f "$HOME_DIR/.local/state/quadletward/groups.json" ] || fail "W: legacy state dir must be preserved"
    [ "$(cat "$WORK/legacy-timer-state")" = "active" ] || fail "W: legacy timer should stay active"
    assert_not_contains "$LOG" "stop quadletward.timer" "W: legacy timer must not be stopped by default"
    assert_not_contains "$LOG" "disable quadletward.timer" "W: legacy timer must not be disabled by default"
    printf '%s' "$OUT" | grep -q "Legacy quadletward installation detected and left untouched" || fail "W: legacy untouched notice missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "Next steps (optional, to remove legacy quadletward files)" || fail "W: legacy next steps missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "disable --now quadletward.timer" || fail "W: legacy disable command missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "rm -f $BIN_DIR/quadletward" || fail "W: legacy rm command missing (output: $OUT)"
    printf '%s' "$OUT" | grep -q "enable --now tendpup.timer" || fail "W: tendpup enable next step missing (output: $OUT)"
    assert_not_contains "$LOG" "enable --now tendpup.timer" "W: fresh tendpup timer must not be enabled"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "W: fresh tendpup timer should stay inactive"
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "W: bootstrap temp dir not cleaned"
    PASS=$((PASS+1))
}

scenario_W2() {
    # Legacy active install + --remove-legacy: legacy files removed after
    # success, legacy config/state preserved, tendpup timer stopped by default.
    setup inactive
    preinstall_legacy
    echo active > "$WORK/legacy-timer-state"
    prepare_bootstrap
    build_release "$DEFAULT_VERSION" amd64
    run_bootstrap --remove-legacy >/dev/null 2>&1 || fail "W2: bootstrap --remove-legacy exit != 0"
    assert_content "$BIN_DIR/tendpup" "tendpup new" "W2: new binary installed"
    [ ! -e "$BIN_DIR/quadletward" ] || fail "W2: legacy binary must be removed"
    [ ! -e "$UNIT_DIR/quadletward.service" ] || fail "W2: legacy service must be removed"
    [ ! -e "$UNIT_DIR/quadletward.timer" ] || fail "W2: legacy timer must be removed"
    [ ! -e "$HOME_DIR/.config/containers/systemd/quadletward" ] || fail "W2: legacy mirror must be removed"
    [ -f "$HOME_DIR/.config/quadletward/config.json" ] || fail "W2: legacy config dir must be preserved"
    [ -f "$HOME_DIR/.local/state/quadletward/groups.json" ] || fail "W2: legacy state dir must be preserved"
    assert_contains "$LOG" "disable quadletward.timer" "W2: legacy timer disabled"
    [ "$(cat "$WORK/legacy-timer-state")" = "inactive" ] || fail "W2: legacy timer should be inactive"
    assert_not_contains "$LOG" "enable --now tendpup.timer" "W2: tendpup timer must not be enabled by default"
    [ "$(cat "$WORK/timer-state")" = "inactive" ] || fail "W2: tendpup timer should stay inactive"
    [ -z "$(ls -A "$WORK/tmp")" ] || fail "W2: bootstrap temp dir not cleaned"
    PASS=$((PASS+1))
}

scenario_X() {
    # Legacy active timer + tendpup post-stop failure: rollback restores the
    # legacy timer active, leaves legacy files intact and removes tendpup.
    setup inactive
    preinstall_legacy
    echo active > "$WORK/legacy-timer-state"
    FAKE_RELOAD_EXIT=1 run_install --remove-legacy && fail "X: install should fail when daemon-reload fails"
    [ ! -e "$BIN_DIR/tendpup" ] || fail "X: new tendpup binary must be removed on rollback"
    [ ! -e "$UNIT_DIR/tendpup.service" ] || fail "X: new tendpup service must be removed on rollback"
    [ ! -e "$UNIT_DIR/tendpup.timer" ] || fail "X: new tendpup timer must be removed on rollback"
    assert_content "$BIN_DIR/quadletward" "tendpup legacy" "X: legacy binary intact"
    assert_content "$UNIT_DIR/quadletward.service" "legacy service" "X: legacy service intact"
    assert_content "$UNIT_DIR/quadletward.timer" "legacy timer" "X: legacy timer intact"
    [ -e "$HOME_DIR/.config/containers/systemd/quadletward/group/web.container" ] || fail "X: legacy mirror intact"
    [ -f "$HOME_DIR/.config/quadletward/config.json" ] || fail "X: legacy config preserved"
    assert_contains "$LOG" "start quadletward.timer" "X: legacy timer restored to active"
    [ "$(cat "$WORK/legacy-timer-state")" = "active" ] || fail "X: legacy timer should be active after rollback"
    PASS=$((PASS+1))
}

scenario_Y() {
    # Legacy active service + timer: legacy drain check refuses to replace
    # files; tendpup is not installed and legacy state is preserved.
    setup inactive
    preinstall_legacy
    echo active > "$WORK/legacy-service-state"
    echo active > "$WORK/legacy-timer-state"
    FAKE_LEGACY_SERVICE_STUCK=1 run_install --remove-legacy && fail "Y: install should fail when legacy quadletward.service will not stop"
    [ ! -e "$BIN_DIR/tendpup" ] || fail "Y: tendpup binary must not be installed"
    [ ! -e "$UNIT_DIR/tendpup.service" ] || fail "Y: tendpup service must not be installed"
    [ ! -e "$UNIT_DIR/tendpup.timer" ] || fail "Y: tendpup timer must not be installed"
    assert_content "$BIN_DIR/quadletward" "tendpup legacy" "Y: legacy binary preserved"
    assert_content "$UNIT_DIR/quadletward.service" "legacy service" "Y: legacy service preserved"
    assert_content "$UNIT_DIR/quadletward.timer" "legacy timer" "Y: legacy timer preserved"
    [ -e "$HOME_DIR/.config/containers/systemd/quadletward/group/web.container" ] || fail "Y: legacy mirror intact"
    [ "$(cat "$WORK/legacy-timer-state")" = "active" ] || fail "Y: legacy timer should be active after rollback"
    PASS=$((PASS+1))
}

# Table of scenarios: id | banner | function. Banner text is the
# user-visible "=== <id>: <banner> ===" output; keep it stable.
SCENARIOS=(
    "A|fresh install leaves timer stopped and disabled|scenario_A"
    "A2|fresh install --enable enables and starts timer|scenario_A2"
    "B|update with timer active stops and disables by default|scenario_B"
    "B2|update with timer active and --enable enables timer|scenario_B2"
    "C|update with timer paused stops and disables by default|scenario_C"
    "D|daemon-reload failure rolls back (timer was active)|scenario_D"
    "D2|daemon-reload failure rolls back (timer was paused)|scenario_D2"
    "E|staged binary failing version replaces nothing|scenario_E"
    "F1|unsupported arch replaces nothing|scenario_F1"
    "F2|SHA mismatch replaces nothing|scenario_F2"
    "G|fresh install with stale active timer stops and disables it|scenario_G"
    "H|unknown argument exits 2 before touching install|scenario_H"
    "I|installer lock held refuses concurrent install|scenario_I"
    "J|service that will not stop refuses to replace files|scenario_J"
    "K|manifest omitting a payload refuses to install|scenario_K"
    "D3|fresh-install failure removes new files and disables timer|scenario_D3"
    "D4|fresh-install stale-active failure removes new files and disables timer|scenario_D4"
    "L|bootstrap fresh install via sh -s|scenario_L"
    "M|bootstrap update honours TENDPUP_VERSION and arm64|scenario_M"
    "M2|bootstrap --enable passes through to staged child|scenario_M2"
    "N|bootstrap checksum mismatch refuses and cleans up|scenario_N"
    "O|bootstrap root refusal before any download|scenario_O"
    "P|bootstrap argument and version validation before download|scenario_P"
    "Q|partial payload beside install.sh refuses without bootstrap|scenario_Q"
    "R|piped stdin with payload in cwd still bootstraps|scenario_R"
    "S|bootstrap curl failure preserves old install and cleans up|scenario_S"
    "T|local payload works via sh install.sh|scenario_T"
    "U|sh ./install.sh in empty dir bootstraps pinned release|scenario_U"
    "W|legacy active install is left untouched by default|scenario_W"
    "W2|legacy active install is removed with --remove-legacy|scenario_W2"
    "X|legacy active install is preserved on tendpup rollback|scenario_X"
    "Y|stuck legacy service refuses to install tendpup|scenario_Y"
)

for row in "${SCENARIOS[@]}"; do
    IFS='|' read -r id banner fn <<< "$row"
    echo "=== $id: $banner ==="
    "$fn"
done

echo "install_test: all $PASS scenarios passed"
