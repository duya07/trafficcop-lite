#!/usr/bin/env bash
# F1：真实向导/CLI接受起始日后提示，只桩外部ip与事务起点mktemp。
# shellcheck disable=SC2016,SC2034,SC2317,SC2329

ntc21_start_day_fixture() {
    local work="$1"
    # shellcheck source=/dev/null
    source "$MONITOR_SCRIPT"
    WORK_DIR="$work"
    CONFIG_FILE="$work/config"
    LOG_FILE="$work/log"
    MAIN_INTERFACE='ntc-fixture0'
    TRAFFIC_MODE=total
    TRAFFIC_PERIOD=monthly
    PERIOD_START_DAY=1
    PERIOD_START_MONTH=1
    TRAFFIC_UNIT=decimal
    TRAFFIC_LIMIT=100
    TRAFFIC_TOLERANCE=0
    LIMIT_MODE=tc
    LIMIT_SPEED=20
    TC_BOOT_GRACE_MINUTES=10
    ip() {
        [ "$*" = 'link show ntc-fixture0' ]
    }
}

ntc21_start_day_case() {
    local kind="$1" day="$2"
    (
        local work status=0 count expected=0 hint
        work=$(command mktemp -d "$TEST_ROOT/ntc21-start-day.XXXXXX") || exit 1
        ntc21_start_day_fixture "$work" || exit 1
        hint='小月没有这一天，会在当月最后一天结算'
        case "$day" in 29|30|31) expected=1 ;; esac
        if [ "$kind" = wizard ]; then
            config_wizard_collect > "$work/output" 2>&1 < <(printf '\n\n\n%s\n' "$day") || status=$?
            [ "$status" -eq 1 ] || exit 1
        else
            mktemp() {
                printf '%s\n' "$*" >> "$work/transaction-calls"
                return 1
            }
            config_set_cli --start-day "$day" --start-day "$day" --interface ntc-fixture0 --limit 100 --tolerance 0 \
                > "$work/output" 2>&1 < /dev/null || status=$?
            [ "$status" -eq 1 ] || exit 1
            grep -Fxq -- "-d $work/.initial-config-transaction.XXXXXX" "$work/transaction-calls" || exit 1
        fi
        [ "$PERIOD_START_DAY" = "$day" ] || exit 1
        [ ! -e "$CONFIG_FILE" ] || exit 1
        count=$(awk -v hint="$hint" '$0 == hint { n++ } END { print n+0 }' "$work/output")
        if [ "$count" -ne "$expected" ]; then
            printf '%s day=%s hint count=%s expected=%s\n' "$kind" "$day" "$count" "$expected" >&2
            exit 1
        fi
    )
}

test_ntc21_start_day_wizard_hint_once() {
    local day
    for day in 1 28 29 30 31; do
        ntc21_start_day_case wizard "$day" || return 1
    done
}

test_ntc21_start_day_cli_hint_once() {
    local day
    for day in 1 28 29 30 31; do
        ntc21_start_day_case cli "$day" || return 1
    done
}

run_test 'F1 wizard explains short months once after accepting 29/30/31' test_ntc21_start_day_wizard_hint_once
run_test 'F1 CLI explains short months once without duplicate option echoes' test_ntc21_start_day_cli_hint_once
