#!/usr/bin/env bash
# F5：真实只读采集、JSON、解释及路由；只桩外部命令。
# shellcheck disable=SC2016,SC2034,SC2317,SC2329

ntc21_explain_fixture() {
    local work="$1" state="${2:-normal}" used=61.234
    # shellcheck source=/dev/null
    source "$MONITOR_SCRIPT"
    WORK_DIR="$work"
    CONFIG_FILE="$work/config"
    USAGE_STATE_FILE="$work/usage"
    HEALTH_STATE_FILE="$work/health"
    ENFORCEMENT_STATE_FILE="$work/enforcement"
    TG_CONFIG_FILE="$work/telegram"
    TC_STATE_FILE="$work/tc-state"
    TC_RECOVERY_UNIT_FILE="$work/recovery-unit"
    DOG_CONFIG_FILE="$work/dog-config"
    VNSTAT_CONFIG_PATH_FILE="$work/vnstat-path"
    RETENTION_STATE_FILE="$work/retention"
    LOG_FILE="$work/log"
    SCRIPT_PATH="$work/monitor.sh"
    ROOT_CRONTAB_LOCK_FILE="$work/own.lock"
    TC_BIN=''
    F5_NOW=$(command date -u -d '2026-11-25 12:00:00' +%s) || return 1
    F5_USE_UTC=1
    F5_LOCAL_TZ=UTC
    F5_CLI_FAIL=false
    export TZ=UTC TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$work/shared.lock"
    mkdir -p "$work/bin" || return 1
    printf '%s\n' 'fixture' > "$work/vnstat.conf"
    printf '%s\n' "$work/vnstat.conf" > "$VNSTAT_CONFIG_PATH_FILE"
    printf '%s\n' MAIN_INTERFACE=ntc-fixture0 TRAFFIC_MODE=total TRAFFIC_PERIOD=monthly \
        PERIOD_START_DAY=1 TRAFFIC_UNIT=decimal TRAFFIC_LIMIT=500 TRAFFIC_TOLERANCE=1 \
        LIMIT_MODE=tc LIMIT_SPEED=50 TC_BOOT_GRACE_MINUTES=10 > "$CONFIG_FILE"
    case "$state" in limited|grace|paused|expired) used=500 ;; esac
    printf '%s\n' "STATUS=$state" PERIOD_START=2026-11-01 PERIOD_END=2026-11-30 \
        "USAGE=$used" TRAFFIC_LIMIT=500 LIMIT_THRESHOLD=499 UNIT=GB "UPDATED_EPOCH=$F5_NOW" > "$USAGE_STATE_FILE"
    printf '%s\n' HEALTH=ok REASON= "UPDATED_EPOCH=$F5_NOW" > "$HEALTH_STATE_FILE"
    case "$state" in
        grace) printf '%s\n' MODE=grace "UNTIL_EPOCH=$((F5_NOW + 600))" REASON=manual > "$ENFORCEMENT_STATE_FILE" ;;
        expired) printf '%s\n' MODE=grace "UNTIL_EPOCH=$((F5_NOW - 60))" REASON=manual > "$ENFORCEMENT_STATE_FILE" ;;
        paused) printf '%s\n' MODE=paused REASON=manual > "$ENFORCEMENT_STATE_FILE" ;;
        disabled) printf '%s\n' DISABLED=true >> "$CONFIG_FILE" ;;
        unconfigured) command rm "$CONFIG_FILE" ;;
    esac
    jq -n --argjson now "$F5_NOW" '{jsonversion:"2",interfaces:[{
        name:"ntc-fixture0",created:{date:{year:2025,month:1,day:1}},updated:{timestamp:$now},traffic:{day:[
        {date:{year:2026,month:10,day:31},rx:100000000000,tx:100000000000},
        {date:{year:2026,month:11,day:1},rx:1000000000,tx:7000000000},
        {date:{year:2026,month:11,day:2},rx:10000000000,tx:2000000000}]}}]}' > "$work/vnstat.json" || return 1
    printf '* * * * * %s --run >/dev/null 2>&1 # TrafficCop-Lite Monitor\n' "$SCRIPT_PATH" > "$work/cron"
    command cat > "$work/bin/crontab" <<'CRONTAB'
#!/usr/bin/env bash
[ "$*" = -l ] || exit 94
command cat "$F5_WORK/cron"
CRONTAB
    chmod 644 "$CONFIG_FILE" 2>/dev/null || true
    chmod +x "$work/bin/crontab" || return 1
    export F5_WORK="$work" PATH="$work/bin:$PATH"
    crontab() {
        "$F5_WORK/bin/crontab" "$@"
    }
    [ "$(type -P crontab)" = "$work/bin/crontab" ] || return 97
    vnstat() {
        case "$*" in
            *--showconfig*) printf 'DailyDays -1\nTrafficlessEntries 0\nSaveInterval 1\nUpdateInterval 30\nUseUTC %s\n' "$F5_USE_UTC" ;;
            *--json*) $F5_CLI_FAIL && return 1; command cat "$F5_WORK/vnstat.json" ;;
            *) return 1 ;;
        esac
    }
    date() {
        local zone="${TZ:-$F5_LOCAL_TZ}"
        if [ "$#" -eq 1 ] && [[ "${1:-}" == +* ]]; then
            TZ="$zone" command date -d "@$F5_NOW" "$1"
        else
            TZ="$zone" command date "$@"
        fi
    }
    # 产品源码中的 /proc 进程探测调用此桩。
    # shellcheck disable=SC2120
    cat() {
        if [ "${1:-}" = "/proc/$$/comm" ]; then printf 'vnstatd\n'; else command cat "$@"; fi
    }
    ip() {
        [ "${1:-}" = link ] && [ "${2:-}" = show ] && [ "${3:-}" = ntc-fixture0 ]
    }
    flock() {
        printf 'flock\n' >> "$F5_WORK/forbidden"
        return 94
    }
    systemctl() {
        printf 'systemctl\n' >> "$F5_WORK/forbidden"
        return 94
    }
    shutdown() {
        printf 'shutdown\n' >> "$F5_WORK/forbidden"
        return 94
    }
}

ntc21_explain_snapshot() {
    local state="$1" work status_json explain_json human status=0 expected=0 metadata
    work=$(mktemp -d "$TEST_ROOT/ntc21-explain-$state.XXXXXX") || return 1
    ntc21_explain_fixture "$work" "$state" || return 1
    [ "$state" != unconfigured ] || expected=1
    metadata=$(stat -c '%a:%Y:%Z' "$CONFIG_FILE" 2>/dev/null || true)
    status_json=$(main --status --json) || return 1
    explain_json=$(main --explain --json 2> "$work/error") || status=$?
    [ "$status" -eq "$expected" ] || return 1
    [ "$(jq -S . <<< "$explain_json")" = "$(jq -S . <<< "$status_json")" ] || return 1
    status=0
    human=$(main --explain 2> "$work/error") || status=$?
    [ "$status" -eq "$expected" ] || return 1
    if [ "$expected" -eq 0 ]; then
        grep -Fq '网卡：ntc-fixture0' <<< "$human" || return 1
        grep -Fxq '统计方向：出+入' <<< "$human" || return 1
        ! grep -Fq 'vnStat 字段' <<< "$human" || return 1
        grep -Fq '触发线：499 GB = 限额 500 − 提前量 1' <<< "$human" || return 1
        grep -Fq "已用量：$(jq -r .usage <<< "$explain_json") GB" <<< "$human" || return 1
        if [ "$state" = disabled ]; then
            grep -Fq '限制执行：已停用，超额处理是 整机限速 50 kbit/s' <<< "$human" || return 1
        else
            grep -Fq '限制执行：已启用，超额处理是 整机限速 50 kbit/s' <<< "$human" || return 1
        fi
        case "$state" in
            normal) grep -Fq '还没到触发线。' <<< "$human" || return 1 ;;
            limited)
                grep -Fq '原因：整机限速 50 kbit/s' <<< "$human" || return 1
                grep -Fq '最近执行记录：已整机限速' <<< "$human" || return 1
                ;;
            grace)
                grep -Fq '宽限中' <<< "$human" || return 1
                grep -Fq '原因：手动' <<< "$human" || return 1
                ;;
            disabled) grep -Fq '原因：配置已停用流量监控' <<< "$human" || return 1 ;;
        esac
        [ "$(stat -c '%a:%Y:%Z' "$CONFIG_FILE")" = "$metadata" ] || return 1
    else
        grep -Fq '尚未配置' <<< "$human" || return 1
    fi
    [ ! -e "$work/forbidden" ] && [ ! -e "$work/log" ] && [ ! -e "$work/own.lock" ] && [ ! -e "$work/shared.lock" ]
}

test_ntc21_explain_normal_snapshot() {
    ntc21_explain_snapshot normal
}

test_ntc21_explain_limited_snapshot() {
    ntc21_explain_snapshot limited
}

test_ntc21_explain_grace_snapshot() {
    ntc21_explain_snapshot grace
}

test_ntc21_explain_unconfigured_snapshot() {
    ntc21_explain_snapshot unconfigured
}

test_ntc21_explain_disabled_snapshot() {
    ntc21_explain_snapshot disabled
}

test_ntc21_explain_unavailable_is_nonzero() {
    local work out status=0
    work=$(mktemp -d "$TEST_ROOT/ntc21-explain-unavailable.XXXXXX") || return 1
    ntc21_explain_fixture "$work" || return 1
    F5_CLI_FAIL=true
    out=$(main --explain --json 2> "$work/error") || status=$?
    [ "$status" -eq 1 ] || return 1
    [ "$(jq -r .usage <<< "$out")" = 61.234 ] || return 1
    grep -Fq 'vnStat' "$work/error" || return 1
    [ ! -e "$work/forbidden" ]
}

test_ntc21_explain_live_directions_and_timezone() {
    local work mode expected out human utc_projected
    work=$(mktemp -d "$TEST_ROOT/ntc21-explain-live.XXXXXX") || return 1
    ntc21_explain_fixture "$work" || return 1
    command rm "$USAGE_STATE_FILE"
    for mode in in out total max; do
        case "$mode" in in|max) expected=11 ;; out) expected=9 ;; total) expected=20 ;; esac
        command sed -i "s/^TRAFFIC_MODE=.*/TRAFFIC_MODE=$mode/" "$CONFIG_FILE" || return 1
        out=$(main --explain --json) || return 1
        jq -e --argjson expected "$expected" '.usage == $expected and .usage_source == "live"' <<< "$out" >/dev/null || return 1
    done
    F5_USE_UTC=0
    F5_LOCAL_TZ=America/New_York
    unset TZ
    human=$(main --explain) || return 1
    grep -Fxq '本周期：2026-11-01 至 2026-11-30' <<< "$human" || return 1
    utc_projected=$(jq -er .forecast.projected <<< "$out") || return 1
    out=$(main --explain --json) || return 1
    # 2026-11-01 的夏令时切换让这个账期比 30 天多 1 小时，预测仍用统计时区。
    jq -e --argjson utc "$utc_projected" '.period.start == "2026-11-01" and .period.end == "2026-11-30"
        and (.forecast.projected | type == "number" and . != $utc)' <<< "$out" >/dev/null || return 1
}

test_ntc21_status_and_explain_config_read_is_readonly() {
    local work mode
    work=$(mktemp -d "$TEST_ROOT/ntc21-explain-readonly.XXXXXX") || return 1
    ntc21_explain_fixture "$work" || return 1
    mode=$(stat -c %a "$CONFIG_FILE")
    status_collect >/dev/null 2>&1 || return 1
    [ "$(stat -c %a "$CONFIG_FILE")" = "$mode" ] || return 1
    command sed -i 's/^TRAFFIC_MODE=.*/TRAFFIC_MODE=invalid/' "$CONFIG_FILE" || return 1
    status_collect >/dev/null 2>&1 || return 1
    [ ! -e "$work/log" ] && [ "$(stat -c %a "$CONFIG_FILE")" = "$mode" ]
}

test_ntc21_explain_pause_expired_and_bad_arguments() {
    local work state out guard status
    for state in paused expired; do
        work=$(mktemp -d "$TEST_ROOT/ntc21-explain-guard.XXXXXX") || return 1
        ntc21_explain_fixture "$work" "$state" || return 1
        guard=$(command cat "$ENFORCEMENT_STATE_FILE")
        out=$(main --explain) || return 1
        if [ "$state" = paused ]; then grep -Fq '已暂停' <<< "$out" || return 1; else grep -Fq '宽限已结束' <<< "$out" || return 1; fi
        [ "$(command cat "$ENFORCEMENT_STATE_FILE")" = "$guard" ] || return 1
        status=0
        main --explain --unknown > "$work/bad-output" 2>&1 || status=$?
        [ "$status" -eq 2 ] || return 1
        [ ! -e "$work/forbidden" ] || return 1
    done
}

test_ntc21_explain_public_cli_is_readonly() {
    local work entry installed monitor status=0 script
    work=$(mktemp -d "$TEST_ROOT/ntc21-explain-cli.XXXXXX") || return 1
    entry="$work/ntc"
    installed="$work/installed"
    monitor="$installed/trafficcop-lite-monitor.sh"
    sed -e "s|^WORK_DIR=.*|WORK_DIR=\"$installed\"|" \
        -e "s|^TC_BIN=.*|TC_BIN=''|" "$ROOT_DIR/trafficcop-lite.sh" > "$entry" || return 1
    grep -Fxq "WORK_DIR=\"$installed\"" "$entry" && grep -Fxq "TC_BIN=''" "$entry" || return 1
    export BASH_ENV="$work/bash-env" F5_CLI_WORK="$work"
    export TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$work/shared.lock"
    export TRAFFIC_TOOLS_TC_RECOVERY_UNIT_FILE="$work/no-recovery-unit"
    command cat > "$BASH_ENV" <<'MOCK'
crontab() {
    [ "$#" -eq 1 ] && [ "$1" = -l ] || return 94
    printf '%s\n' 'no crontab for root' >&2
    return 1
}
date() {
    if [ "$#" -eq 1 ] && [ "$1" = +%s ]; then printf '1795608000\n'; else command date "$@"; fi
}
cat() {
    case "${1:-}" in /proc/*/comm) return 1 ;; *) command cat "$@" ;; esac
}
vnstat() {
    return 94
}
forbidden() {
    printf '%s\n' "$1" >> "$F5_CLI_WORK/forbidden"
    return 94
}
flock() {
    forbidden flock
}
systemctl() {
    forbidden systemctl
}
shutdown() {
    forbidden shutdown
}
MOCK
    bash "$entry" explain --json > "$work/missing" 2>&1 || status=$?
    [ "$status" -eq 1 ] && [ ! -e "$installed" ] || return 1
    grep -Fq 'NTC 尚未安装' "$work/missing" || return 1
    mkdir -m 755 "$installed" || return 1
    sed -e "s|^WORK_DIR=.*|WORK_DIR=\"$work/state\"|" \
        -e "s|^DOG_CONFIG_FILE=.*|DOG_CONFIG_FILE=\"$work/no-dog\"|" \
        -e "s|^TC_BIN=.*|TC_BIN=''|" "$MONITOR_SCRIPT" > "$monitor" || return 1
    for script in "WORK_DIR=\"$work/state\"" "DOG_CONFIG_FILE=\"$work/no-dog\"" "TC_BIN=''"; do
        grep -Fxq "$script" "$monitor" || return 1
    done
    status=0
    bash "$entry" explain --json > "$work/explain.json" 2> "$work/explain-error" || status=$?
    [ "$status" -eq 1 ] || return 1
    grep -Fq '尚未配置' "$work/explain-error" || return 1
    bash "$entry" status --json > "$work/status.json" || return 1
    jq -es 'length == 2 and .[0] == .[1] and .[0].configured == false' \
        "$work/explain.json" "$work/status.json" >/dev/null || return 1
    [ "$(stat -c %a "$installed")" = 755 ] && [ ! -e "$work/state" ] && [ ! -e "$work/forbidden" ] && [ ! -e "$work/shared.lock" ]
}

test_ntc224_status_copy_preserves_json_detail() {
    local state work json_detail human_detail
    local COLUMNS=120 NO_COLOR=1
    for state in cron-unreadable shutdown; do
        work=$(mktemp -d "$TEST_ROOT/ntc224-status-$state.XXXXXX") || return 1
        ntc21_explain_fixture "$work" || return 1
        case "$state" in
            cron-unreadable)
                crontab() {
                    if [ "$#" -ne 1 ] || [ "$1" != -l ]; then
                        printf 'crontab\n' >> "$F5_WORK/forbidden"
                        return 94
                    fi
                    printf 'permission denied for fixture\n' >&2
                    return 1
                }
                json_detail='无法读取 root crontab，不能确认监控是否在运行'
                human_detail='无法读取定时任务，不能确认监控是否在运行'
                ;;
            shutdown)
                command sed -i 's/^STATUS=.*/STATUS=shutdown/' "$USAGE_STATE_FILE" || return 1
                command sed -i 's/^LIMIT_MODE=.*/LIMIT_MODE=shutdown/' "$CONFIG_FILE" || return 1
                json_detail='已达到阈值，按配置关机'
                human_detail='已达到触发线，按配置关机'
                ;;
        esac
        main --status --json > "$work/status.json" || return 1
        main --explain --json > "$work/explain.json" || return 1
        cmp -s "$work/status.json" "$work/explain.json" || return 1
        jq -e --arg detail "$json_detail" '.status.detail == $detail' "$work/status.json" >/dev/null || return 1
        main --status > "$work/status.txt" || return 1
        main --explain > "$work/explain.txt" || return 1
        grep -Fq -- "$human_detail" "$work/status.txt" || return 1
        grep -Fxq -- "原因：$human_detail" "$work/explain.txt" || return 1
        if [ "$state" = cron-unreadable ]; then
            grep -Fq '读不到定时任务' "$work/status.txt" || return 1
        fi
        [ ! -e "$work/forbidden" ] || return 1
    done
}

# 宽限与暂停的说法跟随超额处理：关机写“不关机”，整机限速写“不限速”；status/explain 的 JSON 详情始终是原文。
test_ntc224_grace_and_pause_copy_follow_action() {
    local work limit_mode state action other json_detail line surface status=0
    local COLUMNS=120 NO_COLOR=1
    for limit_mode in shutdown tc; do
        case "$limit_mode" in
            shutdown) action='不关机' other='不限速' ;;
            tc) action='不限速' other='不关机' ;;
        esac
        for state in grace paused; do
            work=$(mktemp -d "$TEST_ROOT/ntc224-copy-$limit_mode-$state.XXXXXX") || return 1
            ntc21_explain_fixture "$work" "$state" || return 1
            command sed -i "s/^LIMIT_MODE=.*/LIMIT_MODE=$limit_mode/" "$CONFIG_FILE" || return 1
            main --status > "$work/status.txt" || return 1
            main --explain > "$work/explain.txt" || return 1
            main --status --json > "$work/status.json" || return 1
            main --explain --json > "$work/explain.json" || return 1
            cmp -s "$work/status.json" "$work/explain.json" || return 1
            # 立即检查：一轮检查只换成读配置，结论由真实函数打印；日志缓冲不写任何文件。
            round_log_begin() { ROUND_LOG_BUFFER=''; }
            round_log_finish() { :; }
            run_monitor_round() { read_config --read-only; }
            monitor_check_now > "$work/check.txt" 2>&1 || return 1

            if [ "$state" = grace ]; then
                json_detail='到 11-25 12:10，期间只统计、不限速'
                line="宽限中，只统计$action"
                if ! grep -Fq "到 11-25 12:10，期间只统计、$action" "$work/status.txt"; then
                    printf '%s grace: status does not say %s\n' "$limit_mode" "$action" >&2
                    status=1
                fi
            else
                json_detail='流量照常统计（在「限制执行」里恢复）'
                line="已暂停限制，只统计$action"
                if ! grep -Fxq "当前执行状态：$line" "$work/explain.txt"; then
                    printf '%s paused: explain state does not say %s\n' "$limit_mode" "$action" >&2
                    status=1
                fi
            fi
            if ! grep -Fxq "最近执行记录：$line" "$work/explain.txt"; then
                printf '%s %s: explain record does not say %s\n' "$limit_mode" "$state" "$action" >&2
                status=1
            fi
            if ! grep -Fq "检查完成：本期已用 500 GB / 触发线 499 GB，$line。" "$work/check.txt"; then
                printf '%s %s: check does not say %s\n' "$limit_mode" "$state" "$action" >&2
                status=1
            fi
            for surface in status explain check; do
                if grep -Fq "$other" "$work/$surface.txt"; then
                    printf '%s %s: %s still says %s\n' "$limit_mode" "$state" "$surface" "$other" >&2
                    status=1
                fi
            done
            jq -e --arg detail "$json_detail" '.status.detail == $detail' "$work/status.json" >/dev/null || return 1
            [ ! -e "$work/forbidden" ] || return 1
        done
    done
    return "$status"
}

run_test 'UX status and explain keep legacy JSON details while using new terminal wording' test_ntc224_status_copy_preserves_json_detail
run_test 'grace and pause copy in status, explain and check follows the configured action' test_ntc224_grace_and_pause_copy_follow_action
run_root_test 'F5 public ntc explain dispatches without initializing the main or monitor work directory' test_ntc21_explain_public_cli_is_readonly
run_test 'F5 explain normal snapshot uses the status JSON values' test_ntc21_explain_normal_snapshot
run_test 'F5 explain limited snapshot separates records from live kernel evidence' test_ntc21_explain_limited_snapshot
run_test 'F5 explain grace snapshot is read-only' test_ntc21_explain_grace_snapshot
run_test 'F5 explain unconfigured snapshot fails without initializing' test_ntc21_explain_unconfigured_snapshot
run_test 'F5 explain disabled snapshot keeps the same accounting values' test_ntc21_explain_disabled_snapshot
run_test 'F5 unavailable vnStat returns nonzero even with a recent cached sample' test_ntc21_explain_unavailable_is_nonzero
run_test 'F5 live rx tx total max and timezone boundaries use real accounting' test_ntc21_explain_live_directions_and_timezone
run_test 'F5 status and explain leave configuration permissions and error logs untouched' test_ntc21_status_and_explain_config_read_is_readonly
run_test 'F5 paused and expired guards remain untouched and bad arguments fail' test_ntc21_explain_pause_expired_and_bad_arguments
