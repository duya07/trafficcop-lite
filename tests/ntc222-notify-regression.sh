#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2317,SC2329

ntc222_notify_fixture() {
    ntc22_tg_fixture || return 1
    ROOT_CRONTAB_LOCK_FILE="$WORK_DIR/root-crontab.lock"
    TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$WORK_DIR/shared-crontab.lock"
    SCRIPT_PATH="$WORK_DIR/trafficcop-lite-telegram.sh"
    NTC222_CHANNEL_CONFIG="$WORK_DIR/notify_channels.conf"
    printf '%s\n' '# fixture user task' > "$WORK_DIR/crontab"
    crontab() {
        case "$#:${1:-}" in
            1:-l) command cat "$WORK_DIR/crontab" ;;
            1:*) command cp "$1" "$WORK_DIR/crontab" ;;
            *) return 90 ;;
        esac
    }
    # Only synthetic URLs through curl's standard-input configuration are accepted.
    curl() {
        local request
        request=$(command cat) || return 1
        case "$request" in
            *https://fixture.invalid/wecom*) ;;
            *) return 95 ;;
        esac
        [[ "$*" != *fixture.invalid* && "$*" != *synthetic* ]] || return 95
        printf '%s\n' "$request" >> "$WORK_DIR/channel-requests"
        if [ -f "$WORK_DIR/reject-channel" ]; then
            printf '%s\n200' '{"errcode":123,"errmsg":"synthetic-remote-value"}'
        else
            printf '%s\n200' '{"errcode":0}'
        fi
    }
}

ntc222_notify_configure_wecom() {
    main --notify wecom --url - --enable <<< 'https://fixture.invalid/wecom?key=synthetic-channel-value' > "$WORK_DIR/configure-output"
}

test_ntc222_notify_config_is_private_and_validated() {
    local output before url
    ntc222_notify_fixture || return 1
    command rm -- "$CONFIG_FILE" || return 1
    main --notify wecom --enable > "$WORK_DIR/configure-output" || return 1
    output=$(main --notify status) || return 1
    [[ "$output" == *配置不完整* ]] || return 1
    if main --notify test wecom >/dev/null 2>&1; then return 1; fi
    ntc22_tg_cron || return 1
    if [ -e "$WORK_DIR/notify-channel-state" ] || [ -e "$WORK_DIR/channel-requests" ]; then
        printf '%s\n' 'incomplete channel was attempted or marked' >&2
        return 1
    fi
    ntc222_notify_configure_wecom || return 1
    [ "$(stat -c %a "$NTC222_CHANNEL_CONFIG")" = 600 ] || return 1
    output=$(main --notify status) || return 1
    [[ "$output" == *'https://fixture.invalid/'* && "$output" != *'synthetic-channel-value'* ]] || return 1
    before=$(sha256sum "$NTC222_CHANNEL_CONFIG")
    for url in 'http://fixture.invalid/wecom' 'https://name:secret@fixture.invalid/wecom' $'https://fixture.invalid/wecom\rheader=bad'; do
        if main --notify wecom --url - <<< "$url" >/dev/null 2>&1; then return 1; fi
        [ "$(sha256sum "$NTC222_CHANNEL_CONFIG")" = "$before" ] || return 1
    done
    if main --notify wecom --url 'https://fixture.invalid/wecom' >/dev/null 2>&1; then return 1; fi
    chmod 644 "$NTC222_CHANNEL_CONFIG" || return 1
    if main --notify test wecom >/dev/null 2>&1; then return 1; fi
    [ ! -e "$WORK_DIR/channel-requests" ] && [ ! -e "$CONFIG_FILE" ]
}

test_ntc222_notify_cron_works_without_telegram() {
    local current count
    ntc222_notify_fixture || return 1
    command rm -- "$CONFIG_FILE" || return 1
    ntc222_notify_configure_wecom || return 1
    ntc22_tg_cron || return 1
    [ ! -e "$WORK_DIR/channel-requests" ] || return 1
    ntc22_tg_usage limited 499
    : > "$WORK_DIR/reject-channel"
    ntc22_tg_cron || return 1
    current="$WORK_DIR/notify-channel-state/wecom/last_traffic_notification"
    [ "$(stat -c %a "${current%/*}")" = 700 ] && [ "$(stat -c %a "$current")" = 600 ] || return 1
    [ "$(ntc_kv "$current" STATUS)" = 正常 ] || return 1
    [ -z "$(ntc_kv "$current" WARN_SENT)" ] || return 1
    [ "$(grep -c '限速警告' "$WORK_DIR/channel-requests")" = 1 ] || return 1
    [ "$(grep -c '本期用量已达到 90%' "$WORK_DIR/channel-requests")" = 1 ] || return 1
    command rm -- "$WORK_DIR/reject-channel" || return 1
    ntc22_tg_cron || return 1
    [ "$(ntc_kv "$current" STATUS)" = 限速 ] && [ "$(ntc_kv "$current" WARN_SENT)" = 80,90 ] || return 1
    count=$(wc -l < "$WORK_DIR/channel-requests")
    ntc22_tg_cron || return 1
    [ "$(wc -l < "$WORK_DIR/channel-requests")" = "$count" ] && [ ! -e "$LAST_NOTIFICATION_FILE" ] || return 1
    if grep -Fq 'synthetic-remote-value' "$CRON_LOG"; then return 1; fi
}

test_ntc222_notify_keeps_the_shared_cron() {
    local original output
    ntc222_notify_fixture || return 1
    ntc222_notify_configure_wecom || return 1
    original=$(command cat "$WORK_DIR/crontab")
    [[ "$original" == *"* * * * * $SCRIPT_PATH -cron >/dev/null 2>&1 # TrafficCop-Lite Telegram"* ]] || return 1
    output=$(main <<< $'6\ny\n\n0') || return 1
    [[ "$output" == *自动通知已停用* ]] || return 1
    [ "$(command cat "$WORK_DIR/crontab")" = "$original" ] || return 1
    command rm -- "$CONFIG_FILE" || return 1
    main <<< 0 >/dev/null || return 1
    [ "$(command cat "$WORK_DIR/crontab")" = "$original" ] || return 1
    main --notify wecom --disable >/dev/null || return 1
    [ "$(command cat "$WORK_DIR/crontab")" = '# fixture user task' ]
}

ntc222_notify_loopback_start() {
    local attempt
    python3 "$ROOT_DIR/tests/ntc222-http-fixture.py" "$WORK_DIR" > "$WORK_DIR/http-log" 2>&1 &
    NTC222_HTTP_PID=$!
    for ((attempt=0; attempt<100; attempt++)); do
        [ ! -s "$WORK_DIR/http-port" ] || break
        kill -0 "$NTC222_HTTP_PID" || return 1
        sleep 0.02
    done
    [ -s "$WORK_DIR/http-port" ] || return 1
    read -r NTC222_HTTP_PORT < "$WORK_DIR/http-port"
    [[ "$NTC222_HTTP_PORT" =~ ^[0-9]{1,5}$ ]] && [ "$NTC222_HTTP_PORT" -gt 0 ] && [ "$NTC222_HTTP_PORT" -le 65535 ] || return 1
    curl() {
        local config rewritten
        config=$(command cat) || return 1
        [[ "$*" != *127.0.0.1* && "$*" != *synthetic* ]] || return 95
        # The product validates HTTPS. Only the fixture rewrites this one origin to local HTTP.
        [[ "$config" == 'url = "https://127.0.0.1:'"$NTC222_HTTP_PORT"'/'* ]] || return 95
        [ "$(grep -c '^url[[:space:]]*=' <<< "$config")" = 1 ] || return 95
        rewritten=${config/#'url = "https:'/'url = "http:'}
        command curl "$@" --noproxy '*' <<< "$rewritten"
    }
}

ntc222_notify_loopback_stop() {
    kill "$NTC222_HTTP_PID" 2>/dev/null || true
    wait "$NTC222_HTTP_PID" 2>/dev/null || true
    ! kill -0 "$NTC222_HTTP_PID" 2>/dev/null
}

ntc222_notify_wecom_http_cases() {
    local route url output body
    for route in accepted rejected redirect bad-http invalid; do
        url="https://127.0.0.1:$NTC222_HTTP_PORT/$route?key=synthetic-http-key"
        main --notify wecom --url - <<< "$url" >/dev/null || return 1
        if output=$(main --notify test wecom 2>&1); then
            [ "$route" = accepted ] || return 1
        else
            [ "$route" != accepted ] || return 1
        fi
        [[ "$output" != *synthetic-http-key* && "$output" != *synthetic-response-value* ]] || return 1
    done
    [ "$(wc -l < "$WORK_DIR/http-requests")" = 5 ] || return 1
    jq -es 'all(.[]; .headers["Content-Type"] == "application/json" and
        (.body | fromjson | .msgtype == "text" and (.text.content | contains("测试消息"))))' "$WORK_DIR/http-requests" >/dev/null || return 1
    if grep -Fq '/followed' "$WORK_DIR/http-requests"; then return 1; fi
    main --notify wecom --url - <<< "https://127.0.0.1:$NTC222_HTTP_PORT/accepted" >/dev/null || return 1
    printf -v body '%*s' 2050 ''
    body=${body// /汉}
    # Send through the real notification event path so the platform length limit is exercised.
    printf 'HEALTH=error\nREASON=%s\nUPDATED_EPOCH=%s\n' "$body" "$NTC22_EPOCH" > "$MONITOR_HEALTH_FILE"
    # Health reasons are bounded by the product. A long host value drives the actual test body size.
    sed -i "s/^MACHINE_NAME=.*/MACHINE_NAME=$body/" "$CONFIG_FILE"
    main --notify test wecom >/dev/null || return 1
    jq -es 'last | .body | fromjson | .text.content |
        endswith("…（已截断）") and utf8bytelength <= 2048 and (contains("�") | not)' "$WORK_DIR/http-requests" >/dev/null
}

test_ntc222_notify_wecom_over_loopback() {
    local rc=0 NTC222_HTTP_PID='' NTC222_HTTP_PORT=''
    ntc222_notify_fixture || return 1
    if ntc222_notify_loopback_start; then
        ntc222_notify_wecom_http_cases || rc=$?
    else
        rc=1
    fi
    if [ -n "$NTC222_HTTP_PID" ]; then
        ntc222_notify_loopback_stop || rc=1
    fi
    return "$rc"
}

run_test 'notification configuration validates addresses and never displays credentials' test_ntc222_notify_config_is_private_and_validated
run_test 'enterprise WeChat cron runs without Telegram and retries failed events' test_ntc222_notify_cron_works_without_telegram
run_test 'notification channels retain the unchanged Telegram cron until all are disabled' test_ntc222_notify_keeps_the_shared_cron
run_test 'enterprise WeChat validates HTTP and business success over loopback' test_ntc222_notify_wecom_over_loopback

test_ntc222_notify_update_and_uninstall_preserve_private_backups() {
    local work action backup name contents
    local -a backups=()
    for action in update notify-rollback uninstall; do
        work=$(mktemp -d "$TEST_ROOT/ntc222-channel-lifecycle.XXXXXX") || return 1
        ntc21_lifecycle_prepare "$work" || return 1
        mkdir -m 700 "$work/install/notify-channel-state" "$work/install/notify-channel-state/wecom" || return 1
        printf '%s\n' WECOM_ENABLED=true 'WECOM_URL=https://fixture.invalid/wecom?key=synthetic' > "$work/install/notify_channels.conf"
        printf '2026-11-25\n' > "$work/install/notify-channel-state/wecom/last_daily_report"
        chmod 600 "$work/install/notify_channels.conf" "$work/install/notify-channel-state/wecom/last_daily_report" || return 1
        printf '* * * * * %s/install/trafficcop-lite-telegram.sh -cron >/dev/null 2>&1 # TrafficCop-Lite Telegram\n' "$work" >> "$work/crontab"
        cp -a "$work/install/notify_channels.conf" "$work/install/notify-channel-state" "$work/" || return 1
        if [ "$action" = uninstall ]; then printf 'UNINSTALL\ny\n' > "$work/uninstall-input"; fi
        if [ "$action" = notify-rollback ]; then
            if ntc21_lifecycle_spawn "$work" new "$action" > "$work/output" 2>&1; then return 1; fi
            [ -e "$work/notify-fault" ] || return 1
            [ ! -e "$work/install/notify-channel-state/wecom/last_monitor_alert" ] || return 1
        else
            if ! ntc21_lifecycle_spawn "$work" new "$action" > "$work/output" 2>&1; then
                command cat "$work/output" >&2
                return 1
            fi
        fi
        if [ "$action" = uninstall ]; then
            backups=("$work"/install-backup-*)
            backup=${backups[0]}
            [ ! -e "$work/install/notify_channels.conf" ] && [ ! -e "$work/install/notify-channel-state" ] || return 1
            contents=$(command cat "$work/crontab")
            [ "$contents" = '# external cron retained' ] || return 1
        else
            backups=("$work/install"/backups/scripts-*)
            backup="${backups[0]}/telegram-delivery-state"
            [ -f "$backup/.complete" ] || { printf 'missing channel-only update snapshot (%s)\n' "$action" >&2; return 1; }
            cmp -s "$work/notify_channels.conf" "$work/install/notify_channels.conf" || return 1
            cmp -s "$work/notify-channel-state/wecom/last_daily_report" "$work/install/notify-channel-state/wecom/last_daily_report" || return 1
            grep -Fq '# TrafficCop-Lite Telegram' "$work/crontab" || return 1
        fi
        [ "$(stat -c %a "$backup")" = 700 ] || return 1
        for name in notify_channels.conf notify-channel-state/wecom/last_daily_report; do
            cmp -s "$work/$name" "$backup/$name" || return 1
            [ "$(stat -c %a "$backup/$name")" = 600 ] || return 1
        done
        [ "$(stat -c %a "$backup/notify-channel-state/wecom")" = 700 ] || return 1
    done
}

run_test 'channel-only updates and uninstall preserve private notification backups' test_ntc222_notify_update_and_uninstall_preserve_private_backups
