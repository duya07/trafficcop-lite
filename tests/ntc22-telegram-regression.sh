#!/usr/bin/env bash
# T2 integration tests. Only external curl/date/crontab are replaced; no real notification or cron writes.
# shellcheck disable=SC2034,SC2317,SC2329

ntc22_tg_fixture() {
    source "$ROOT_DIR/trafficcop-lite-telegram.sh"
    WORK_DIR=$(mktemp -d "$TEST_ROOT/ntc22-tg.XXXXXX") || return 1
    CONFIG_FILE="$WORK_DIR/config"
    LAST_NOTIFICATION_FILE="$WORK_DIR/last_traffic_notification"
    LAST_DAILY_REPORT_FILE="$WORK_DIR/last_daily_report"
    MONITOR_ALERT_STATE_FILE="$WORK_DIR/last_monitor_alert"
    PERIOD_STATE_FILE="$WORK_DIR/period"
    USAGE_STATE_FILE="$WORK_DIR/usage"
    MONITOR_HEALTH_FILE="$WORK_DIR/health"
    CRON_LOG="$WORK_DIR/cron.log"
    TG_LOCK_FILE="$WORK_DIR/tg.lock"
    BOT_TOKEN=123:synthetic-token CHAT_ID=42 CHAT_IDS='' MACHINE_NAME=fixture-node
    DAILY_REPORT_TIME=08:00 REPORT_TIMEZONE=UTC WARN_PERCENTS=off TG_DISABLED=false
    TG_ACTIVE_RECIPIENT='' TG_LOCK_HELD=false
    NTC22_EPOCH=1795608000
    cat > "$CONFIG_FILE" <<'CONFIG'
CONFIG_FORMAT=plain-v2
BOT_TOKEN=123:synthetic-token
CHAT_ID=42
CHAT_IDS=42,-10042
MACHINE_NAME=fixture-node
DAILY_REPORT_TIME=08:00
REPORT_TIMEZONE=UTC
WARN_PERCENTS=off
TG_DISABLED=false
CONFIG
    chmod 600 "$CONFIG_FILE"
    printf '2026-11-01\n' > "$PERIOD_STATE_FILE"
    ntc22_tg_usage normal 100
    printf 'HEALTH=ok\nREASON=\nUPDATED_EPOCH=%s\n' "$NTC22_EPOCH" > "$MONITOR_HEALTH_FILE"
    date() {
        if [[ " $* " == *' -d '* ]]; then command date "$@"; return; fi
        command date -u -d "@$NTC22_EPOCH" "$@"
    }
    crontab() {
        [ "${1:-}" = -l ] || return 90
        printf '# fixture only\n'
    }
    systemctl() {
        return 91
    }
    shutdown() {
        return 92
    }
    curl() {
        local chat='' text='' arg
        command cat >/dev/null
        while [ "$#" -gt 0 ]; do
            arg="$1"; shift
            if [ "$arg" = --data-urlencode ]; then
                case "$1" in chat_id=*) chat=${1#chat_id=} ;; text=*) text=${1#text=} ;; esac
                shift
            fi
        done
        jq -nc --arg chat "$chat" --arg text "$text" --arg primary "$CHAT_ID" \
            '{chat:$chat,text:$text,primary:$primary}' >> "$WORK_DIR/requests"
        if [ -f "$WORK_DIR/migrate" ] && [ "$chat" = -10042 ]; then
            printf '%s\n400' '{"ok":false,"parameters":{"migrate_to_chat_id":-10099}}'
        elif grep -Fxq -- "$chat" "$WORK_DIR/fail" 2>/dev/null; then
            return 28
        else
            jq -nc --arg chat "$chat" --arg text "$text" '{chat:$chat,text:$text}' >> "$WORK_DIR/sent"
            printf '%s\n200' '{"ok":true,"result":{}}'
        fi
    }
}

ntc22_tg_usage() {
    printf 'STATUS=%s\nPERIOD_START=2026-11-01\nPERIOD_END=2026-11-30\nUSAGE=%s\nTRAFFIC_LIMIT=500\nLIMIT_THRESHOLD=499\nUNIT=GB\nUPDATED_EPOCH=%s\n' "$1" "$2" "$NTC22_EPOCH" > "$USAGE_STATE_FILE"
}

ntc22_tg_cron() {
    local rc=0
    main -cron >/dev/null || rc=$?
    release_running_lock
    return "$rc"
}

ntc22_tg_sent_count() {
    if [ ! -s "$WORK_DIR/sent" ]; then printf 0; return; fi
    jq -s --arg chat "$1" --arg text "$2" '[.[] | select(.chat == $chat and (.text | contains($text)))] | length' "$WORK_DIR/sent"
}

test_ntc22_recipients_config_validation() {
    local before ids output
    ntc22_tg_fixture || return 1
    output=$(main --recipients '42, -10042 42 @fixture_chan') || return 1
    read_config || return 1
    [ "$CHAT_IDS" = '42,-10042,@fixture_chan' ] && [ "$CHAT_ID" = 42 ] || return 1
    [[ "$output" != *'-10042'* && "$output" != *'@fixture_chan'* ]] || return 1
    before=$(sha256sum "$CONFIG_FILE")
    for ids in '' '42,wrong!' '42;touch /tmp/nope' '1,2,3,4,5,6,7,8,9,10,11'; do
        if main --recipients "$ids" >/dev/null 2>&1; then return 1; fi
        [ "$(sha256sum "$CONFIG_FILE")" = "$before" ] || return 1
    done
    main --recipients '1,2,3,4,5,6,7,8,9,10' >/dev/null || return 1
    [ "$(ntc_kv "$CONFIG_FILE" CHAT_IDS)" = '1,2,3,4,5,6,7,8,9,10' ] || return 1
    : > "$WORK_DIR/sent"
    main --test >/dev/null || return 1
    [ "$(jq -s 'length' "$WORK_DIR/sent")" = 10 ]
}

test_ntc22_recipients_retry_is_independent() {
    local event
    ntc22_tg_fixture || return 1
    # First run seeds all pre-existing receivers before any sends.
    ntc22_tg_cron || return 1
    : > "$WORK_DIR/sent"
    printf '%s\n' -10042 > "$WORK_DIR/fail"
    WARN_PERCENTS=80,90
    sed -i 's/WARN_PERCENTS=off/WARN_PERCENTS=80,90/' "$CONFIG_FILE"
    ntc22_tg_usage limited 499
    printf 'HEALTH=error\nREASON=fixture-error\nUPDATED_EPOCH=%s\n' "$NTC22_EPOCH" > "$MONITOR_HEALTH_FILE"
    # Daily was sent by the initial round; make a new report day without changing the traffic period.
    NTC22_EPOCH=$((NTC22_EPOCH + 86400))
    ntc22_tg_usage limited 499
    printf 'HEALTH=error\nREASON=fixture-error\nUPDATED_EPOCH=%s\n' "$NTC22_EPOCH" > "$MONITOR_HEALTH_FILE"
    ntc22_tg_cron || true
    for event in 限速警告 '本期用量已达到 90%' 流量监控异常 每日流量报告; do
        [ "$(ntc22_tg_sent_count 42 "$event")" -ge 1 ] || return 1
        [ "$(ntc22_tg_sent_count -10042 "$event")" = 0 ] || return 1
    done
    cp "$WORK_DIR/sent" "$WORK_DIR/first-sent"
    rm -f "$WORK_DIR/fail"
    ntc22_tg_cron || return 1
    for event in 限速警告 '本期用量已达到 90%' 流量监控异常; do
        [ "$(ntc22_tg_sent_count 42 "$event")" = 1 ] || return 1
        [ "$(ntc22_tg_sent_count -10042 "$event")" = 1 ] || return 1
    done
    [ "$(ntc22_tg_sent_count 42 每日流量报告)" = 1 ] || return 1
    [ "$(ntc22_tg_sent_count -10042 每日流量报告)" = 1 ] || return 1
    ntc22_tg_usage normal 100
    printf 'HEALTH=ok\nREASON=\nUPDATED_EPOCH=%s\n' "$NTC22_EPOCH" > "$MONITOR_HEALTH_FILE"
    ntc22_tg_cron || return 1
    [ "$(ntc22_tg_sent_count 42 限速解除)" = 1 ] && [ "$(ntc22_tg_sent_count -10042 限速解除)" = 1 ] || return 1
    [ "$(ntc22_tg_sent_count 42 监控已恢复)" = 1 ] && [ "$(ntc22_tg_sent_count -10042 监控已恢复)" = 1 ]
}

test_ntc22_recipients_legacy_migration_and_addition() {
    local root path
    ntc22_tg_fixture || return 1
    sed -i 's/WARN_PERCENTS=off/WARN_PERCENTS=80,90/' "$CONFIG_FILE"
    ntc22_tg_usage limited 499
    printf 'STATUS=限速\nCYCLE_EVENT=2026-11-01\nWARN_PERIOD=2026-11-01\nWARN_SENT=80,90\n' > "$LAST_NOTIFICATION_FILE"
    printf '2026-11-25\n' > "$LAST_DAILY_REPORT_FILE"
    ntc22_tg_cron || return 1
    [ ! -s "$WORK_DIR/sent" ] || return 1
    main --recipients '42,-10042,@fixture_chan' >/dev/null || return 1
    ntc22_tg_cron || return 1
    [ ! -s "$WORK_DIR/sent" ] || return 1
    main --test >/dev/null || return 1
    [ "$(ntc22_tg_sent_count @fixture_chan 测试消息)" = 1 ] || return 1
    root="$WORK_DIR/telegram-recipients"
    path="$root/$(printf '%s' -10042 | sha256sum | cut -d' ' -f1)"
    [ -d "$path" ] && [ "$(stat -c %a "$path")" = 700 ] || return 1
    [ "$(stat -c %a "$path/last_traffic_notification")" = 600 ] || return 1
    main --recipients '42,@fixture_chan' >/dev/null || return 1
    [ ! -e "$path" ] || return 1
    main --recipients '@fixture_chan,42' >/dev/null || return 1
    [ "$(ntc_kv "$CONFIG_FILE" CHAT_ID)" = @fixture_chan ] || return 1
    [ "$(find "$root" -mindepth 1 -maxdepth 1 -type d | wc -l)" = 2 ]
}

test_ntc22_recipients_group_migration_is_local() {
    ntc22_tg_fixture || return 1
    ntc22_tg_cron || return 1
    : > "$WORK_DIR/requests"
    touch "$WORK_DIR/migrate"
    main --test >/dev/null || return 1
    [ "$(ntc_kv "$CONFIG_FILE" CHAT_IDS)" = '42,-10099' ] || return 1
    [ "$(ntc_kv "$CONFIG_FILE" CHAT_ID)" = 42 ] || return 1
    if ! jq -es 'map(.chat) == ["42", "-10042", "-10099"] and last.primary == "42"' \
            "$WORK_DIR/requests" >/dev/null; then
        printf 'migration retry did not address the new chat while keeping the first CHAT_ID\n' >&2
        return 1
    fi
    [ "$(ntc22_tg_sent_count 42 测试消息)" = 1 ] || return 1
    [ "$(ntc22_tg_sent_count -10099 测试消息)" = 1 ] || return 1
    ntc22_tg_cron || return 1
    [ "$(ntc22_tg_sent_count -10099 每日流量报告)" = 0 ]
}

test_ntc22_recipients_single_body_unchanged() {
    local expected actual
    ntc22_tg_fixture || return 1
    sed -i '/^CHAT_IDS=/d' "$CONFIG_FILE"
    main --test >/dev/null || return 1
    expected=$'🔔 [fixture-node]测试消息\n收到这条消息，说明 NTC 的 Telegram 通知可以正常推送。\n每日报告：08:00（UTC）\n阈值预警：已关闭'
    actual=$(jq -rs '.[0].text' "$WORK_DIR/sent")
    [ "$actual" = "$expected" ] && [ "$(wc -l < "$WORK_DIR/sent")" = 1 ]
}

test_ntc22_recipients_update_backup_and_rollback() {
    local work backup action before name
    local -a backups=()
    for action in update telegram-rollback; do
        work=$(mktemp -d "$TEST_ROOT/ntc22-update-state.XXXXXX") || return 1
        ntc21_lifecycle_prepare "$work" || return 1
        mkdir -m 700 "$work/install/telegram-recipients" "$work/install/telegram-recipients/fixture" || return 1
        printf '2026-11-25\n' > "$work/install/telegram-recipients/fixture/last_daily_report"
        printf 'STATUS=正常\n' > "$work/install/last_traffic_notification"
        printf '2026-11-25\n' > "$work/install/last_daily_report"
        printf '1795608000\n' > "$work/install/last_monitor_alert"
        chmod 600 "$work/install/telegram-recipients/fixture/last_daily_report" "$work/install"/last_*
        before=$(sha256sum "$work/install/telegram-recipients/fixture/last_daily_report")
        if [ "$action" = update ]; then
            ntc21_lifecycle_spawn "$work" new "$action" > "$work/output" 2>&1 || return 1
        else
            if ntc21_lifecycle_spawn "$work" new "$action" > "$work/output" 2>&1; then return 1; fi
            [ -f "$work/telegram-fault" ] || return 1
        fi
        [ "$(sha256sum "$work/install/telegram-recipients/fixture/last_daily_report")" = "$before" ] || return 1
        backups=("$work/install"/backups/scripts-*)
        backup="${backups[0]}/telegram-delivery-state"
        [ -f "$backup/.complete" ] || return 1
        for name in last_traffic_notification last_daily_report last_monitor_alert; do
            cmp -s "$work/install/$name" "$backup/$name" || return 1
        done
        cmp -s "$work/install/telegram-recipients/fixture/last_daily_report" "$backup/telegram-recipients/fixture/last_daily_report" || return 1
        [ "$(stat -c %a "$backup/telegram-recipients")" = 700 ] || return 1
        [ "$(stat -c %a "$backup/telegram-recipients/fixture/last_daily_report")" = 600 ] || return 1
    done
}

test_ntc22_recipient_seed_failure_is_not_published() {
    ntc22_tg_fixture || return 1
    sed -i 's/^CHAT_IDS=.*/CHAT_IDS=42/' "$CONFIG_FILE" || return 1
    ntc22_tg_cron || return 1
    local destination fixture_dir="$WORK_DIR"
    destination=$(recipient_state_dir -10042) || return 1
    mv() {
        local last="${*: -1}"
        if [[ "$last" == "$WORK_DIR"/telegram-recipients/*/last_traffic_notification ]] && [ ! -f "$fixture_dir/seed-fault" ]; then
            : > "$fixture_dir/seed-fault"
            return 1
        fi
        command mv "$@"
    }
    if main --recipients '42,-10042' > "$WORK_DIR/seed-out" 2>&1; then return 1; fi
    [ -f "$WORK_DIR/seed-fault" ] && [ ! -e "$destination" ] || return 1
    grep -Fxq CHAT_ID=42 "$CONFIG_FILE" || return 1
    ! grep -Fq CHAT_IDS=42,-10042 "$CONFIG_FILE" || return 1
    main --recipients '42,-10042' > "$WORK_DIR/seed-out" 2>&1 || return 1
    [ -f "$destination/last_traffic_notification" ] || return 1
    [ "$(stat -c %a "$destination")" = 700 ]
}

test_ntc22_recipients_logs_show_each_result() {
    ntc22_tg_fixture || return 1
    printf '%s\n' -10042 > "$WORK_DIR/fail"
    if main --test >/dev/null 2>&1; then return 1; fi
    grep -Fq "接收者 $(ntc_mask 42)：发送成功" "$CRON_LOG" || return 1
    grep -Fq "接收者 $(ntc_mask -10042)：连接 Telegram 超时" "$CRON_LOG" || return 1
    ! grep -Eq '接收者 (42|-10042)：|synthetic-token' "$CRON_LOG"
}

run_test 'NTC recipient logs distinguish each masked success and failure (2.2)' test_ntc22_recipients_logs_show_each_result
run_test 'NTC recipient seed failures do not publish a partial baseline (2.2)' test_ntc22_recipient_seed_failure_is_not_published
run_test 'NTC updates back up and roll back recipient delivery markers (2.2)' test_ntc22_recipients_update_backup_and_rollback
run_test 'NTC Telegram recipient lists validate atomically and mask every destination (2.2)' test_ntc22_recipients_config_validation
run_test 'NTC Telegram automatic notifications retry only failed destinations (2.2)' test_ntc22_recipients_retry_is_independent
run_test 'NTC Telegram migrates old markers and seeds additions without replay (2.2)' test_ntc22_recipients_legacy_migration_and_addition
run_test 'NTC Telegram group migration changes only its destination (2.2)' test_ntc22_recipients_group_migration_is_local
run_test 'NTC Telegram single-recipient test message stays byte-identical (2.2)' test_ntc22_recipients_single_body_unchanged

test_ntc22_migration_failure_keeps_existing_destination_state() {
    ntc22_tg_fixture || return 1
    main --recipients '42,-10042,-10099' >/dev/null || return 1
    ntc22_tg_cron || return 1
    local old_dir new_dir before old_before
    old_dir=$(recipient_state_dir -10042) || return 1
    new_dir=$(recipient_state_dir -10099) || return 1
    before=$(sha256sum "$new_dir/last_traffic_notification") || return 1
    old_before=$(sha256sum "$old_dir/last_traffic_notification") || return 1
    touch "$WORK_DIR/migrate"
    mv() {
        if [ "${*: -1}" = "$CONFIG_FILE" ] && [ ! -e "$WORK_DIR/migration-write-fault" ]; then
            : > "$WORK_DIR/migration-write-fault"
            return 1
        fi
        command mv "$@"
    }
    if main --test >/dev/null 2>&1; then return 1; fi
    [ -f "$WORK_DIR/migration-write-fault" ] || return 1
    if [ ! -d "$old_dir" ] || [ ! -d "$new_dir" ]; then
        printf 'existing destination directory disappeared after migration rollback\n' >&2
        return 1
    fi
    [ "$(sha256sum "$new_dir/last_traffic_notification")" = "$before" ] || return 1
    [ "$(sha256sum "$old_dir/last_traffic_notification")" = "$old_before" ] || return 1
    if compgen -G "$WORK_DIR/.telegram-migrate.*" >/dev/null; then return 1; fi
    grep -Fxq 'CHAT_IDS=42,-10042,-10099' "$CONFIG_FILE"
}
run_test 'NTC failed group migration leaves an existing destination intact (2.2)' test_ntc22_migration_failure_keeps_existing_destination_state

test_ntc22_migration_to_existing_recipient_does_not_duplicate() {
    local mode ids
    for mode in manual automatic; do
        for ids in '42,-10042,-10099' '42,-10099,-10042'; do
            ntc22_tg_fixture || return 1
            main --recipients "$ids" >/dev/null || return 1
            ntc22_tg_cron || return 1
            touch "$WORK_DIR/migrate"
            : > "$WORK_DIR/sent"
            if [ "$mode" = manual ]; then
                main --test >/dev/null || return 1
                [ "$(ntc22_tg_sent_count -10099 测试消息)" = 1 ] || return 1
            else
                ntc22_tg_usage limited 499
                sed -i 's/WARN_PERCENTS=off/WARN_PERCENTS=80,90/' "$CONFIG_FILE"
                ntc22_tg_cron || return 1
                ntc22_tg_cron || return 1
                [ "$(ntc22_tg_sent_count -10099 限速警告)" = 1 ] || return 1
                [ "$(ntc22_tg_sent_count -10099 '本期用量已达到 90%')" = 1 ] || return 1
            fi
            [ "$(ntc_kv "$CONFIG_FILE" CHAT_IDS)" = '42,-10099' ] || return 1
        done
    done
}
run_test 'NTC group migration to an existing recipient does not duplicate delivery (2.2)' test_ntc22_migration_to_existing_recipient_does_not_duplicate

test_ntc22_update_takes_tg_lock_before_first_activation() {
    local work updater_pid status=0 backup
    local -a backups=()
    work=$(mktemp -d "$TEST_ROOT/ntc22-first-activation.XXXXXX") || return 1
    ntc21_lifecycle_prepare "$work" || return 1
    [ ! -e "$work/install/telegram-recipients" ] || return 1
    ntc21_lifecycle_spawn "$work" old update > "$work/update-output" 2>&1 &
    updater_pid=$!
    if ! ntc21_lifecycle_wait "$work/old-paused"; then
        : > "$work/release-old"
        wait "$updater_pid" || true
        return 1
    fi
    # 真实更新在候选全部验证后暂停；首次激活也必须被同一把真实 TG 锁挡住。
    if command flock -n "$work/install/tg_notifier.lock" true; then
        printf 'update did not hold the Telegram lock before first activation\n' >&2
        status=1
    fi
    : > "$work/release-old"
    wait "$updater_pid" || status=1
    [ ! -e "$work/install/telegram-recipients" ] || status=1
    backups=("$work/install"/backups/scripts-*)
    backup="${backups[0]}/telegram-delivery-state"
    # 没有接收者目录时 helper 早退，不制造不完整快照；更新仍须完整成功。
    [ ! -e "$backup" ] || status=1
    grep -Fxq 'SCRIPT_VERSION="2.1.0"' "$work/install/trafficcop-lite.sh" || status=1
    command flock -n "$work/install/tg_notifier.lock" true || status=1
    return "$status"
}

test_ntc22_update_tg_lock_failure_is_nonmutating_without_recipients() {
    local work before
    work=$(mktemp -d "$TEST_ROOT/ntc22-first-lock-fail.XXXXXX") || return 1
    ntc21_lifecycle_prepare "$work" || return 1
    before=$(sha256sum "$work/install"/trafficcop-lite*.sh) || return 1
    if ntc21_lifecycle_spawn "$work" new telegram-lock-fail > "$work/output" 2>&1; then return 1; fi
    [ -f "$work/telegram-lock-failed" ] && [ ! -e "$work/download-new" ] || return 1
    [ "$(sha256sum "$work/install"/trafficcop-lite*.sh)" = "$before" ] || return 1
    [ ! -e "$work/install/backups" ] && [ ! -e "$work/install/telegram-recipients" ] || return 1
    command flock -n "$work/install/tg_notifier.lock" true || return 1
    command flock -n "$work/lifecycle.lock" true
}

test_ntc22_update_absent_delivery_state_and_cold_install() {
    local work before
    work=$(mktemp -d "$TEST_ROOT/ntc22-no-delivery.XXXXXX") || return 1
    ntc21_lifecycle_prepare "$work" || return 1
    WORK_DIR="$work/install"
    load_function "$ROOT_DIR/trafficcop-lite.sh" backup_telegram_delivery_state || return 1
    printf 'synthetic legacy marker\n' > "$WORK_DIR/last_daily_report"
    before=$(sha256sum "$WORK_DIR/last_daily_report") || return 1
    backup_telegram_delivery_state "$work/not-created-backup" || return 1
    [ ! -e "$work/not-created-backup" ] || return 1
    [ "$(sha256sum "$WORK_DIR/last_daily_report")" = "$before" ] || return 1
    # 冷安装原本在 locked 函数内建目录；前移 TG 锁后仍必须支持不存在的 WORK_DIR。
    mv "$work/install" "$work/original-install" || return 1
    ntc21_lifecycle_spawn "$work" new update > "$work/output" 2>&1 || return 1
    grep -Fxq 'SCRIPT_VERSION="2.2.0"' "$work/install/trafficcop-lite.sh" || return 1
    [ -f "$work/install/tg_notifier.lock" ]
}
run_test 'NTC update holds the Telegram lock before first recipient activation (2.2)' test_ntc22_update_takes_tg_lock_before_first_activation
run_test 'NTC Telegram lock failure aborts update before downloads without recipients (2.2)' test_ntc22_update_tg_lock_failure_is_nonmutating_without_recipients
run_test 'NTC delivery backup skips absent state and update keeps cold installs working (2.2)' test_ntc22_update_absent_delivery_state_and_cold_install

# 真实 --recipients，分别故障在清除旧目录、准备兼容标记、发布标记与提交配置。
test_ntc221_recipient_save_rolls_back() {
    local failure work before old_dir old_key keep_dir keep_inode requested='-10042,@fixture_chan' result=0
    local -a state=(config telegram-recipients last_traffic_notification last_daily_report last_monitor_alert)
    for failure in prune projection publish config; do
        (
            ntc22_tg_fixture || exit 1
            work="$WORK_DIR"
            ntc22_tg_cron || exit 1
            old_dir=$(recipient_state_dir 42) || exit 1
            old_key=${old_dir##*/}
            keep_dir=$(recipient_state_dir -10042) || exit 1
            keep_inode=$(stat -c %i "$keep_dir") || exit 1
            # 两位旧接收者和兼容标记各自保留不同的已送达记录。
            printf '2026-11-24\n' > "$keep_dir/last_daily_report" || exit 1
            printf '1795608000\n' > "$MONITOR_ALERT_STATE_FILE" || exit 1
            chmod 600 "$MONITOR_ALERT_STATE_FILE" || exit 1
            mkdir "$work/before" || exit 1
            for before in "${state[@]}"; do cp -a -- "$work/$before" "$work/before/" || exit 1; done
            : > "$work/sent"
            rm() {
                if [ "$failure" = prune ] && [[ "${*: -1}" == */telegram-recipients/"$old_key" ]] && [ ! -f "$work/fault" ]; then
                    : > "$work/fault"
                    return 1
                fi
                command rm "$@"
            }
            cp() {
                if [ "$failure" = projection ] && [[ "${*: -1}" == */last_traffic_notification.tmp.* ]] && [ ! -f "$work/fault" ]; then
                    : > "$work/fault"
                    return 1
                fi
                command cp "$@"
            }
            mv() {
                if [ ! -f "$work/fault" ]; then
                    case "$failure:${*: -1}" in
                        "publish:$work/last_daily_report"|"config:$CONFIG_FILE")
                            : > "$work/fault"
                            return 1
                            ;;
                    esac
                fi
                command mv "$@"
            }
            if main --recipients "$requested" > "$work/save-out" 2>&1; then
                printf '%s fault reported a successful save\n' "$failure" >&2
                exit 1
            fi
            if [ ! -f "$work/fault" ]; then
                printf '%s fault was not reached\n' "$failure" >&2
                exit 1
            fi
            for before in "${state[@]}"; do
                if ! diff -qr "$work/before/$before" "$work/$before"; then
                    printf '%s fault changed %s after a failed save\n' "$failure" "$before" >&2
                    exit 1
                fi
                [ "$(stat -c %a "$work/before/$before")" = "$(stat -c %a "$work/$before")" ] || exit 1
            done
            [ ! -s "$work/sent" ] || exit 1
            if compgen -G "$work/.telegram-save.*" >/dev/null; then exit 1; fi
            main --recipients "$requested" > "$work/retry-out" 2>&1 || exit 1
            grep -Fxq "CHAT_IDS=$requested" "$CONFIG_FILE" || exit 1
            [ ! -e "$old_dir" ] || exit 1
            [ -f "$(recipient_state_dir @fixture_chan)/last_traffic_notification" ] || exit 1
            [ "$(stat -c %i "$keep_dir")" = "$keep_inode" ] || exit 1
            cmp -s "$LAST_DAILY_REPORT_FILE" "$keep_dir/last_daily_report"
        ) || result=1
    done
    return "$result"
}
run_test 'failed Telegram saves keep the configuration and delivery markers (2.2.1)' test_ntc221_recipient_save_rolls_back

test_ntc221_migrated_recipient_restarts_at_current_usage() {
    local old_dir new_dir old_result=0 snapshot
    ntc22_tg_fixture || return 1
    main --recipients '42,-10042,-10099' >/dev/null || return 1
    sed -i 's/^WARN_PERCENTS=.*/WARN_PERCENTS=80,90/' "$CONFIG_FILE" || return 1
    ntc22_tg_cron || return 1
    old_dir=$(recipient_state_dir -10042) || return 1
    new_dir=$(recipient_state_dir -10099) || return 1
    [ -f "$old_dir/last_traffic_notification" ] || return 1
    snapshot=$(sha256sum "$new_dir/last_traffic_notification") || return 1
    ntc22_tg_usage normal 460 || return 1
    touch "$WORK_DIR/migrate" || return 1
    main --test >/dev/null || return 1
    [ "$(ntc_kv "$CONFIG_FILE" CHAT_IDS)" = '42,-10099' ] || return 1
    [ "$(sha256sum "$new_dir/last_traffic_notification")" = "$snapshot" ] || return 1
    if [ -e "$old_dir" ]; then
        printf 'migration to an existing recipient left the old delivery directory\n' >&2
        old_result=1
    fi
    rm -f -- "${WORK_DIR:?}/migrate" || return 1
    : > "$WORK_DIR/sent"
    main --recipients '42,-10099,-10042' >/dev/null || return 1
    if [ "$(ntc_kv "$old_dir/last_traffic_notification" WARN_SENT)" != 80,90 ]; then
        printf 're-added old ID did not start at the current warning thresholds\n' >&2
        old_result=1
    fi
    ntc22_tg_cron || return 1
    if [ "$(ntc22_tg_sent_count -10042 流量预警)" != 0 ]; then
        printf 're-added old ID replayed a warning it should skip\n' >&2
        old_result=1
    fi
    return "$old_result"
}
run_test 'Telegram migration retires the old ID and re-add starts at current usage (2.2.1)' test_ntc221_migrated_recipient_restarts_at_current_usage

test_ntc221_empty_recipient_list_falls_back_to_legacy_id() {
    local variant before expected result=0
    ntc22_tg_fixture || return 1
    cp "$CONFIG_FILE" "$WORK_DIR/list-config" || return 1
    for variant in missing empty multi invalid invalid-legacy; do
        cp "$WORK_DIR/list-config" "$CONFIG_FILE" || return 1
        case "$variant" in
            missing) sed -i '/^CHAT_IDS=/d' "$CONFIG_FILE" ;;
            empty) sed -i 's/^CHAT_IDS=.*/CHAT_IDS=/' "$CONFIG_FILE" ;;
            multi) sed -i 's/^CHAT_IDS=.*/CHAT_IDS=-10042,@fixture_chan/' "$CONFIG_FILE" ;;
            invalid) sed -i 's/^CHAT_IDS=.*/CHAT_IDS=broken!/' "$CONFIG_FILE" ;;
            invalid-legacy) sed -i -e 's/^CHAT_IDS=.*/CHAT_IDS=/' -e 's/^CHAT_ID=.*/CHAT_ID=broken!/' "$CONFIG_FILE" ;;
        esac || return 1
        before=$(sha256sum "$CONFIG_FILE") || return 1
        : > "$WORK_DIR/requests"
        case "$variant" in
            invalid|invalid-legacy)
                if main --test >/dev/null 2>&1 || [ -s "$WORK_DIR/requests" ]; then
                    printf 'invalid recipient configuration attempted delivery: %s\n' "$variant" >&2
                    result=1
                fi
                ;;
            *)
                expected='["42"]'
                if [ "$variant" = multi ]; then expected='["-10042","@fixture_chan"]'; fi
                if ! main --test >/dev/null 2>&1 || ! jq -es --argjson expected "$expected" \
                        'map(.chat) == $expected' "$WORK_DIR/requests" >/dev/null; then
                    printf 'wrong Telegram destinations for %s CHAT_IDS\n' "$variant" >&2
                    result=1
                fi
                ;;
        esac
        [ "$(sha256sum "$CONFIG_FILE")" = "$before" ] || return 1
    done
    return "$result"
}
run_test 'empty or missing CHAT_IDS still delivers to the old single ID (2.2.1)' test_ntc221_empty_recipient_list_falls_back_to_legacy_id

test_ntc222_migration_rolls_back_with_its_projection() {
    local ids failure result=0
    for ids in '-10042,42' '42,-10042'; do
        for failure in projection config; do
            (
                local work old_dir new_dir marker expected errors=0
                local -a state=(config telegram-recipients last_traffic_notification last_daily_report last_monitor_alert)
                ntc22_tg_fixture || exit 1
                work="$WORK_DIR"
                main --recipients "$ids" >/dev/null && ntc22_tg_cron || exit 1
                old_dir=$(recipient_state_dir -10042) || exit 1
                new_dir=$(recipient_state_dir -10099) || exit 1
                printf '2026-11-24\n' > "$old_dir/last_daily_report" || exit 1
                printf '1795608000\n' > "$old_dir/last_monitor_alert" || exit 1
                chmod 600 "$old_dir/last_monitor_alert" && project_primary_recipient_state || exit 1
                mkdir "$WORK_DIR/before" || exit 1
                for marker in "${state[@]}"; do
                    [ ! -e "$WORK_DIR/$marker" ] || cp -a -- "$WORK_DIR/$marker" "$WORK_DIR/before/" || exit 1
                done
                : > "$WORK_DIR/requests"
                : > "$WORK_DIR/migrate"
                cp() {
                    if [ "$failure" = projection ] && [[ "${*: -1}" == */last_traffic_notification.tmp.* ]] && [ ! -e "$work/fault" ]; then
                        : > "$work/fault"
                        return 1
                    fi
                    command cp "$@"
                }
                mv() {
                    if [ "$failure" = config ] && [ "${*: -1}" = "$CONFIG_FILE" ] && [ ! -e "$work/fault" ]; then
                        : > "$work/fault"
                        return 1
                    fi
                    command mv "$@"
                }
                if main --test > "$WORK_DIR/test-output" 2>&1 || [ ! -f "$WORK_DIR/fault" ]; then
                    printf 'migration did not report the injected %s failure (%s)\n' "$failure" "$ids" >&2
                    exit 1
                fi
                for marker in "${state[@]}"; do
                    if [ -e "$WORK_DIR/before/$marker" ]; then
                        if ! diff -qr -- "$WORK_DIR/before/$marker" "$WORK_DIR/$marker"; then errors=1; fi
                    elif [ -e "$WORK_DIR/$marker" ]; then
                        errors=1
                    fi
                done
                if [ "$errors" -ne 0 ] || [ ! -d "$old_dir" ] || [ -e "$new_dir" ]; then
                    printf 'migration changed configuration or delivery state after %s failure (%s)\n' "$failure" "$ids" >&2
                    errors=1
                fi
                if ! jq -es 'map(.chat) | contains(["-10042", "42"]) and index("-10099") == null' "$WORK_DIR/requests" >/dev/null; then
                    printf 'migration addressed the new chat despite %s failure (%s)\n' "$failure" "$ids" >&2
                    errors=1
                fi
                [ "$errors" -eq 0 ] || exit 1
                if compgen -G "$WORK_DIR/.telegram-save.*" >/dev/null || compgen -G "$WORK_DIR/.telegram-migrate.*" >/dev/null; then exit 1; fi
                : > "$WORK_DIR/requests"
                main --test >/dev/null || exit 1
                expected="${ids/-10042/-10099}"
                [ "$(ntc_kv "$CONFIG_FILE" CHAT_IDS)" = "$expected" ] || exit 1
                [ "$(ntc_kv "$CONFIG_FILE" CHAT_ID)" = "${expected%%,*}" ] || exit 1
                [ ! -e "$old_dir" ] && [ -d "$new_dir" ] || exit 1
                cmp -s "$WORK_DIR/before/telegram-recipients/${old_dir##*/}/last_daily_report" "$new_dir/last_daily_report" || exit 1
                cmp -s "$WORK_DIR/before/telegram-recipients/${old_dir##*/}/last_monitor_alert" "$new_dir/last_monitor_alert" || exit 1
                cmp -s "$LAST_DAILY_REPORT_FILE" "$(recipient_state_dir "${expected%%,*}")/last_daily_report" || exit 1
                jq -es 'map(.chat) | contains(["-10042", "-10099", "42"])' "$WORK_DIR/requests" >/dev/null
            ) || result=1
        done
    done
    return "$result"
}
run_test 'Telegram group migration commits the configuration and compatibility markers together (2.2.2)' test_ntc222_migration_rolls_back_with_its_projection
