#!/bin/bash
# SPDX-License-Identifier: MPL-2.0
# testlib.sh — shared bash helpers for the tendpup shell test harnesses.
# Source this file after setting ROOT to the deploy/ directory.

fail() {
    echo "FAIL: $1" >&2
    exit 1
}

assert_contains() {
    grep -qF -- "$2" "$1" || fail "$3 (missing '$2' in $1: $(cat "$1"))"
}

assert_not_contains() {
    if grep -qF -- "$2" "$1"; then
        fail "$3 (unexpected '$2' in $1: $(cat "$1"))"
    fi
}

make_fake_id() {
    # Fake id: honours FAKE_ID_U (default 1000, non-root).
    cat > "$FAKEBIN/id" <<'EOS'
#!/bin/bash
if [ "${1:-}" = "-u" ]; then echo "${FAKE_ID_U:-1000}"; else echo "fake-id $*"; fi
EOS
    chmod +x "$FAKEBIN/id"
}

make_fake_uname() {
    # Fake uname: honours FAKE_UNAME_M and FAKE_UNAME_S.
    cat > "$FAKEBIN/uname" <<'EOS'
#!/bin/bash
if [ "${1:-}" = "-m" ]; then echo "${FAKE_UNAME_M:-x86_64}"; elif [ "${1:-}" = "-s" ]; then echo "${FAKE_UNAME_S:-Linux}"; else echo "fake-uname $*"; fi
EOS
    chmod +x "$FAKEBIN/uname"
}

make_fake_curl() {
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
}

make_fake_systemctl() {
    # Fake systemctl: logs argv to $LOG; is-active reads the per-unit state
    # files (FAKE_TIMER_STATE/FAKE_SERVICE_STATE) and exits 0 for running
    # states (active|activating|reloading|deactivating) and 1 otherwise;
    # daemon-reload honours FAKE_RELOAD_EXIT and FAKE_RELOAD_CHECK_PATH;
    # enable --now, start and stop update the matching state file unless
    # FAKE_STOP_FAIL names the unit or FAKE_STOP_EXIT fails the stop.
    cat > "$FAKEBIN/systemctl" <<'EOS'
#!/bin/bash
echo "systemctl $*" >> "$LOG"
case "$*" in
    *"is-active"*)
        case "$*" in
            *tendpup.timer*) STATE="$(cat "$FAKE_TIMER_STATE")";;
            *tendpup.service*) STATE="$(cat "$FAKE_SERVICE_STATE")";;
            *) STATE="inactive";;
        esac
        echo "$STATE"
        case "$STATE" in
            active|activating|reloading|deactivating) exit 0 ;;
        esac
        exit 1
        ;;
    *"daemon-reload"*)
        if [ -n "${FAKE_RELOAD_CHECK_PATH:-}" ]; then
            if [ -e "$FAKE_RELOAD_CHECK_PATH" ]; then
                echo "reload mirror exists" >> "$LOG"
            else
                echo "reload mirror absent" >> "$LOG"
            fi
        fi
        exit "${FAKE_RELOAD_EXIT:-0}" ;;
    *"enable --now"*)
        case "$*" in
            *tendpup.timer*) echo active > "$FAKE_TIMER_STATE";;
            *) ;;
        esac
        ;;
    *" start "*)
        case "$*" in
            *tendpup.service*) echo active > "$FAKE_SERVICE_STATE";;
            *tendpup.timer*) echo active > "$FAKE_TIMER_STATE";;
            *) ;;
        esac
        ;;
    *" stop "*)
        if [ -n "${FAKE_STOP_EXIT:-}" ] && [ "${FAKE_STOP_EXIT:-0}" != "0" ]; then
            echo "${FAKE_STOP_ERR:-fake systemctl: stop failed}" >&2
            exit "$FAKE_STOP_EXIT"
        fi
        STOP_FAILED=0
        case "$*" in
            *tendpup.service*)
                if [ "${FAKE_STOP_FAIL:-}" = "tendpup.service" ]; then STOP_FAILED=1; else echo inactive > "$FAKE_SERVICE_STATE"; fi;;
            *tendpup.timer*)
                if [ "${FAKE_STOP_FAIL:-}" = "tendpup.timer" ]; then STOP_FAILED=1; else echo inactive > "$FAKE_TIMER_STATE"; fi;;
            *) ;;
        esac
        if [ "$STOP_FAILED" = "1" ]; then
            echo "${FAKE_STOP_ERR:-fake systemctl: stop failed}" >&2
            exit 1
        fi
        ;;
    *" disable "*)
        ;;
esac
exit 0
EOS
    chmod +x "$FAKEBIN/systemctl"
}

init_test_env() {
    # $1 = name of the keep-temp-root environment variable to honour.
    KEEP_ENV="${1:-}"
    export PASS=0
    BASE_PATH="$PATH"
    TEMP_ROOT="$(mktemp -d)"
    trap 'if [ -n "${KEEP_ENV:-}" ] && [ "${!KEEP_ENV:-0}" = "1" ]; then echo "kept $TEMP_ROOT" >&2; else rm -rf "$TEMP_ROOT"; fi' EXIT
    SCN=0
}

setup_scenario() {
    # $1 = initial timer state (default inactive); sets WORK, HOME_DIR,
    # BIN_DIR, UNIT_DIR, FAKEBIN, LOG, CURL_LOG, FAKE_TIMER_STATE,
    # FAKE_SERVICE_STATE and the fake commands on PATH.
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
    FAKE_TIMER_STATE="$WORK/${FAKE_TIMER_STATE_NAME:-timer-state}"
    FAKE_SERVICE_STATE="$WORK/${FAKE_SERVICE_STATE_NAME:-service-state}"
    echo "${1:-inactive}" > "$FAKE_TIMER_STATE"
    echo inactive > "$FAKE_SERVICE_STATE"
    export HOME="$HOME_DIR" PATH="$FAKEBIN:$BASE_PATH" WORK LOG CURL_LOG TMPDIR
    export FAKE_TIMER_STATE FAKE_SERVICE_STATE
    make_fake_systemctl
    make_fake_uname
    make_fake_id
    make_fake_curl
    export FAKE_RELOAD_EXIT=0 FAKE_UNAME_M=x86_64 FAKE_UNAME_S=Linux
}

run_scenarios() {
    local row id banner fn
    for row in "${SCENARIOS[@]}"; do
        IFS='|' read -r id banner fn <<< "$row"
        echo "=== $id: $banner ==="
        "$fn"
    done
}
