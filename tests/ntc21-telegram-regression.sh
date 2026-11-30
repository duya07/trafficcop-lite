#!/usr/bin/env bash
# Sourced by regression.sh; fixtures use its private TEST_ROOT and only curl/date/mv are mocked.
# shellcheck disable=SC2034,SC2317,SC2329

ntc21_tg_load() {
    local name
    for name in "$@"; do
        load_function "$TELEGRAM_SCRIPT" "$name" || return 1
    done
}

ntc21_tg_fixture() {
    WORK_DIR="$1"
    CRON_LOG="$1/cron.log"
    USAGE_STATE_FILE="$1/usage"
    PERIOD_STATE_FILE="$1/period"
    LAST_NOTIFICATION_FILE="$1/notification"
    LAST_DAILY_REPORT_FILE="$1/daily"
    MONITOR_HEALTH_FILE="$1/health"
    MONITOR_ALERT_STATE_FILE="$1/alert"
    MONITOR_ALERT_INTERVAL=21600
    MONITOR_STALE_SECONDS=600
    MACHINE_NAME=fixture-node
    BOT_TOKEN=123:fixture-token
    CHAT_ID=42
    DAILY_REPORT_TIME=08:00
    REPORT_TIMEZONE=UTC
    WARN_PERCENTS=80,90
    TG_DEBUG=false
    ntc21_tg_load read_current_traffic_state read_notification_state write_notification_state \
        write_daily_report_state commit_notification_state check_threshold_warnings merge_warn_levels \
        send_status_notification send_new_cycle_notification send_throttle_warning send_throttle_lifted \
        send_shutdown_warning build_threshold_warning_message build_daily_report_message threshold_line \
        limit_action_text traffic_period_lines traffic_status_label check_and_notify telegram_send_message \
        log_cron debug_log read_monitor_health check_monitor_health daily_report run_cron_daily_report || return 1
    curl() {
        command cat >/dev/null
        printf '%s\n' "$@" >> "$WORK_DIR/requests"
        if [ -f "$WORK_DIR/send-fails" ]; then return 28; fi
        if [ -f "$MONITOR_ALERT_STATE_FILE" ]; then
            command cat "$MONITOR_ALERT_STATE_FILE" >> "$WORK_DIR/alert-at-send"
        fi
        printf '%s\n' "$@" >> "$WORK_DIR/sent"
        printf '%s\n%s' '{"ok":true,"result":{}}' 200
    }
}

ntc21_tg_usage() {
    printf 'STATUS=normal\nPERIOD_START=2026-11-01\nPERIOD_END=2099-12-31\nUSAGE=%s\nTRAFFIC_LIMIT=500\nLIMIT_THRESHOLD=499\nUNIT=GB\nUPDATED_EPOCH=%s\n' \
        "$1" "$(date +%s)" > "$USAGE_STATE_FILE"
    printf '%s\n' 2026-11-01 > "$PERIOD_STATE_FILE"
}

test_ntc21_telegram_lower_thresholds_do_not_repeat() {
    local work
    work=$(mktemp -d "$TEST_ROOT/ntc21-tg-threshold.XXXXXX") || return 1
    ntc21_tg_fixture "$work" || return 1
    WARN_PERCENTS=90
    ntc21_tg_usage 475
    check_and_notify || return 1
    grep -Fq '本期用量已达到 90%' "$work/sent" || return 1
    printf '' > "$work/sent"

    # Removing the old high level must not retroactively send a newly added lower level.
    WARN_PERCENTS=80
    check_and_notify || return 1
    [ ! -s "$work/sent" ] || return 1
    grep -Fxq 'WARN_SENT=80,90' "$LAST_NOTIFICATION_FILE" || return 1

    # The same rule applies after usage drops below the historical high level.
    printf 'STATUS=正常\nCYCLE_EVENT=2026-11-01\nWARN_PERIOD=2026-11-01\nWARN_SENT=90\n' > "$LAST_NOTIFICATION_FILE"
    WARN_PERCENTS=80,90
    ntc21_tg_usage 410
    check_and_notify || return 1
    [ ! -s "$work/sent" ] || return 1
    grep -Fxq 'WARN_SENT=80,90' "$LAST_NOTIFICATION_FILE" || return 1

    # A genuinely higher new threshold still sends once and keeps the previous levels.
    WARN_PERCENTS=80,90,95
    ntc21_tg_usage 480
    check_and_notify || return 1
    check_and_notify || return 1
    [ "$(grep -c '本期用量已达到 95%' "$work/sent")" = 1 ] || return 1
    grep -Fxq 'WARN_SENT=80,90,95' "$LAST_NOTIFICATION_FILE"
}

test_ntc21_telegram_health_alert_state_is_transactional() {
    local work fixture_epoch previous
    work=$(mktemp -d "$TEST_ROOT/ntc21-tg-health.XXXXXX") || return 1
    ntc21_tg_fixture "$work" || return 1
    fixture_epoch=$(command date +%s)
    previous=$((fixture_epoch - MONITOR_ALERT_INTERVAL - 1))
    date() {
        if [ "$*" = +%s ]; then printf '%s\n' "$fixture_epoch"; else command date "$@"; fi
    }
    mv() {
        if [ "${*: -1}" = "$MONITOR_ALERT_STATE_FILE" ] && [ -f "$WORK_DIR/move-fails" ]; then
            return 1
        fi
        command mv "$@"
    }
    printf 'HEALTH=error\nREASON=fixture-error\nUPDATED_EPOCH=%s\n' "$fixture_epoch" > "$MONITOR_HEALTH_FILE"
    printf '%s\n' "$previous" > "$MONITOR_ALERT_STATE_FILE"

    # A failed atomic replacement leaves the previous record and performs no send.
    touch "$work/move-fails"
    if check_monitor_health; then return 1; fi
    assert_file_content "$previous" "$MONITOR_ALERT_STATE_FILE" || return 1
    assert_absent "$work/requests" || return 1
    rm -f "$work/move-fails"

    # Network failure restores the previous record, allowing the next invocation to retry.
    touch "$work/send-fails"
    if check_monitor_health; then return 1; fi
    assert_file_content "$previous" "$MONITOR_ALERT_STATE_FILE" || return 1
    assert_absent "$work/sent" || return 1
    rm -f "$work/send-fails"
    check_monitor_health || return 1
    check_monitor_health || return 1
    [ "$(grep -c '流量监控异常' "$work/sent")" = 1 ] || return 1
    assert_file_content "$fixture_epoch" "$work/alert-at-send" || return 1
    assert_file_content "$fixture_epoch" "$MONITOR_ALERT_STATE_FILE" || return 1
    [ "$(stat -c %a "$MONITOR_ALERT_STATE_FILE")" = 600 ] || return 1

    # Recovery clears the record; a subsequent failed first alert must restore absence.
    printf 'HEALTH=ok\nREASON=\nUPDATED_EPOCH=%s\n' "$fixture_epoch" > "$MONITOR_HEALTH_FILE"
    check_monitor_health || return 1
    assert_absent "$MONITOR_ALERT_STATE_FILE" || return 1
    printf 'HEALTH=error\nREASON=fixture-error\nUPDATED_EPOCH=%s\n' "$fixture_epoch" > "$MONITOR_HEALTH_FILE"
    touch "$work/send-fails"
    if check_monitor_health; then return 1; fi
    assert_absent "$MONITOR_ALERT_STATE_FILE" || return 1
    rm -f "$work/send-fails"
    check_monitor_health || return 1
    [ "$(grep -c '流量监控异常' "$work/sent")" = 2 ]
}

test_ntc21_telegram_stale_ok_health_gets_unavailable_daily() {
    local work fixture_epoch
    work=$(mktemp -d "$TEST_ROOT/ntc21-tg-stale-daily.XXXXXX") || return 1
    ntc21_tg_fixture "$work" || return 1
    fixture_epoch=$(command date +%s)
    date() {
        case "$*" in
            +%s) printf '%s\n' "$fixture_epoch" ;;
            +%H:%M) printf '%s\n' 08:00 ;;
            +%Y-%m-%d) printf '%s\n' 2026-11-30 ;;
            '+%H:%M %Y-%m-%d') printf '%s\n' '08:00 2026-11-30' ;;
            *) command date "$@" ;;
        esac
    }
    printf 'HEALTH=ok\nREASON=\nUPDATED_EPOCH=%s\n' "$((fixture_epoch - 3600))" > "$MONITOR_HEALTH_FILE"
    run_cron_daily_report || return 1
    [ "$DAILY_REPORT_RESULT" = unavailable_sent ] || return 1
    assert_file_content 2026-11-30 "$LAST_DAILY_REPORT_FILE" || return 1
    grep -Fq '实时流量状态不可用：监控已 60 分钟没有运行' "$work/sent" || return 1
    run_cron_daily_report || return 1
    [ "$(grep -c '每日流量报告' "$work/sent")" = 1 ] || return 1

    # A fresh successful health sample without traffic still waits for the first usage state.
    printf 'HEALTH=ok\nREASON=\nUPDATED_EPOCH=%s\n' "$fixture_epoch" > "$MONITOR_HEALTH_FILE"
    if daily_report; then return 1; fi
    [ "$DAILY_REPORT_RESULT" = no_data ] || return 1
    [ "$(grep -c '每日流量报告' "$work/sent")" = 1 ]
}

test_ntc21_telegram_daily_uses_one_clock_snapshot() {
    local work fixture_epoch
    work=$(mktemp -d "$TEST_ROOT/ntc21-tg-clock.XXXXXX") || return 1
    ntc21_tg_fixture "$work" || return 1
    fixture_epoch=$(command date -u -d '2026-12-01 00:00:00' +%s) || return 1
    date() {
        case "$*" in
            +%s) printf '%s\n' "$fixture_epoch" ;;
            +%H:%M|+%Y-%m-%d|'+%H:%M %Y-%m-%d')
                printf '%s\n' "$*" >> "$WORK_DIR/clock-reads"
                [ ! -f "$WORK_DIR/clock-fails" ] || return 1
                case "$*" in
                    +%H:%M) printf '%s\n' 23:59 ;;
                    +%Y-%m-%d) printf '%s\n' 2026-12-01 ;;
                    *)
                        if [ -f "$WORK_DIR/report-due" ]; then
                            printf '%s\n' '08:00 2026-12-01'
                        else
                            printf '%s\n' '00:00 2026-12-01'
                        fi
                        ;;
                esac
                ;;
            *) command date "$@" ;;
        esac
    }
    ntc21_tg_usage 100
    run_cron_daily_report || return 1
    assert_absent "$work/sent" || return 1
    assert_absent "$LAST_DAILY_REPORT_FILE" || return 1
    [ "$(wc -l < "$work/clock-reads")" = 1 ] || return 1

    touch "$work/report-due"
    run_cron_daily_report || return 1
    run_cron_daily_report || return 1
    assert_file_content 2026-12-01 "$LAST_DAILY_REPORT_FILE" || return 1
    [ "$(grep -c '每日流量报告' "$work/sent")" = 1 ] || return 1

    # A failed clock read must return failure without reserving or sending a daily report.
    rm -f "$LAST_DAILY_REPORT_FILE" "$work/sent"
    touch "$work/clock-fails"
    if run_cron_daily_report; then return 1; fi
    assert_absent "$LAST_DAILY_REPORT_FILE" || return 1
    assert_absent "$work/sent"
}

test_ntc21_telegram_invalid_alert_marker_is_not_restored() {
    local work fixture_epoch invalid
    work=$(mktemp -d "$TEST_ROOT/ntc21-tg-invalid-alert.XXXXXX") || return 1
    ntc21_tg_fixture "$work" || return 1
    fixture_epoch=$(command date +%s)
    date() {
        if [ "$*" = +%s ]; then printf '%s\n' "$fixture_epoch"; else command date "$@"; fi
    }
    printf 'HEALTH=error\nREASON=fixture-error\nUPDATED_EPOCH=%s\n' "$fixture_epoch" > "$MONITOR_HEALTH_FILE"
    for invalid in '' 'fixture-corrupt-marker'; do
        printf '%s' "$invalid" > "$MONITOR_ALERT_STATE_FILE"
        touch "$work/send-fails"
        if check_monitor_health; then return 1; fi
        assert_absent "$MONITOR_ALERT_STATE_FILE" || return 1
        rm -f "$work/send-fails"
        check_monitor_health || return 1
        assert_file_content "$fixture_epoch" "$MONITOR_ALERT_STATE_FILE" || return 1
        check_monitor_health || return 1
    done
    [ "$(grep -c '流量监控异常' "$work/sent")" = 2 ]
}

run_test 'Telegram invalid health alert markers are removed after a failed send (2.1)' test_ntc21_telegram_invalid_alert_marker_is_not_restored
run_test 'Telegram lower warning levels never repeat after a higher alert (2.1)' test_ntc21_telegram_lower_thresholds_do_not_repeat
run_test 'Telegram health alerts persist the rate-limit state before sending and roll back failures (2.1)' test_ntc21_telegram_health_alert_state_is_transactional
run_test 'Telegram stale last-ok health sends one unavailable daily report (2.1)' test_ntc21_telegram_stale_ok_health_gets_unavailable_daily
run_test 'Telegram daily date and time come from one clock snapshot (2.1)' test_ntc21_telegram_daily_uses_one_clock_snapshot
