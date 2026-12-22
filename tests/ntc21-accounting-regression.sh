#!/usr/bin/env bash
# 真实 vnStat 取数链；只桩 vnstat、date 与读取进程名的外部 cat。
# shellcheck disable=SC2016,SC2034,SC2317,SC2329

ntc21_prepare_vnstat_fixture() {
    local work="$1"
    # shellcheck source=/dev/null
    source "$MONITOR_SCRIPT"
    WORK_DIR="$work"
    RETENTION_STATE_FILE="$work/retention"
    VNSTAT_CONFIG_PATH="$work/vnstat.conf"
    LOG_FILE="$work/log"
    MAIN_INTERFACE='ntc-fixture0'
    TRAFFIC_PERIOD='monthly'
    PERIOD_START_DAY=1
    PERIOD_START_MONTH=1
    TRAFFIC_UNIT='decimal'
    TRAFFIC_MODE='total'
    ALLOW_PARTIAL_HISTORY='false'
    FIXTURE_EPOCH=$(command date -u -d '2026-07-20 12:00:00' +%s) || return 1
    FIXTURE_USE_UTC=1
    export TZ=UTC
    printf 'fixture\n' > "$VNSTAT_CONFIG_PATH"
    jq -n --argjson now "$FIXTURE_EPOCH" '{jsonversion:"2", interfaces:[{
        name:"ntc-fixture0",created:{date:{year:2025,month:1,day:1}},
        updated:{timestamp:$now},traffic:{day:[]}}]}' > "$work/vnstat.json" || return 1
    vnstat() {
        case "$*" in
            *--showconfig*)
                printf 'DailyDays -1\nTrafficlessEntries 0\nSaveInterval 1\nUpdateInterval 30\nUseUTC %s\n' "$FIXTURE_USE_UTC"
                ;;
            *--json*) command cat "$work/vnstat.json" ;;
            *) return 1 ;;
        esac
    }
    date() {
        case "${1:-}" in
            +%s) printf '%s\n' "$FIXTURE_EPOCH" ;;
            +%Y-%m-%d) printf '2026-07-20\n' ;;
            +%Y) printf '2026\n' ;;
            +%m) printf '07\n' ;;
            *) command date "$@" ;;
        esac
    }
    cat() {
        if [ "${1:-}" = "/proc/$$/comm" ]; then
            printf 'vnstatd\n'
        else
            command cat "$@"
        fi
    }
}

test_ntc21_vnstat_empty_days_are_not_zero_usage() {
    local work out
    work=$(mktemp -d "$TEST_ROOT/ntc21-vnstat-empty.XXXXXX") || return 1
    ntc21_prepare_vnstat_fixture "$work" || return 1
    if out=$(get_traffic_usage 2> "$work/error"); then
        printf 'empty day data became successful usage: %s\n' "$out" >&2
        return 1
    fi
    [ -z "$out" ] || return 1
    jq '.interfaces[0].traffic.day=[{date:{year:2026,month:7,day:1},rx:0,tx:0}]' \
        "$work/vnstat.json" > "$work/candidate.json" || return 1
    mv "$work/candidate.json" "$work/vnstat.json" || return 1
    [ "$(get_traffic_usage 2> "$work/error")" = '0.000' ]
}

test_ntc21_binary_decimal_accounting_real_chain() {
    local work mode expected_decimal expected_binary
    work=$(mktemp -d "$TEST_ROOT/ntc21-vnstat-units.XXXXXX") || return 1
    ntc21_prepare_vnstat_fixture "$work" || return 1
    jq '.interfaces[0].traffic.day=[
        {date:{year:2026,month:6,day:30},rx:10000000000,tx:10000000000},
        {date:{year:2026,month:7,day:1},rx:1073741824,tx:2147483648},
        {date:{year:2026,month:7,day:2},rx:3221225472,tx:1073741824}]' \
        "$work/vnstat.json" > "$work/candidate.json" || return 1
    mv "$work/candidate.json" "$work/vnstat.json" || return 1
    for mode in out in total max; do
        TRAFFIC_MODE="$mode"
        case "$mode" in
            out) expected_decimal=3.221; expected_binary=3.000 ;;
            in|max) expected_decimal=4.295; expected_binary=4.000 ;;
            total) expected_decimal=7.516; expected_binary=7.000 ;;
        esac
        TRAFFIC_UNIT=decimal
        [ "$(get_traffic_usage 2> "$work/error")" = "$expected_decimal" ] || return 1
        TRAFFIC_UNIT=binary
        [ "$(get_traffic_usage 2> "$work/error")" = "$expected_binary" ] || return 1
    done
}

test_ntc21_vnstat_timezone_matches_daily_buckets() {
    local work
    work=$(mktemp -d "$TEST_ROOT/ntc21-vnstat-zone.XXXXXX") || return 1
    ntc21_prepare_vnstat_fixture "$work" || return 1
    export TZ=America/New_York
    FIXTURE_USE_UTC=1
    align_timezone_with_vnstat || return 1
    [ "${TZ:-}" = UTC ] || return 1
    FIXTURE_USE_UTC=0
    align_timezone_with_vnstat || return 1
    [ -z "${TZ+x}" ]
}

ntc224_config_cron_case() {
    local entry="$1" install="$2" work text
    work=$(mktemp -d "$TEST_ROOT/ntc224-config-cron.XXXXXX") || return 1
    ntc21_prepare_vnstat_fixture "$work" || return 1
    CONFIG_FILE="$work/config"
    VNSTAT_CONFIG_PATH_FILE="$work/vnstat-path"
    SCRIPT_PATH="$work/trafficcop-lite-monitor.sh"
    PERIOD_STATE_FILE="$work/period"
    USAGE_STATE_FILE="$work/usage"
    HEALTH_STATE_FILE="$work/health"
    ENFORCEMENT_STATE_FILE="$work/enforcement"
    SHUTDOWN_STATE_FILE="$work/shutdown"
    TC_STATE_FILE="$work/tc"
    TC_BIN=''
    LOG_SIGNATURE_FILE="$work/log-signature"
    ROOT_CRONTAB_LOCK_FILE="$work/own-cron.lock"
    TC_HIERARCHY_LOCK_FILE="$work/traffic-tc.lock"
    TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$work/shared-cron.lock"
    VNSTAT_MAX_BANDWIDTH=0
    printf '%s\n' 'DailyDays -1' 'TrafficlessEntries 0' 'SaveInterval 1' 'UpdateInterval 30' \
        'UseUTC 1' 'MaxBWntc-fixture0 0' > "$VNSTAT_CONFIG_PATH"
    jq '.interfaces[0].traffic.day=[{date:{year:2026,month:7,day:1},rx:1000000000,tx:0}]' \
        "$work/vnstat.json" > "$work/data.json" || return 1
    mv "$work/data.json" "$work/vnstat.json" || return 1
    printf '%s\n' '30 4 * * * /fixture/other-job' > "$work/cron"
    cat() {
        case "${1:-}" in
            /proc/"$$"/comm) printf 'vnstatd\n' ;;
            /proc/*/comm) printf 'fixture-process\n' ;;
            *) command cat "$@" ;;
        esac
    }
    tr() {
        if [ "$*" = '\0 \n' ]; then
            printf 'vnstatd\n--config\n%s\n' "$work/vnstat.conf"
        else
            command tr "$@"
        fi
    }
    vnstat() {
        case "$*" in
            --version) printf 'vnStat 2.12\n' ;;
            --config\ "$work"/*\ --showconfig) command cat "$2" ;;
            --config\ "$work/vnstat.conf"\ *--json) command cat "$work/vnstat.json" ;;
            *) printf 'vnstat\n' >> "$work/unexpected"; return 97 ;;
        esac
    }
    ip() {
        [ "$*" = 'link show ntc-fixture0' ]
    }
    kill() {
        printf 'kill\n' >> "$work/unexpected"
        return 97
    }
    crontab() {
        if [ "$#" -ne 1 ]; then return 96; fi
        if [ "$1" = -l ]; then command cat "$work/cron"; return; fi
        case "$1" in "${TMPDIR:-/tmp}"/*) ;; *) return 96 ;; esac
        printf 'attempt\n' >> "$work/cron-attempts"
        [ "$install" = success ] || return 1
        cp -- "$1" "$work/cron"
    }
    if [ "$entry" = wizard ]; then
        configure_menu <<< $'\n3\n1\n1\n1\n500\n1\n1\n50\n10\ny' > "$work/output" 2>&1 || {
            command cat "$work/output" >&2
            return 1
        }
    elif ! config_set_cli --limit 500 --tolerance 1 --speed 50 --yes > "$work/output" 2>&1; then
        command cat "$work/output" >&2
        return 1
    fi
    [ "$(ntc_kv "$CONFIG_FILE" TRAFFIC_LIMIT)" = 500 ] || return 1
    [ "$(ntc_kv "$HEALTH_STATE_FILE" HEALTH)" = ok ] || return 1
    [ "$(command cat "$work/cron-attempts")" = attempt ] || return 1
    [ ! -e "$work/unexpected" ] || return 1
    text=$(command cat "$work/output")
    if [ "$install" = success ]; then
        [[ "$text" == *'配置已保存。'* && "$text" == *'已添加每分钟一次的检查任务。'* ]] || return 1
        grep -Fxq "* * * * * $SCRIPT_PATH --run >/dev/null 2>&1 # TrafficCop-Lite Monitor" "$work/cron" || return 1
        grep -Fxq '30 4 * * * /fixture/other-job' "$work/cron"
    else
        [ "$(command cat "$work/cron")" = '30 4 * * * /fixture/other-job' ] || return 1
        grep -Fq 'Crontab 设置失败' "$LOG_FILE" || return 1
        if [ "$(grep -Fc '配置已保存，但定时任务没有写入，流量不会自动检查。到 限制执行 → 7 启用流量监控 重试。' <<< "$text")" -ne 1 ] ||
           [[ "$text" == *'配置已保存。'* || "$text" == *'定时任务写入失败：'* || "$text" == *'已添加每分钟一次的检查任务。'* ]]; then
            printf '%s saved the configuration but did not give the single failure message\n' "$entry" >&2
            return 1
        fi
    fi
}

test_ntc224_configuration_reports_cron_failure_after_save() {
    local entry status=0
    for entry in cli wizard; do
        ( ntc224_config_cron_case "$entry" failure ) || status=1
        ( ntc224_config_cron_case "$entry" success ) || status=1
    done
    return "$status"
}

run_test 'configuration keeps a saved result and reports cron installation failure once' test_ntc224_configuration_reports_cron_failure_after_save
run_test '2.1 empty vnStat days fail closed while real zero samples remain valid' test_ntc21_vnstat_empty_days_are_not_zero_usage
run_test '2.1 real vnStat accounting keeps decimal and binary semantics for all modes' test_ntc21_binary_decimal_accounting_real_chain
run_test '2.1 vnStat daily timezone follows UseUTC or the host' test_ntc21_vnstat_timezone_matches_daily_buckets
