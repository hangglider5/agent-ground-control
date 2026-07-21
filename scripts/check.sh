#!/bin/bash

set -euo pipefail
umask 077

SCRIPT_DIRECTORY="$(cd "$(dirname "$0")" && pwd -P)"
REPOSITORY_ROOT="$(cd "$SCRIPT_DIRECTORY/.." && pwd -P)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

ARTIFACT_DIRECTORY="$REPOSITORY_ROOT/artifacts/release"
PERFORMANCE_JSON="$ARTIFACT_DIRECTORY/performance.json"
NETWORK_AUDIT="$ARTIFACT_DIRECTORY/network-audit.txt"
IDLE_METHOD="Packaged App and agentd, Demo Lab stopped, 5-second warmup, ps sampled once per second"
PERFORMANCE_LOG="$(/usr/bin/mktemp /private/tmp/agc-performance-tests.XXXXXX)"
DMG_MOUNT="$(/usr/bin/mktemp -d /private/tmp/agc-dmg-mount.XXXXXX)"
DMG_ATTACHED=0
IDLE_APP_PID=""
IDLE_APP_PROCESS_IDENTITY=""
IDLE_DAEMON_PID=""
IDLE_DAEMON_PROCESS_IDENTITY=""
IDLE_DATA_ROOT=""
IDLE_SOCKET=""
IDLE_SOCKET_IDENTITY=""

process_txt_identity() {
    local pid="$1"
    /usr/sbin/lsof -a -p "$pid" -d txt -F fDin 2>/dev/null \
        | /usr/bin/awk '
            /^ftxt$/ {
                if (found) exit
                found = 1
                next
            }
            found && /^D/ { device = substr($0, 2); next }
            found && /^i/ { inode = substr($0, 2); next }
            found && /^n/ {
                path = substr($0, 2)
                if (device != "" && inode != "" && path != "") {
                    print device ":" inode "|" path
                }
                exit
            }
        '
}

capture_owned_process_identity() {
    local pid="$1"
    local expected_executable="$2"
    local ppid
    local start
    local state
    local txt_identity
    local txt_path

    for _ in {1..100}; do
        state="$(/bin/ps -o state= -p "$pid" 2>/dev/null | /usr/bin/awk '{print $1}')"
        [ -n "$state" ] || return 1
        if [[ "$state" != Z* ]]; then
            ppid="$(/bin/ps -o ppid= -p "$pid" 2>/dev/null | /usr/bin/awk '{print $1}')"
            start="$(/bin/ps -o lstart= -p "$pid" 2>/dev/null \
                | /usr/bin/awk '{$1=$1; print}')"
            txt_identity="$(process_txt_identity "$pid")"
            txt_path="${txt_identity#*|}"
            if [ "$ppid" = "$$" ] \
                && [ -n "$start" ] \
                && [ -n "$txt_identity" ] \
                && [ "$txt_path" = "$expected_executable" ]
            then
                /usr/bin/printf '%s|%s\n' "$start" "$txt_identity"
                return 0
            fi
        fi
        /bin/sleep 0.01
    done
    return 1
}

owned_process_status() {
    local pid="$1"
    local recorded_identity="$2"
    local ppid
    local start
    local state
    local txt_identity

    state="$(/bin/ps -o state= -p "$pid" 2>/dev/null | /usr/bin/awk '{print $1}')"
    if [ -z "$state" ] || [[ "$state" == Z* ]]; then
        return 1
    fi
    ppid="$(/bin/ps -o ppid= -p "$pid" 2>/dev/null | /usr/bin/awk '{print $1}')"
    if [ "$ppid" != "$$" ]; then
        state="$(/bin/ps -o state= -p "$pid" 2>/dev/null \
            | /usr/bin/awk '{print $1}')"
        if [ -z "$state" ] || [[ "$state" == Z* ]]; then
            return 1
        fi
        return 2
    fi
    start="$(/bin/ps -o lstart= -p "$pid" 2>/dev/null \
        | /usr/bin/awk '{$1=$1; print}')"
    txt_identity="$(process_txt_identity "$pid")"
    if [ -z "$recorded_identity" ] \
        || [ "$start|$txt_identity" != "$recorded_identity" ]
    then
        state="$(/bin/ps -o state= -p "$pid" 2>/dev/null \
            | /usr/bin/awk '{print $1}')"
        if [ -z "$state" ] || [[ "$state" == Z* ]]; then
            return 1
        fi
        return 2
    fi
    return 0
}

post_signal_identity_status() {
    local recorded_identity="$1"
    local current_ppid="$2"
    local current_start="$3"
    local current_txt_identity="$4"
    local recorded_start="${recorded_identity%%|*}"
    local recorded_txt_identity="${recorded_identity#*|}"

    [ -n "$recorded_identity" ] \
        && [ "$recorded_start" != "$recorded_identity" ] \
        && [ -n "$recorded_txt_identity" ] \
        && [ "$current_ppid" = "$$" ] \
        && [ -n "$current_start" ] \
        && [ "$current_start" = "$recorded_start" ] \
        || return 2
    if [ -n "$current_txt_identity" ] \
        && [ "$current_txt_identity" != "$recorded_txt_identity" ]
    then
        return 2
    fi
    return 0
}

post_signal_owned_process_status() {
    local pid="$1"
    local recorded_identity="$2"
    local ppid
    local start
    local state
    local status
    local txt_identity

    state="$(/bin/ps -o state= -p "$pid" 2>/dev/null | /usr/bin/awk '{print $1}')"
    if [ -z "$state" ] || [[ "$state" == Z* ]]; then
        return 1
    fi
    ppid="$(/bin/ps -o ppid= -p "$pid" 2>/dev/null | /usr/bin/awk '{print $1}')"
    start="$(/bin/ps -o lstart= -p "$pid" 2>/dev/null \
        | /usr/bin/awk '{$1=$1; print}')"
    txt_identity="$(process_txt_identity "$pid")"
    if post_signal_identity_status \
        "$recorded_identity" "$ppid" "$start" "$txt_identity"
    then
        status=0
    else
        status=$?
    fi
    if [ "$status" -ne 0 ]; then
        state="$(/bin/ps -o state= -p "$pid" 2>/dev/null \
            | /usr/bin/awk '{print $1}')"
        if [ -z "$state" ] || [[ "$state" == Z* ]]; then
            return 1
        fi
        return 2
    fi
    return 0
}

wait_for_owned_process() {
    local pid="$1"
    local recorded_identity="$2"
    local label="$3"
    local status
    for _ in {1..100}; do
        if post_signal_owned_process_status "$pid" "$recorded_identity"; then
            status=0
        else
            status=$?
        fi
        if [ "$status" -eq 1 ]; then
            wait "$pid" 2>/dev/null || true
            return 0
        fi
        if [ "$status" -ne 0 ]; then
            echo "release gate cleanup refused changed $label identity for PID $pid" >&2
            return 1
        fi
        /bin/sleep 0.05
    done
    echo "release gate cleanup timed out waiting for owned $label PID $pid" >&2
    return 1
}

terminate_owned_process() {
    local pid="$1"
    local recorded_identity="$2"
    local label="$3"
    local status

    if owned_process_status "$pid" "$recorded_identity"; then
        status=0
    else
        status=$?
    fi
    if [ "$status" -eq 1 ]; then
        wait "$pid" 2>/dev/null || true
        return 0
    fi
    if [ "$status" -ne 0 ]; then
        echo "release gate cleanup refused unowned or changed $label PID $pid" >&2
        return 1
    fi
    # macOS does not expose a pidfd-style process handle here. This exact
    # pre-signal revalidation narrows PID-reuse risk, but PID lookup plus kill
    # is still best effort and cannot provide an atomic handle guarantee.
    /bin/kill -TERM "$pid" >/dev/null 2>&1 \
        || {
            echo "release gate cleanup could not TERM owned $label PID $pid" >&2
            return 1
        }
    wait_for_owned_process "$pid" "$recorded_identity" "$label"
}

cleanup_idle_runtime() {
    local cleanup_failed=0
    local current_socket_identity=""

    if [ -n "$IDLE_APP_PID" ]; then
        if terminate_owned_process \
            "$IDLE_APP_PID" "$IDLE_APP_PROCESS_IDENTITY" "App"
        then
            IDLE_APP_PID=""
            IDLE_APP_PROCESS_IDENTITY=""
        else
            cleanup_failed=1
        fi
    elif [ -n "$IDLE_APP_PROCESS_IDENTITY" ]; then
        cleanup_failed=1
    fi
    if [ -n "$IDLE_DAEMON_PID" ]; then
        if terminate_owned_process \
            "$IDLE_DAEMON_PID" "$IDLE_DAEMON_PROCESS_IDENTITY" "agentd"
        then
            IDLE_DAEMON_PID=""
            IDLE_DAEMON_PROCESS_IDENTITY=""
        else
            cleanup_failed=1
        fi
    elif [ -n "$IDLE_DAEMON_PROCESS_IDENTITY" ]; then
        cleanup_failed=1
    fi
    if [ "$cleanup_failed" -ne 0 ]; then
        echo "release gate cleanup preserved runtime ownership after process cleanup failure" >&2
        return 1
    fi

    if [ -n "$IDLE_SOCKET" ] && [ -S "$IDLE_SOCKET" ]; then
        current_socket_identity="$(/usr/bin/stat -f '%d:%i' "$IDLE_SOCKET" 2>/dev/null || true)"
        if [ -n "$IDLE_SOCKET_IDENTITY" ] \
            && [ "$current_socket_identity" = "$IDLE_SOCKET_IDENTITY" ]
        then
            /bin/rm -f "$IDLE_SOCKET"
        else
            echo "release gate cleanup refused changed Unix socket $IDLE_SOCKET" >&2
            return 1
        fi
    fi
    IDLE_SOCKET=""
    IDLE_SOCKET_IDENTITY=""

    if [ -n "$IDLE_DATA_ROOT" ]; then
        case "$IDLE_DATA_ROOT" in
            /private/tmp/agc-release-idle.* | /private/tmp/agc-idle-interrupt.*)
                /bin/rm -rf "$IDLE_DATA_ROOT"
                ;;
            *)
                echo "release gate cleanup refused unexpected root $IDLE_DATA_ROOT" >&2
                return 1
                ;;
        esac
    fi
    IDLE_DATA_ROOT=""
    return 0
}

cleanup() {
    local status=$?
    trap - EXIT HUP INT TERM
    if ! cleanup_idle_runtime; then
        echo "release gate cleanup failed for an owned idle runtime" >&2
        if [ "$status" -eq 0 ]; then status=1; fi
    fi
    if [ "$DMG_ATTACHED" -eq 1 ]; then
        /usr/bin/hdiutil detach -quiet "$DMG_MOUNT" >/dev/null 2>&1 || true
    fi
    /bin/rm -f "$PERFORMANCE_LOG"
    /bin/rmdir "$DMG_MOUNT" >/dev/null 2>&1 || true
    exit "$status"
}

trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
    echo "release gate failed: $*" >&2
    exit 1
}

RG="$(command -v rg || true)"
[ -x "$RG" ] || fail "ripgrep is required"

require_equal() {
    local actual="$1"
    local expected="$2"
    local label="$3"
    [ "$actual" = "$expected" ] || fail "$label: expected '$expected', got '$actual'"
}

require_mode() {
    local path="$1"
    local expected="$2"
    require_equal "$(/usr/bin/stat -f%Lp "$path")" "$expected" "mode for $path"
}

metric_from_log() {
    local name="$1"
    /usr/bin/awk -F= -v metric="$name" \
        '$1 == "AGC_METRIC " metric { value=$2 } END { if (value == "") exit 1; print value }' \
        "$PERFORMANCE_LOG"
}

json_metric() {
    /usr/bin/plutil -extract "$1" raw -o - "$PERFORMANCE_JSON"
}

assert_less_than() {
    local actual="$1"
    local limit="$2"
    local label="$3"
    /usr/bin/awk -v actual="$actual" -v limit="$limit" \
        'BEGIN { exit !(actual + 0 < limit + 0) }' \
        || fail "$label: $actual is not below $limit"
}

measure_idle_if_needed() {
    local app="$REPOSITORY_ROOT/dist/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
    local daemon="$REPOSITORY_ROOT/dist/Agent Ground Control.app/Contents/Resources/agentd"
    IDLE_APP_SHA256="$(/usr/bin/shasum -a 256 "$app" | /usr/bin/awk '{print $1}')"
    IDLE_AGENTD_SHA256="$(/usr/bin/shasum -a 256 "$daemon" | /usr/bin/awk '{print $1}')"

    if [ -f "$PERFORMANCE_JSON" ] \
        && /usr/bin/jq -e \
            --arg method "$IDLE_METHOD" \
            --arg app_sha256 "$IDLE_APP_SHA256" \
            --arg agentd_sha256 "$IDLE_AGENTD_SHA256" \
            '
                .schema_version == 1
                and .status == "PASS"
                and .idle_method == $method
                and .idle_app_sha256 == $app_sha256
                and .idle_agentd_sha256 == $agentd_sha256
                and (.idle_measured_at | type) == "string"
                and (.idle_sample_count | type) == "number"
                and .idle_sample_count >= 300
                and (.app_average_idle_cpu_percent | type) == "number"
                and (.app_max_idle_cpu_percent | type) == "number"
                and (.agentd_average_idle_cpu_percent | type) == "number"
                and (.agentd_max_idle_cpu_percent | type) == "number"
                and (.app_average_idle_rss_bytes | type) == "number"
                and (.agentd_average_idle_rss_bytes | type) == "number"
                and (.combined_max_idle_rss_bytes | type) == "number"
            ' "$PERFORMANCE_JSON" >/dev/null
    then
        IDLE_MEASURED_AT="$(json_metric idle_measured_at)"
        APP_AVERAGE_CPU="$(json_metric app_average_idle_cpu_percent)"
        APP_MAX_CPU="$(json_metric app_max_idle_cpu_percent)"
        DAEMON_AVERAGE_CPU="$(json_metric agentd_average_idle_cpu_percent)"
        DAEMON_MAX_CPU="$(json_metric agentd_max_idle_cpu_percent)"
        APP_AVERAGE_RSS="$(json_metric app_average_idle_rss_bytes)"
        DAEMON_AVERAGE_RSS="$(json_metric agentd_average_idle_rss_bytes)"
        COMBINED_MAX_RSS="$(json_metric combined_max_idle_rss_bytes)"
        IDLE_SAMPLE_COUNT="$(json_metric idle_sample_count)"
        return
    fi

    local runtime="${TMPDIR%/}/agent-ground-control-$(/usr/bin/id -u)"
    local socket="$runtime/agentd.sock"
    local data_root
    local samples

    [ ! -S "$socket" ] \
        || fail "idle measurement NOT_RUN: a live daemon already owns $socket"
    data_root="$(/usr/bin/mktemp -d /private/tmp/agc-release-idle.XXXXXX)"
    IDLE_DATA_ROOT="$data_root"
    IDLE_SOCKET="$socket"
    samples="$data_root/samples.tsv"

    "$daemon" --foreground --data-dir "$data_root/data" \
        >"$data_root/daemon.log" 2>&1 &
    IDLE_DAEMON_PID=$!
    IDLE_DAEMON_PROCESS_IDENTITY="$(
        capture_owned_process_identity "$IDLE_DAEMON_PID" "$daemon"
    )" || fail "idle measurement NOT_RUN: daemon process identity was not captured"
    for _ in {1..100}; do
        [ -S "$socket" ] && break
        /bin/sleep 0.05
    done
    if [ ! -S "$socket" ]; then
        fail "idle measurement NOT_RUN: daemon socket did not become ready"
    fi
    IDLE_SOCKET_IDENTITY="$(/usr/bin/stat -f '%d:%i' "$socket")"
    "$app" >"$data_root/app.log" 2>&1 &
    IDLE_APP_PID=$!
    IDLE_APP_PROCESS_IDENTITY="$(
        capture_owned_process_identity "$IDLE_APP_PID" "$app"
    )" || fail "idle measurement NOT_RUN: App process identity was not captured"
    /bin/sleep 5
    if ! /bin/kill -0 "$IDLE_APP_PID" 2>/dev/null \
        || ! /bin/kill -0 "$IDLE_DAEMON_PID" 2>/dev/null
    then
        fail "idle measurement NOT_RUN: packaged App or daemon exited during warmup"
    fi

    printf 'sample\tapp_cpu\tapp_rss_kib\tdaemon_cpu\tdaemon_rss_kib\n' >"$samples"
    for sample in {1..300}; do
        local app_values
        local daemon_values
        app_values="$(/bin/ps -o %cpu=,rss= -p "$IDLE_APP_PID")"
        daemon_values="$(/bin/ps -o %cpu=,rss= -p "$IDLE_DAEMON_PID")"
        [ -n "$app_values" ] && [ -n "$daemon_values" ] \
            || fail "idle measurement stopped before 300 samples"
        printf '%s\t%s\t%s\t%s\t%s\n' \
            "$sample" \
            "$(printf '%s\n' "$app_values" | /usr/bin/awk '{print $1}')" \
            "$(printf '%s\n' "$app_values" | /usr/bin/awk '{print $2}')" \
            "$(printf '%s\n' "$daemon_values" | /usr/bin/awk '{print $1}')" \
            "$(printf '%s\n' "$daemon_values" | /usr/bin/awk '{print $2}')" \
            >>"$samples"
        /bin/sleep 1
    done

    IDLE_MEASURED_AT="$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)"
    IDLE_SAMPLE_COUNT=300
    read -r APP_AVERAGE_CPU APP_MAX_CPU DAEMON_AVERAGE_CPU DAEMON_MAX_CPU \
        APP_AVERAGE_RSS DAEMON_AVERAGE_RSS COMBINED_MAX_RSS < <(
        /usr/bin/awk '
            NR > 1 {
                app_cpu += $2
                daemon_cpu += $4
                app_rss += $3
                daemon_rss += $5
                combined = ($3 + $5) * 1024
                if ($2 > app_cpu_max) app_cpu_max = $2
                if ($4 > daemon_cpu_max) daemon_cpu_max = $4
                if (combined > combined_max) combined_max = combined
                count++
            }
            END {
                printf "%.6f %.6f %.6f %.6f %.0f %.0f %.0f\n",
                    app_cpu / count, app_cpu_max,
                    daemon_cpu / count, daemon_cpu_max,
                    app_rss / count * 1024, daemon_rss / count * 1024, combined_max
            }
        ' "$samples"
    )
    cleanup_idle_runtime || fail "owned idle runtime did not stop cleanly"
    [ ! -S "$socket" ] || fail "packaged daemon socket remains after idle measurement"
}

run_idle_cleanup_self_test() {
    local app="$REPOSITORY_ROOT/dist/Agent Ground Control.app/Contents/MacOS/GroundControlApp"
    local daemon="$REPOSITORY_ROOT/dist/Agent Ground Control.app/Contents/Resources/agentd"
    local runtime="${TMPDIR%/}/agent-ground-control-$(/usr/bin/id -u)"
    local socket="$runtime/agentd.sock"

    [ ! -S "$socket" ] || fail "idle cleanup self-test requires an unused daemon socket"
    IDLE_DATA_ROOT="$(/usr/bin/mktemp -d /private/tmp/agc-idle-interrupt.XXXXXX)"
    IDLE_SOCKET="$socket"
    "$daemon" --foreground --data-dir "$IDLE_DATA_ROOT/data" \
        >"$IDLE_DATA_ROOT/daemon.log" 2>&1 &
    IDLE_DAEMON_PID=$!
    IDLE_DAEMON_PROCESS_IDENTITY="$(
        capture_owned_process_identity "$IDLE_DAEMON_PID" "$daemon"
    )" || fail "idle cleanup self-test daemon identity was not captured"
    for _ in {1..100}; do
        [ -S "$socket" ] && break
        /bin/sleep 0.05
    done
    [ -S "$socket" ] || fail "idle cleanup self-test daemon did not become ready"
    IDLE_SOCKET_IDENTITY="$(/usr/bin/stat -f '%d:%i' "$socket")"
    "$app" >"$IDLE_DATA_ROOT/app.log" 2>&1 &
    IDLE_APP_PID=$!
    IDLE_APP_PROCESS_IDENTITY="$(
        capture_owned_process_identity "$IDLE_APP_PID" "$app"
    )" || fail "idle cleanup self-test App identity was not captured"
    /bin/sleep 0.2
    echo "IDLE_SELF_TEST root=$IDLE_DATA_ROOT app_pid=$IDLE_APP_PID daemon_pid=$IDLE_DAEMON_PID"
    /bin/kill -TERM "$$"
    fail "idle cleanup self-test TERM was not delivered"
}

idle_cleanup_harness_output_is_clean() {
    local output="$1"

    ! /usr/bin/grep -q '^release gate cleanup ' "$output"
}

run_idle_cleanup_harness_self_test() {
    local app_pid
    local child_status
    local daemon_pid
    local output="$PERFORMANCE_LOG"
    local root
    local runtime="${TMPDIR%/}/agent-ground-control-$(/usr/bin/id -u)"
    local self_test_line
    local self_test_line_count
    local state

    if /usr/bin/env \
        -u AGC_CHECK_IDLE_CLEANUP_HARNESS_SELF_TEST \
        -u AGC_CHECK_IDLE_PID_REUSE_SELF_TEST \
        -u AGC_CHECK_IDLE_EXIT_RACE_SELF_TEST \
        -u AGC_CHECK_IDLE_POST_SIGNAL_IDENTITY_SELF_TEST \
        -u AGC_CHECK_IDLE_TIMEOUT_SELF_TEST \
        -u AGC_CHECK_IDLE_CLEANUP_PREFIX_SELF_TEST \
        AGC_CHECK_IDLE_CLEANUP_SELF_TEST=1 \
        "$SCRIPT_DIRECTORY/check.sh" >"$output" 2>&1
    then
        child_status=0
    else
        child_status=$?
    fi
    /bin/cat "$output"
    [ "$child_status" -eq 143 ] \
        || fail "idle cleanup harness expected nested exit 143, got $child_status"
    if ! idle_cleanup_harness_output_is_clean "$output"; then
        fail "idle cleanup harness observed a nested cleanup error"
    fi

    self_test_line_count="$(
        /usr/bin/grep -c '^IDLE_SELF_TEST root=' "$output" || true
    )"
    [ "$self_test_line_count" -eq 1 ] \
        || fail "idle cleanup harness expected one nested identity line"
    self_test_line="$(
        /usr/bin/grep '^IDLE_SELF_TEST root=' "$output" || true
    )"
    root="${self_test_line#IDLE_SELF_TEST root=}"
    root="${root%% app_pid=*}"
    app_pid="${self_test_line#* app_pid=}"
    app_pid="${app_pid%% daemon_pid=*}"
    daemon_pid="${self_test_line##* daemon_pid=}"

    case "$root" in
        /private/tmp/agc-idle-interrupt.*) ;;
        *) fail "idle cleanup harness parsed an unexpected root" ;;
    esac
    [[ "$app_pid" =~ ^[0-9]+$ ]] \
        || fail "idle cleanup harness parsed an invalid App PID"
    [[ "$daemon_pid" =~ ^[0-9]+$ ]] \
        || fail "idle cleanup harness parsed an invalid agentd PID"

    state="$(/bin/ps -o state= -p "$app_pid" 2>/dev/null \
        | /usr/bin/awk '{print $1}' || true)"
    [ -z "$state" ] \
        || fail "idle cleanup harness found the nested App PID"
    state="$(/bin/ps -o state= -p "$daemon_pid" 2>/dev/null \
        | /usr/bin/awk '{print $1}' || true)"
    [ -z "$state" ] \
        || fail "idle cleanup harness found the nested agentd PID"
    [ ! -e "$root" ] \
        || fail "idle cleanup harness found the nested data root"
    [ ! -e "$runtime/agentd.sock" ] \
        || fail "idle cleanup harness found the nested Unix socket"

    echo "IDLE_CLEANUP_HARNESS_SELF_TEST PASS root=$root app_pid=$app_pid daemon_pid=$daemon_pid"
}

run_idle_cleanup_prefix_self_test() {
    local output="$PERFORMANCE_LOG"

    /usr/bin/printf '%s\n' \
        'IDLE_SELF_TEST root=/private/tmp/agc-idle-interrupt.example app_pid=1 daemon_pid=2' \
        'release gate cleanup future unenumerated failure' >"$output"
    if idle_cleanup_harness_output_is_clean "$output"; then
        fail "idle cleanup prefix self-test accepted a cleanup error"
    fi
    echo "IDLE_CLEANUP_PREFIX_SELF_TEST PASS"
}

run_idle_pid_reuse_self_test() {
    local pid_file
    local helper_pid
    local unrelated_pid

    pid_file="$(/usr/bin/mktemp /private/tmp/agc-idle-unrelated-pid.XXXXXX)"
    /bin/sh -c '/bin/sleep 30 & echo "$!" >"$1"; wait' sh "$pid_file" &
    helper_pid=$!
    for _ in {1..100}; do
        [ -s "$pid_file" ] && break
        /bin/sleep 0.01
    done
    unrelated_pid="$(/bin/cat "$pid_file")"
    IDLE_APP_PID="$unrelated_pid"
    IDLE_APP_PROCESS_IDENTITY="intentionally-mismatched"

    if cleanup_idle_runtime; then
        fail "idle PID-reuse self-test accepted an unrelated process"
    fi
    /bin/kill -0 "$unrelated_pid" 2>/dev/null \
        || fail "idle PID-reuse self-test signaled an unrelated process"

    IDLE_APP_PID=""
    IDLE_APP_PROCESS_IDENTITY=""
    /bin/kill -TERM "$unrelated_pid" >/dev/null 2>&1 || true
    wait "$helper_pid" 2>/dev/null || true
    /bin/rm -f "$pid_file"
    echo "IDLE_PID_REUSE_SELF_TEST PASS unrelated_pid=$unrelated_pid"
}

run_idle_exit_race_self_test() {
    local continue_pid
    local owned_pid
    local owned_identity
    local state

    /bin/sleep 30 &
    owned_pid=$!
    owned_identity="$(
        capture_owned_process_identity "$owned_pid" "/bin/sleep"
    )" || fail "idle exit-race self-test process identity was not captured"

    /bin/kill -STOP "$owned_pid"
    for _ in {1..100}; do
        state="$(/bin/ps -o state= -p "$owned_pid" 2>/dev/null \
            | /usr/bin/awk '{print $1}')"
        [[ "$state" == T* ]] && break
        /bin/sleep 0.01
    done
    [[ "$state" == T* ]] \
        || fail "idle exit-race self-test process did not stop"
    /bin/kill -TERM "$owned_pid"

    process_txt_identity() {
        return 0
    }
    (
        /bin/sleep 0.2
        /bin/kill -CONT "$owned_pid" 2>/dev/null || true
    ) &
    continue_pid=$!

    if ! wait_for_owned_process \
        "$owned_pid" "$owned_identity" "exit-race self-test"
    then
        /bin/kill -CONT "$owned_pid" 2>/dev/null || true
        wait "$continue_pid" 2>/dev/null || true
        wait "$owned_pid" 2>/dev/null || true
        fail "idle exit-race self-test rejected missing teardown txt identity"
    fi
    wait "$continue_pid" 2>/dev/null || true
    echo "IDLE_EXIT_RACE_SELF_TEST PASS owned_pid=$owned_pid"
}

run_idle_post_signal_identity_self_test() {
    local changed_start="Mon Jan  1 00:00:01 2001"
    local expected_txt="0x1000011:42|/tmp/expected-agentd"
    local recorded_start="Mon Jan  1 00:00:00 2001"
    local recorded_identity="$recorded_start|$expected_txt"
    local status

    post_signal_identity_status \
        "$recorded_identity" "$$" "$recorded_start" "" \
        || fail "post-signal identity self-test rejected missing txt"
    post_signal_identity_status \
        "$recorded_identity" "$$" "$recorded_start" "$expected_txt" \
        || fail "post-signal identity self-test rejected exact txt"

    if post_signal_identity_status \
        "$recorded_identity" "$(( $$ + 1 ))" "$recorded_start" ""
    then
        status=0
    else
        status=$?
    fi
    [ "$status" -eq 2 ] \
        || fail "post-signal identity self-test accepted changed ppid"

    if post_signal_identity_status \
        "$recorded_identity" "$$" "$changed_start" ""
    then
        status=0
    else
        status=$?
    fi
    [ "$status" -eq 2 ] \
        || fail "post-signal identity self-test accepted changed lstart"

    if post_signal_identity_status \
        "$recorded_identity" "$$" "$recorded_start" \
        "0x1000011:43|/tmp/changed-agentd"
    then
        status=0
    else
        status=$?
    fi
    [ "$status" -eq 2 ] \
        || fail "post-signal identity self-test accepted changed txt"

    echo "IDLE_POST_SIGNAL_IDENTITY_SELF_TEST PASS"
}

run_idle_timeout_self_test() {
    local owned_pid
    local owned_root
    local owned_socket

    owned_root="$(/usr/bin/mktemp -d /private/tmp/agc-idle-interrupt.XXXXXX)"
    owned_socket="$owned_root/owned.sock"
    IDLE_DATA_ROOT="$owned_root"
    IDLE_SOCKET="$owned_socket"
    /bin/sh -c 'trap "" TERM; exec /usr/bin/nc -lU "$1"' sh "$owned_socket" &
    IDLE_DAEMON_PID=$!
    owned_pid="$IDLE_DAEMON_PID"
    IDLE_DAEMON_PROCESS_IDENTITY="$(
        capture_owned_process_identity "$IDLE_DAEMON_PID" "/usr/bin/nc"
    )" || fail "idle timeout self-test process identity was not captured"
    for _ in {1..100}; do
        [ -S "$owned_socket" ] && break
        /bin/sleep 0.01
    done
    [ -S "$owned_socket" ] || fail "idle timeout self-test socket was not created"
    IDLE_SOCKET_IDENTITY="$(/usr/bin/stat -f '%d:%i' "$owned_socket")"

    if cleanup_idle_runtime; then
        fail "idle timeout self-test unexpectedly stopped a TERM-ignoring child"
    fi
    [ "$IDLE_DAEMON_PID" = "$owned_pid" ] \
        && [ -n "$IDLE_DAEMON_PROCESS_IDENTITY" ] \
        || fail "idle timeout self-test lost process ownership"
    [ "$IDLE_DATA_ROOT" = "$owned_root" ] && [ -d "$owned_root" ] \
        || fail "idle timeout self-test removed the owned root"
    [ "$IDLE_SOCKET" = "$owned_socket" ] && [ -S "$owned_socket" ] \
        || fail "idle timeout self-test removed the owned socket"
    /bin/kill -0 "$owned_pid" 2>/dev/null \
        || fail "idle timeout self-test child did not remain alive"

    /bin/kill -HUP "$owned_pid"
    wait_for_owned_process \
        "$owned_pid" "$IDLE_DAEMON_PROCESS_IDENTITY" "timeout self-test" \
        || fail "idle timeout self-test teardown did not stop"
    IDLE_DAEMON_PID=""
    IDLE_DAEMON_PROCESS_IDENTITY=""
    /bin/rm -f "$owned_socket"
    IDLE_SOCKET=""
    IDLE_SOCKET_IDENTITY=""
    /bin/rm -rf "$owned_root"
    IDLE_DATA_ROOT=""
    echo "IDLE_TIMEOUT_SELF_TEST PASS owned_pid=$owned_pid"
}

if [ "${AGC_CHECK_IDLE_CLEANUP_HARNESS_SELF_TEST:-0}" = "1" ]; then
    run_idle_cleanup_harness_self_test
    exit 0
fi
if [ "${AGC_CHECK_IDLE_CLEANUP_PREFIX_SELF_TEST:-0}" = "1" ]; then
    run_idle_cleanup_prefix_self_test
    exit 0
fi
if [ "${AGC_CHECK_IDLE_CLEANUP_SELF_TEST:-0}" = "1" ]; then
    run_idle_cleanup_self_test
fi
if [ "${AGC_CHECK_IDLE_PID_REUSE_SELF_TEST:-0}" = "1" ]; then
    run_idle_pid_reuse_self_test
    exit 0
fi
if [ "${AGC_CHECK_IDLE_EXIT_RACE_SELF_TEST:-0}" = "1" ]; then
    run_idle_exit_race_self_test
    exit 0
fi
if [ "${AGC_CHECK_IDLE_POST_SIGNAL_IDENTITY_SELF_TEST:-0}" = "1" ]; then
    run_idle_post_signal_identity_self_test
    exit 0
fi
if [ "${AGC_CHECK_IDLE_TIMEOUT_SELF_TEST:-0}" = "1" ]; then
    run_idle_timeout_self_test
    exit 0
fi

cd "$REPOSITORY_ROOT"
/bin/mkdir -p "$ARTIFACT_DIRECTORY"

echo "[1/12] strict formatting and repository diff"
xcrun swift-format lint --strict --recursive Package.swift Sources Tests
/usr/bin/git diff --check
/bin/bash -n scripts/check.sh scripts/package-app.sh scripts/make-dmg.sh scripts/notarize.sh

echo "[2/12] serial real performance/privacy acceptance"
AGC_NETWORK_AUDIT_OUTPUT="$NETWORK_AUDIT" \
    swift test -Xswiftc -warnings-as-errors --filter PerformancePrivacyTests \
    2>&1 | /usr/bin/tee "$PERFORMANCE_LOG"
INITIAL_SCAN_SECONDS="$(metric_from_log initial_demo_scan_seconds)"
MATERIAL_CHANGE_SECONDS="$(metric_from_log material_change_seconds)"
POPOVER_SECONDS="$(metric_from_log popover_interactive_seconds)"
assert_less_than "$INITIAL_SCAN_SECONDS" 2 "initial Demo scan"
assert_less_than "$MATERIAL_CHANGE_SECONDS" 5 "material change visibility"
assert_less_than "$POPOVER_SECONDS" 0.2 "popover interactive layout proxy"
[ -s "$NETWORK_AUDIT" ] || fail "sanitized runtime network evidence is missing"
! /usr/bin/grep -q '^FAIL ' "$NETWORK_AUDIT" \
    || fail "runtime network audit contains a non-loopback endpoint"

echo "[3/12] deterministic warning-as-error suite excluding serial performance tests"
swift test -Xswiftc -warnings-as-errors --skip PerformancePrivacyTests

echo "[4/12] warning-as-error release build and transactional package"
swift build -c release -Xswiftc -warnings-as-errors
scripts/package-app.sh --configuration release --output dist

APP="dist/Agent Ground Control.app"
LAUNCH_AGENT="$APP/Contents/Library/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist"

echo "[5/12] signatures, plists, modes, and entitlements"
/usr/bin/codesign --verify --deep --strict "$APP"
for directory in \
    "dist" \
    "dist/bin" \
    "$APP" \
    "$APP/Contents" \
    "$APP/Contents/MacOS" \
    "$APP/Contents/Resources" \
    "$APP/Contents/Library" \
    "$APP/Contents/Library/LaunchAgents" \
    "$APP/Contents/_CodeSignature"
do
    require_mode "$directory" 755
done
for ordinary_file in \
    "$APP/Contents/Info.plist" \
    "$LAUNCH_AGENT" \
    "$APP/Contents/_CodeSignature/CodeResources"
do
    require_mode "$ordinary_file" 644
done
for executable in \
    "$APP/Contents/MacOS/GroundControlApp" \
    "$APP/Contents/Resources/agentd" \
    "$APP/Contents/Resources/agentctl" \
    "$APP/Contents/Resources/agent-fixture" \
    "$APP/Contents/Resources/agent-browser" \
    "dist/bin/agentctl"
do
    [ -x "$executable" ] || fail "required executable is missing: $executable"
    require_mode "$executable" 755
    /usr/bin/codesign --verify --strict "$executable"
done
/usr/bin/plutil -lint \
    Packaging/Info.plist \
    Packaging/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist \
    Packaging/AgentGroundControl.entitlements
require_equal "$(/usr/bin/plutil -extract LSUIElement raw -o - "$APP/Contents/Info.plist")" \
    "true" "LSUIElement"
require_equal "$(/usr/bin/plutil -extract LSMinimumSystemVersion raw -o - "$APP/Contents/Info.plist")" \
    "14.0" "deployment floor"
require_equal "$(/usr/bin/plutil -extract BundleProgram raw -o - "$LAUNCH_AGENT")" \
    "Contents/Resources/agentd" "LaunchAgent BundleProgram"
if /usr/bin/plutil -extract Program raw -o - "$LAUNCH_AGENT" >/dev/null 2>&1 \
    || /usr/bin/plutil -extract ProgramArguments raw -o - "$LAUNCH_AGENT" >/dev/null 2>&1
then
    fail "LaunchAgent must not contain Program or ProgramArguments"
fi
/usr/bin/plutil -convert json -o - Packaging/AgentGroundControl.entitlements \
    | /usr/bin/jq -e 'type == "object" and length == 0' >/dev/null \
    || fail "packaging entitlements must be an empty dictionary"

echo "[6/12] privacy and runtime-artifact surface"
if /usr/bin/find "$APP" -type f \
    \( -name '*.sqlite*' -o -name '*.log' -o -name '.env*' -o -iname '*history*' \) \
    | /usr/bin/grep -q .
then
    fail "package contains a database, log, environment file, or history artifact"
fi
[ "$("$RG" -c 'PersistencePrivacyValidator\.validate' Sources/Persistence/GroundControlStore.swift)" \
    -ge 4 ] || fail "persistence writes are not all guarded by the privacy validator"
if "$RG" -n \
    'case[[:space:]]+(prompt|reasoning|transcript|messageHistory|tokenUsage|apiKey|rawAdapterPayload|stdout|stderr|confirmationToken)' \
    Sources/GroundControlModel Sources/Persistence --glob '!PersistencePrivacyValidator.swift'
then
    fail "runtime model declares a prohibited persisted field"
fi

echo "[7/12] forbidden execution and network surfaces"
if "$RG" -n 'SIGKILL|/bin/(ba|z|)sh[\" ]|/usr/bin/env[\" ]+sh' Sources; then
    fail "forbidden kill or shell execution surface"
fi
PROCESS_SURFACES="$("$RG" -l 'Process\(\)' Sources | LC_ALL=C /usr/bin/sort)"
EXPECTED_PROCESS_SURFACES='Sources/AgentFixture/main.swift
Sources/DemoLab/DemoController.swift
Sources/SystemSupport/CommandRunner.swift'
require_equal "$PROCESS_SURFACES" "$EXPECTED_PROCESS_SURFACES" "Foundation Process surface"
NETWORK_SURFACES="$("$RG" -l 'import Network|http://|https://' Sources | LC_ALL=C /usr/bin/sort)"
EXPECTED_NETWORK_SURFACES='Sources/AgentAdapters/HermesAdapter.swift
Sources/AgentBrowser/main.swift
Sources/AgentFixture/main.swift
Sources/DemoLab/DemoController.swift'
require_equal "$NETWORK_SURFACES" "$EXPECTED_NETWORK_SURFACES" "declared network surface"
CONNECT_SURFACES="$("$RG" -l 'Darwin\.connect\(' Sources | LC_ALL=C /usr/bin/sort)"
require_equal "$CONNECT_SURFACES" 'Sources/AgentAdapters/LoopbackHTTPClient.swift
Sources/LocalProtocol/UnixSocket.swift' "socket connect surface"
"$RG" -q 'host == "127\.0\.0\.1" \|\| host == "::1"' \
    Sources/AgentAdapters/LoopbackHTTPClient.swift \
    || fail "loopback endpoint policy is missing"
"$RG" -q 'getpeername' Sources/AgentAdapters/LoopbackHTTPClient.swift \
    || fail "connected HTTP peer is not revalidated"

echo "[8/12] DMG build, size, signature, and exact mounted layout"
scripts/make-dmg.sh --app "$APP" --output dist >/dev/null
DMG="dist/Agent-Ground-Control.dmg"
/usr/bin/codesign --verify --strict "$DMG"
DMG_SIZE="$(/usr/bin/stat -f%z "$DMG")"
[ "$DMG_SIZE" -lt 26214400 ] || fail "DMG exceeds 25 MiB: $DMG_SIZE"
/usr/bin/hdiutil attach -quiet -readonly -nobrowse -noverify -mountpoint "$DMG_MOUNT" "$DMG"
DMG_ATTACHED=1
DMG_ENTRIES="$(/usr/bin/find "$DMG_MOUNT" -mindepth 1 -maxdepth 1 -print \
    | /usr/bin/sed "s#^$DMG_MOUNT/##" | LC_ALL=C /usr/bin/sort)"
require_equal "$DMG_ENTRIES" 'Agent Ground Control.app
Applications' "DMG root layout"
[ -L "$DMG_MOUNT/Applications" ] \
    && require_equal "$(/usr/bin/readlink "$DMG_MOUNT/Applications")" "/Applications" \
        "DMG Applications link"
/usr/bin/codesign --verify --deep --strict "$DMG_MOUNT/Agent Ground Control.app"
MOUNTED_APP="$DMG_MOUNT/Agent Ground Control.app"
for directory in \
    "$MOUNTED_APP" \
    "$MOUNTED_APP/Contents" \
    "$MOUNTED_APP/Contents/MacOS" \
    "$MOUNTED_APP/Contents/Resources" \
    "$MOUNTED_APP/Contents/Library" \
    "$MOUNTED_APP/Contents/Library/LaunchAgents" \
    "$MOUNTED_APP/Contents/_CodeSignature"
do
    require_mode "$directory" 755
done
require_mode "$MOUNTED_APP/Contents/Info.plist" 644
require_mode \
    "$MOUNTED_APP/Contents/Library/LaunchAgents/io.github.hangglider5.agent-ground-control.agentd.plist" \
    644
require_mode "$MOUNTED_APP/Contents/_CodeSignature/CodeResources" 644
for executable in \
    "$MOUNTED_APP/Contents/MacOS/GroundControlApp" \
    "$MOUNTED_APP/Contents/Resources/agentd" \
    "$MOUNTED_APP/Contents/Resources/agentctl" \
    "$MOUNTED_APP/Contents/Resources/agent-fixture" \
    "$MOUNTED_APP/Contents/Resources/agent-browser"
do
    require_mode "$executable" 755
done
/usr/bin/hdiutil detach -quiet "$DMG_MOUNT"
DMG_ATTACHED=0

echo "[9/12] five-minute packaged idle evidence"
measure_idle_if_needed
assert_less_than "$DAEMON_AVERAGE_CPU" 0.5 "agentd average idle CPU percent"
assert_less_than "$COMBINED_MAX_RSS" 104857600 "combined App + daemon idle RSS bytes"

echo "[10/12] write sanitized performance evidence"
DMG_SHA256="$(/usr/bin/shasum -a 256 "$DMG" | /usr/bin/awk '{print $1}')"
/usr/bin/printf '%s\n' \
    '{' \
    '  "schema_version": 1,' \
    '  "status": "PASS",' \
    "  \"idle_measured_at\": \"$IDLE_MEASURED_AT\"," \
    "  \"idle_method\": \"$IDLE_METHOD\"," \
    "  \"idle_app_sha256\": \"$IDLE_APP_SHA256\"," \
    "  \"idle_agentd_sha256\": \"$IDLE_AGENTD_SHA256\"," \
    "  \"idle_sample_count\": $IDLE_SAMPLE_COUNT," \
    "  \"app_average_idle_cpu_percent\": $APP_AVERAGE_CPU," \
    "  \"app_max_idle_cpu_percent\": $APP_MAX_CPU," \
    "  \"agentd_average_idle_cpu_percent\": $DAEMON_AVERAGE_CPU," \
    "  \"agentd_max_idle_cpu_percent\": $DAEMON_MAX_CPU," \
    "  \"app_average_idle_rss_bytes\": $APP_AVERAGE_RSS," \
    "  \"agentd_average_idle_rss_bytes\": $DAEMON_AVERAGE_RSS," \
    "  \"combined_max_idle_rss_bytes\": $COMBINED_MAX_RSS," \
    "  \"initial_demo_scan_seconds\": $INITIAL_SCAN_SECONDS," \
    "  \"material_change_visible_seconds\": $MATERIAL_CHANGE_SECONDS," \
    "  \"popover_interactive_layout_proxy_seconds\": $POPOVER_SECONDS," \
    '  "popover_method": "Preloaded production SwiftUI hierarchy layout; release app also emits PopoverInteractive click-to-popoverDidShow Points of Interest",' \
    '  "popover_limitation": "Automated gate measures the deterministic layout proxy; click-to-screen signpost requires an Instruments GUI capture",' \
    "  \"dmg_size_bytes\": $DMG_SIZE," \
    "  \"dmg_sha256\": \"$DMG_SHA256\"" \
    '}' >"$PERFORMANCE_JSON"
/usr/bin/jq -e . "$PERFORMANCE_JSON" >/dev/null

echo "[11/12] staging and runtime residue"
if /usr/bin/find . -maxdepth 1 \
    \( -name '.dist.stage.*' -o -name '.agc-dmg-stage.*' -o -name '.agc-dmg-output.*' \) \
    | /usr/bin/grep -q .
then
    fail "packaging or DMG staging residue remains"
fi
[ ! -S "${TMPDIR%/}/agent-ground-control-$(/usr/bin/id -u)/agentd.sock" ] \
    || fail "agentd socket remains after release gate"

echo "[12/12] release gate summary"
echo "PASS tests=warning-as-error performance=serial rest=deterministic"
echo "PASS initial_scan_seconds=$INITIAL_SCAN_SECONDS material_change_seconds=$MATERIAL_CHANGE_SECONDS"
echo "PASS agentd_average_idle_cpu_percent=$DAEMON_AVERAGE_CPU combined_max_rss_bytes=$COMBINED_MAX_RSS"
echo "PASS dmg_size_bytes=$DMG_SIZE dmg_sha256=$DMG_SHA256"
