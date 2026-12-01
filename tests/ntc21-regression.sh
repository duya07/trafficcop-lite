#!/usr/bin/env bash
# 由 tests/regression.sh 装载；真实函数与外部命令桩隔离验证，不运行产品入口。
# shellcheck disable=SC2016,SC2034,SC2317,SC2329

test_ntc21_forecast_uses_calendar_midnight() {
    local end_date next_date now out
    load_function "$MONITOR_SCRIPT" ntc_date_epoch || return 1
    load_function "$MONITOR_SCRIPT" ntc_forecast || return 1
    for end_date in 2026-03-08 2026-11-01; do
        case "$end_date" in
            2026-03-08) next_date=2026-03-09 ;;
            *) next_date=2026-11-02 ;;
        esac
        now=$(TZ=America/New_York date -d "$next_date 00:00:00" +%s) || return 1
        out=$(TZ=America/New_York ntc_forecast 96 200 "$end_date" "$end_date" "$now") || return 1
        # 周期最后一天过完之后，剩余时间必须归零，期末预测应等于已用量。
        awk '$2 == 1 && $3 == "0.00" && $5 == "96.00" { ok=1 } END { exit !ok }' <<< "$out" || return 1
    done
    now=$(TZ=UTC date -d '2026-07-11 00:00:00' +%s) || return 1
    out=$(TZ=UTC ntc_forecast 100 200 2026-07-01 2026-07-31 "$now") || return 1
    [ "$out" = '10.00 31 21.00 10.000 310.00 1784592000' ]
}

# shellcheck disable=SC2034,SC2317,SC2329
ntc21_cron_entrypoint_case() {
    local script="$1" action="$2" work target cron_arg expected_count
    local MONITOR_SCRIPT=trafficcop-lite-monitor.sh TELEGRAM_SCRIPT=trafficcop-lite-telegram.sh
    work=$(mktemp -d "$TEST_ROOT/ntc21-cron.XXXXXX") || return 1
    WORK_DIR="$work"
    LOG_FILE="$work/log"
    ROOT_CRONTAB_LOCK_FILE="$work/cron.lock"
    target="$work/trafficcop-lite-monitor.sh"
    cron_arg=--run
    case "$script" in
        *telegram.sh) target="$work/trafficcop-lite-telegram.sh"; cron_arg=-cron ;;
    esac
    SCRIPT_PATH="$target"
    CRON_COMMENT='# TrafficCop-Lite Monitor'
    load_function "$script" acquire_root_crontab_lock || return 1
    load_function "$script" release_root_crontab_lock || return 1
    load_function "$script" read_current_crontab || return 1
    load_function "$script" "$action" || return 1
    if [[ "$script" == *telegram.sh ]]; then
        load_function "$script" telegram_cron_entry || return 1
    fi
    MONITOR_SCRIPT=trafficcop-lite-monitor.sh
    TELEGRAM_SCRIPT=trafficcop-lite-telegram.sh
    {
        printf '0 1 * * * tar -cf /synthetic/archive.tar %s\n' "$target"
        printf '0 2 * * * echo backup # %s\n' "$target"
        printf '# * * * * * %s %s\n' "$target" "$cron_arg"
        printf '* * * * * %s.backup %s\n' "$target" "$cron_arg"
        printf 'MAILTO=synthetic@example.invalid\n'
    } > "$work/expected"
    cp "$work/expected" "$work/crontab" || return 1
    {
        printf '* * * * * %s %s\n' "$target" "$cron_arg"
        printf '* * * * * /bin/bash %s %s\n' "$target" "$cron_arg"
        printf '@reboot /bin/bash %s %s\n' "$target" "$cron_arg"
    } >> "$work/crontab"
    crontab() {
        if [ "${1:-}" = -l ]; then
            command cat "$work/crontab"
        else
            command cp "$1" "$work/crontab"
        fi
    }
    "$action" > "$work/out" 2>&1 || return 1
    expected_count=$(wc -l < "$work/expected")
    case "$action" in
        setup_crontab|setup_cron|add_cron_job) expected_count=$((expected_count + 1)) ;;
    esac
    [ "$(wc -l < "$work/crontab")" -eq "$expected_count" ] || return 1
    while IFS= read -r cron_arg; do
        grep -Fxq "$cron_arg" "$work/crontab" || return 1
    done < "$work/expected"
}

test_ntc21_main_cron_preserves_external_jobs() {
    ntc21_cron_entrypoint_case "$ROOT_DIR/trafficcop-lite.sh" remove_lite_cron
}

test_ntc21_monitor_cron_preserves_external_jobs() {
    ntc21_cron_entrypoint_case "$MONITOR_SCRIPT" setup_crontab
}

test_ntc21_machine_cron_preserves_external_jobs() {
    ntc21_cron_entrypoint_case "$ROOT_DIR/trafficcop-lite-machine-limit.sh" remove_cron_job || return 1
    ntc21_cron_entrypoint_case "$ROOT_DIR/trafficcop-lite-machine-limit.sh" add_cron_job
}

test_ntc21_telegram_cron_preserves_external_jobs() {
    ntc21_cron_entrypoint_case "$TELEGRAM_SCRIPT" setup_cron || return 1
    ntc21_cron_entrypoint_case "$TELEGRAM_SCRIPT" remove_telegram_cron
}

test_ntc21_telegram_cron_status_ignores_data_paths() {
    local work name
    work=$(mktemp -d "$TEST_ROOT/ntc21-cron-state.XXXXXX") || return 1
    WORK_DIR="$work"
    SCRIPT_PATH="$work/notifier.sh"
    ROOT_CRONTAB_LOCK_FILE="$work/cron.lock"
    for name in telegram_cron_state telegram_cron_entry read_root_crontab_locked read_current_crontab \
        acquire_root_crontab_lock release_root_crontab_lock; do
        load_function "$TELEGRAM_SCRIPT" "$name" || return 1
    done
    {
        telegram_cron_entry
        printf '\n0 1 * * * tar -cf /synthetic/archive.tar %s\n' "$SCRIPT_PATH"
    } > "$work/crontab"
    crontab() {
        command cat "$work/crontab"
    }
    local state
    state=$(telegram_cron_state)
    if [ "$state" != ok ]; then printf 'unexpected cron state: %s\n' "$state" >&2; return 1; fi
}

test_ntc21_netns_loader_uses_source_guards() {
    local integration="$ROOT_DIR/tests/integration-netns.sh"
    if grep -Eq '执行主函数|# 主程序|TrafficCop Lite 1[.]2' "$integration"; then return 1; fi
    grep -Fq 'source "$machine_script"' "$integration" || return 1
    bash -c 'source "$1"; declare -F apply_tc_limit >/dev/null || exit 1; source "$2"; declare -F begin_enable_grace >/dev/null' \
        _ "$MONITOR_SCRIPT" "$ROOT_DIR/trafficcop-lite-machine-limit.sh"
}

test_ntc21_netns_cron_lock_is_private() {
    local integration="$ROOT_DIR/tests/integration-netns.sh"
    # Match the exported fixture path which both Dog and NTC inherit in P7.
    # shellcheck disable=SC2016
    grep -Fxq 'export TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$TEST_DIR/traffic-tools-crontab.lock"' "$integration"
}

run_test 'netns uses a private shared crontab lock (2.1)' test_ntc21_netns_cron_lock_is_private
run_test 'netns source loaders use guarded current scripts without stale truncation markers (2.1)' test_ntc21_netns_loader_uses_source_guards
run_test 'Telegram cron status ignores paths used only as data (2.1)' test_ntc21_telegram_cron_status_ignores_data_paths
run_test 'cron cleanup preserves jobs that reference NTC only as data (2.1 main)' test_ntc21_main_cron_preserves_external_jobs
run_test 'cron setup preserves jobs that reference NTC only as data (2.1 monitor)' test_ntc21_monitor_cron_preserves_external_jobs
run_test 'cron add/remove preserves jobs that reference NTC only as data (2.1 machine)' test_ntc21_machine_cron_preserves_external_jobs
run_test 'cron setup/remove preserves jobs that reference NTC only as data (2.1 Telegram)' test_ntc21_telegram_cron_preserves_external_jobs
run_test 'forecast ends at the next calendar midnight across DST (2.1)' test_ntc21_forecast_uses_calendar_midnight
