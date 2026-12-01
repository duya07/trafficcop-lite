#!/usr/bin/env bash
# 由 regression.sh 装载；真实计划关机归属及取消链路，只桩外部命令。
# shellcheck disable=SC2034,SC2317,SC2329
ntc21_shutdown_identity_case() {
    local script="$1" prefix="$2" cleanup="$3" work message_source wall_message suffix
    local task_token=trafficcop-lite-test-12345678
    work=$(mktemp -d "$TEST_ROOT/ntc21-shutdown.XXXXXX") || return 1
    WORK_DIR="$work"
    LOG_FILE="$work/log"
    SHUTDOWN_STATE_FILE="$work/state"
    SYSTEMD_SHUTDOWN_SCHEDULED_FILE="$work/scheduled"
    load_function "$MONITOR_SCRIPT" command_exists || return 1
    load_function "$MONITOR_SCRIPT" shutdown_state_value || return 1
    load_function "$script" "${prefix}has_pending_shutdown" || return 1
    load_function "$script" "${prefix}shutdown_task_token_from_state" || return 1
    load_function "$script" "${prefix}pending_shutdown_matches_owned_state" || return 1
    load_function "$script" "$cleanup" || return 1
    cat() {
        if [ "${1:-}" = /proc/sys/kernel/random/boot_id ]; then
            printf '%s\n' boot-test
        else
            command cat "$@"
        fi
    }
    busctl() {
        [ "$message_source" = busctl ] || return 1
        printf 's "%s"\n' "$wall_message"
    }
    shutdown() {
        [ "${1:-}" = -c ] || return 1
        printf '%s\n' cancelled >> "$work/cancellations"
        rm -f "$SYSTEMD_SHUTDOWN_SCHEDULED_FILE"
    }
    pgrep() {
        return 1
    }
    for message_source in busctl scheduled; do
        for suffix in '-FOREIGN' ''; do
            printf '%s\n' BOOT_ID=boot-test PERIOD_START=2026-07-01 "TASK_TOKEN=$task_token" > "$SHUTDOWN_STATE_FILE"
            wall_message="TrafficCop-Lite[$task_token$suffix] synthetic task"
            printf 'WALL_MESSAGE=%s\n' "$wall_message" > "$SYSTEMD_SHUTDOWN_SCHEDULED_FILE"
            if [ "$message_source" = busctl ]; then
                printf '%s\n' 'WALL_MESSAGE=another task' > "$SYSTEMD_SHUTDOWN_SCHEDULED_FILE"
            fi
            rm -f "$work/cancellations"
            if [ -n "$suffix" ]; then
                if "$cleanup" > "$work/out" 2>&1; then return 1; fi
                [ -f "$SHUTDOWN_STATE_FILE" ] && [ -f "$SYSTEMD_SHUTDOWN_SCHEDULED_FILE" ] || return 1
                [ ! -e "$work/cancellations" ] || return 1
            else
                "$cleanup" > "$work/out" 2>&1 || return 1
                assert_file_content cancelled "$work/cancellations" || return 1
                [ ! -e "$SHUTDOWN_STATE_FILE" ] || return 1
            fi
        done
    done
}

test_ntc21_main_shutdown_identity_is_exact() {
    ntc21_shutdown_identity_case "$ROOT_DIR/trafficcop-lite.sh" lite_ cancel_shutdown_interactive
}

test_ntc21_monitor_shutdown_identity_is_exact() {
    ntc21_shutdown_identity_case "$MONITOR_SCRIPT" '' clear_owned_shutdown_schedule
}

test_ntc21_machine_shutdown_identity_is_exact() {
    ntc21_shutdown_identity_case "$ROOT_DIR/trafficcop-lite-machine-limit.sh" '' cancel_owned_shutdown
}

run_test 'main shutdown cleanup rejects token prefix collisions (2.1)' test_ntc21_main_shutdown_identity_is_exact
run_test 'monitor shutdown cleanup rejects token prefix collisions (2.1)' test_ntc21_monitor_shutdown_identity_is_exact
run_test 'machine-limit shutdown cleanup rejects token prefix collisions (2.1)' test_ntc21_machine_shutdown_identity_is_exact
