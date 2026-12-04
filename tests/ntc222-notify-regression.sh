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
    # Old incomplete configurations remain readable after new saves are validated.
    printf '%s\n' 'WECOM_ENABLED=true' 'WECOM_URL=' > "$NTC222_CHANNEL_CONFIG"
    chmod 600 "$NTC222_CHANNEL_CONFIG" || return 1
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
        [[ "$*" != *127.0.0.1* && "$*" != *synthetic* && "$*" != *testsecret* && "$*" != *AOc8oJ7* && "$*" != *7LVwF0dAF3* ]] || return 95
        # Accept only the fixture origin. Rewrite HTTPS to HTTP when needed.
        case "$config" in
            'url = "https://127.0.0.1:'"$NTC222_HTTP_PORT"'/'*|\
            'url = "http://127.0.0.1:'"$NTC222_HTTP_PORT"'/webhook/'*) ;;
            *) return 95 ;;
        esac
        [ "$(grep -c '^url[[:space:]]*=' <<< "$config")" = 1 ] || return 95
        rewritten=${config/#'url = "https:'/'url = "http:'}
        command curl "$@" --noproxy '*' --proto '=http' <<< "$rewritten"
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

test_ntc222_notify_hmac_vectors() {
    local actual expected key message char size
    ntc222_notify_fixture || return 1
    actual=$(notify_hmac_sha256 $'1700000000\ntestsecret' '') || return 1
    [ "$actual" = 'AOc8oJ7//5OlQlfWC3nRL0R+IkuzcD1FKcAyibRK9Q8=' ] || return 1
    actual=$(notify_hmac_sha256 SECtestsecret $'1700000000000\nSECtestsecret') || return 1
    [ "$actual" = '7LVwF0dAF3/+MRRulbpE4y72Ogzykc6bS2nG4I99T4s=' ] || return 1
    for size in 0 64 65 193; do
        printf -v key '%*s' "$size" ''
        char=$'\xe6'
        key=${key// /$char}
        if [ "$size" = 193 ]; then key+=$'\nsynth\n'; fi
        message=$'测试消息\n末尾换行\n'
        expected=$(printf '%s\0%s' "$key" "$message" | python3 -I -c '
import base64, hashlib, hmac, sys
key, message = sys.stdin.buffer.read().split(b"\0", 1)
print(base64.b64encode(hmac.digest(key, message, hashlib.sha256)).decode())
') || return 1
        actual=$(notify_hmac_sha256 "$key" "$message") || return 1
        [ "$actual" = "$expected" ] || return 1
    done
}

ntc222_notify_feishu_http_cases() {
    local route output body
    NTC22_EPOCH=1700000000
    for route in accepted legacy rejected mixed quoted; do
        printf '%s\n' "https://127.0.0.1:$NTC222_HTTP_PORT/feishu/$route/synthetic/url" testsecret '关键词' > "$WORK_DIR/feishu-input"
        main --notify feishu --url - --secret - --keyword - < "$WORK_DIR/feishu-input" >/dev/null || return 1
        if output=$(main --notify test feishu 2>&1); then
            [[ "$route" == accepted || "$route" == legacy ]] || return 1
        else
            [[ "$route" != accepted && "$route" != legacy ]] || return 1
        fi
        [[ "$output" != *testsecret* && "$output" != *synthetic-response-value* ]] || return 1
    done
    output=$(main --notify status) || return 1
    [[ "$output" == *飞书* && "$output" != *testsecret* && "$output" != *'/synthetic/url'* ]] || return 1
    [ "$(wc -l < "$WORK_DIR/http-requests")" = 5 ] || return 1
    jq -es 'all(.[]; .size <= 20000 and (.body | fromjson | .msg_type == "text" and
        .timestamp == "1700000000" and .sign == "AOc8oJ7//5OlQlfWC3nRL0R+IkuzcD1FKcAyibRK9Q8=" and
        (.content.text | startswith("关键词\n") and contains("测试消息"))))' "$WORK_DIR/http-requests" >/dev/null || return 1
    printf -v body '%*s' 10100 ''
    body=${body// /汉\"}
    # Quotes double the serialized size. Mixed UTF-8 exercises the last code point.
    main --notify feishu --url - <<< "https://127.0.0.1:$NTC222_HTTP_PORT/feishu/accepted" >/dev/null || return 1
    sed -i "s/^MACHINE_NAME=.*/MACHINE_NAME=$body/" "$CONFIG_FILE" || return 1
    main --notify test feishu >/dev/null || return 1
    jq -es 'last | .size <= 20000 and .size > 19990 and (.body | fromjson | .content.text |
        (startswith("关键词\n") and endswith("…（已截断）") and (contains("�") | not)))' "$WORK_DIR/http-requests" >/dev/null || return 1
    printf '\n\n' > "$WORK_DIR/feishu-input"
    main --notify feishu --secret - --keyword - < "$WORK_DIR/feishu-input" >/dev/null || return 1
    main --notify test feishu >/dev/null || return 1
    jq -es 'last | .body | fromjson | (has("sign") or has("timestamp")) | not' "$WORK_DIR/http-requests" >/dev/null
}

test_ntc222_notify_feishu_over_loopback() {
    local rc=0 NTC222_HTTP_PID='' NTC222_HTTP_PORT=''
    ntc222_notify_fixture || return 1
    if ntc222_notify_loopback_start; then
        ntc222_notify_feishu_http_cases || rc=$?
    else
        rc=1
    fi
    if [ -n "$NTC222_HTTP_PID" ]; then
        ntc222_notify_loopback_stop || rc=1
    fi
    return "$rc"
}

test_ntc222_notify_channels_retry_independently() {
    local name event prior_count
    ntc222_notify_fixture || return 1
    command rm -- "$CONFIG_FILE" || return 1
    ntc222_notify_configure_wecom || return 1
    main --notify feishu --url - --enable <<< 'https://fixture.invalid/feishu' >/dev/null || return 1
    curl() {
        local request channel
        request=$(command cat) || return 1
        [[ "$*" != *fixture.invalid* ]] || return 95
        case "$request" in
            'url = "https://fixture.invalid/wecom'*) channel=wecom ;;
            'url = "https://fixture.invalid/feishu'*) channel=feishu ;;
            *) return 95 ;;
        esac
        printf '%s\n' "$request" >> "$WORK_DIR/requests-$channel"
        if [ "$channel" = feishu ] && [ -e "$WORK_DIR/reject-feishu" ]; then
            printf '%s\n200' '{"code":9499}'
        else
            printf '%s\n200' '{"errcode":0,"code":0}'
        fi
    }
    ntc22_tg_cron || return 1
    NTC22_EPOCH=$((NTC22_EPOCH + 86400))
    ntc22_tg_usage limited 499
    printf 'HEALTH=error\nREASON=synthetic-failure\nUPDATED_EPOCH=%s\n' "$NTC22_EPOCH" > "$MONITOR_HEALTH_FILE"
    : > "$WORK_DIR/reject-feishu"
    ntc22_tg_cron || return 1
    [ "$(ntc_kv "$WORK_DIR/notify-channel-state/wecom/last_traffic_notification" STATUS)" = 限速 ] || return 1
    [ "$(ntc_kv "$WORK_DIR/notify-channel-state/feishu/last_traffic_notification" STATUS)" = 正常 ] || return 1
    command rm -- "$WORK_DIR/reject-feishu" || return 1
    ntc22_tg_cron || return 1
    for event in 限速警告 '本期用量已达到 90%' 流量监控异常 每日流量报告; do
        [ "$(grep -c "$event" "$WORK_DIR/requests-wecom")" = 1 ] || return 1
        [ "$(grep -c "$event" "$WORK_DIR/requests-feishu")" = 2 ] || return 1
    done
    for name in wecom feishu; do
        [ "$(ntc_kv "$WORK_DIR/notify-channel-state/$name/last_traffic_notification" STATUS)" = 限速 ] || return 1
    done
    prior_count=$(wc -l < "$WORK_DIR/requests-feishu")
    ntc22_tg_cron || return 1
    [ "$(wc -l < "$WORK_DIR/requests-feishu")" = "$prior_count" ]
}

run_test 'notification HMAC matches fixed Feishu and DingTalk vectors and binary long keys' test_ntc222_notify_hmac_vectors
run_test 'Feishu loopback validates signature, strict platform codes and serialized byte limit' test_ntc222_notify_feishu_over_loopback
run_test 'only the failing channel retries automatic notification events' test_ntc222_notify_channels_retry_independently

ntc222_notify_dingtalk_http_cases() {
    local route output expected body
    NTC22_EPOCH=1700000000
    for route in accepted rejected unknown; do
        printf '%s\n' "https://127.0.0.1:$NTC222_HTTP_PORT/dingtalk/$route?access_token=synthetic-ding&existing=value%2Bmore#fixture-fragment" \
            SECtestsecret '钉钉关键词' > "$WORK_DIR/dingtalk-input"
        main --notify dingtalk --url - --secret - --keyword - < "$WORK_DIR/dingtalk-input" >/dev/null || return 1
        if output=$(main --notify test dingtalk 2>&1); then
            [ "$route" = accepted ] || return 1
        else
            [ "$route" != accepted ] || return 1
        fi
        [[ "$output" != *SECtestsecret* && "$output" != *synthetic-response-value* && "$output" != *synthetic-ding* ]] || return 1
    done
    expected='/dingtalk/accepted?access_token=synthetic-ding&existing=value%2Bmore&timestamp=1700000000000&sign=7LVwF0dAF3%2F%2BMRRulbpE4y72Ogzykc6bS2nG4I99T4s%3D'
    jq -es --arg path "$expected" 'length == 3 and first.path == $path and
        all(.[]; .size <= 20000 and (.body | fromjson | .msgtype == "text" and (has("sign") | not) and
        (.text.content | startswith("钉钉关键词\n") and contains("测试消息"))))' "$WORK_DIR/http-requests" >/dev/null || return 1
    # 无查询参数的 URL 应用问号。关键词和密钥可各自清空。
    main --notify dingtalk --url - <<< "https://127.0.0.1:$NTC222_HTTP_PORT/dingtalk/accepted" >/dev/null || return 1
    main --notify test dingtalk >/dev/null || return 1
    jq -es 'last.path | startswith("/dingtalk/accepted?timestamp=1700000000000&sign=")' "$WORK_DIR/http-requests" >/dev/null || return 1
    printf '\n\n' > "$WORK_DIR/dingtalk-input"
    main --notify dingtalk --secret - --keyword - < "$WORK_DIR/dingtalk-input" >/dev/null || return 1
    printf -v body '%*s' 10100 ''
    body=${body// /汉\"}
    sed -i "s/^MACHINE_NAME=.*/MACHINE_NAME=$body/" "$CONFIG_FILE" || return 1
    main --notify test dingtalk >/dev/null || return 1
    jq -es 'last | .path == "/dingtalk/accepted" and .size <= 20000 and .size > 19990 and
        (.body | fromjson | .text.content | (endswith("…（已截断）") and (contains("�") | not)))' "$WORK_DIR/http-requests" >/dev/null
}

test_ntc222_notify_dingtalk_over_loopback() {
    local rc=0 NTC222_HTTP_PID='' NTC222_HTTP_PORT=''
    ntc222_notify_fixture || return 1
    if ntc222_notify_loopback_start; then
        ntc222_notify_dingtalk_http_cases || rc=$?
    else
        rc=1
    fi
    if [ -n "$NTC222_HTTP_PID" ]; then
        ntc222_notify_loopback_stop || rc=1
    fi
    return "$rc"
}

run_test 'DingTalk loopback validates millisecond URL signature, keywords and length' test_ntc222_notify_dingtalk_over_loopback

ntc222_notify_dingtalk_clock_cases() {
    local NTC222_DATE_MODE='' mode output expected calls before failures=0
    printf '%s\n' "https://127.0.0.1:$NTC222_HTTP_PORT/dingtalk/accepted" SECtestsecret > "$WORK_DIR/dingtalk-input"
    main --notify dingtalk --url - --secret - < "$WORK_DIR/dingtalk-input" >/dev/null || return 1
    date() {
        case "${1:-}" in
            +%s%3N)
                printf '%s\n' milliseconds >> "$WORK_DIR/date-calls"
                case "$NTC222_DATE_MODE" in
                    modern) printf '%s\n' 1700000000123 ;;
                    literal) printf '%s\n' '1700000000%3N' ;;
                    short) printf '%s\n' 123 ;;
                    *) printf '%s\n' 'fixture rejected millisecond format' >&2; return 1 ;;
                esac
                ;;
            +%s)
                printf '%s\n' seconds >> "$WORK_DIR/date-calls"
                case "$NTC222_DATE_MODE" in
                    invalid) printf '%s\n' 'not epoch seconds' ;;
                    failed) printf '%s\n' 1700000000; return 1 ;;
                    *) printf '%s\n' 1700000000 ;;
                esac
                ;;
            *) command date -u -d "@$NTC22_EPOCH" "$@" ;;
        esac
    }
    : > "$WORK_DIR/http-requests"
    for mode in modern literal rejected short invalid failed; do
        NTC222_DATE_MODE=$mode
        : > "$WORK_DIR/date-calls"
        before=$(wc -l < "$WORK_DIR/http-requests") || return 1
        calls=$'milliseconds\nseconds'
        case "$mode" in
            modern)
                calls=milliseconds
                expected='/dingtalk/accepted?timestamp=1700000000123&sign=MhvU0gAL8Hb%2B7ixEIvwuAThiacacreSMo9LF952YiD8%3D'
                ;;
            literal|rejected|short)
                expected='/dingtalk/accepted?timestamp=1700000000000&sign=7LVwF0dAF3%2F%2BMRRulbpE4y72Ogzykc6bS2nG4I99T4s%3D'
                ;;
            *) expected='' ;;
        esac
        if [ -z "$expected" ]; then
            if output=$(main --notify test dingtalk 2>&1) || [ "$(wc -l < "$WORK_DIR/http-requests")" -ne "$before" ]; then
                printf 'DingTalk sent a request without a valid clock (%s)\n' "$mode" >&2
                failures=$((failures + 1))
            fi
        elif ! output=$(main --notify test dingtalk 2>&1) ||
             [ "$(wc -l < "$WORK_DIR/http-requests")" -ne "$((before + 1))" ] ||
             ! jq -es --arg expected "$expected" 'last.path == $expected' "$WORK_DIR/http-requests" >/dev/null; then
            printf 'DingTalk did not send the expected millisecond signature (%s)\n' "$mode" >&2
            failures=$((failures + 1))
        fi
        if [ "$(command cat "$WORK_DIR/date-calls")" != "$calls" ] || [[ "$output" == *SECtestsecret* ]]; then
            printf 'DingTalk used the wrong date path or exposed the signing key (%s)\n' "$mode" >&2
            failures=$((failures + 1))
        fi
    done
    [ "$failures" -eq 0 ]
}

test_ntc222_notify_dingtalk_legacy_date_falls_back() {
    local rc=0 NTC222_HTTP_PID='' NTC222_HTTP_PORT=''
    ntc222_notify_fixture || return 1
    if ntc222_notify_loopback_start; then
        ntc222_notify_dingtalk_clock_cases || rc=$?
    else
        rc=1
    fi
    if [ -n "$NTC222_HTTP_PID" ]; then
        ntc222_notify_loopback_stop || rc=1
    fi
    return "$rc"
}

run_test 'DingTalk signs with seconds plus three zeros on date without milliseconds' test_ntc222_notify_dingtalk_legacy_date_falls_back

ntc222_notify_webhook_http_cases() {
    local route output header='Bearer synthetic-webhook-secret="x\y"' stamp machine expected
    for route in accepted empty redirect bad-http; do
        printf '%s\n' "http://127.0.0.1:$NTC222_HTTP_PORT/webhook/$route?key=synthetic-webhook-url" \
            "Authorization: $header" > "$WORK_DIR/webhook-input"
        if ! main --notify webhook --url - --header - --disable < "$WORK_DIR/webhook-input" >/dev/null; then
            printf '%s\n' 'Webhook CLI could not save a loopback HTTP endpoint and header' >&2
            return 1
        fi
        if output=$(main --notify test webhook 2>&1); then
            [[ "$route" == accepted || "$route" == empty ]] || return 1
        else
            [[ "$route" == redirect || "$route" == bad-http ]] || return 1
        fi
        [[ "$output" != *synthetic-webhook-* && "$output" != *synthetic-response-value* ]] || return 1
    done
    stamp=$(date --iso-8601=seconds) || return 1
    jq -es --arg version "$SCRIPT_VERSION" --arg timestamp "$stamp" --arg header "$header" '
        length == 4 and all(.[]; .headers.Authorization == $header and .headers["Content-Type"] == "application/json" and
        (.body | fromjson | keys == ["event","host","level","source","text","time","title","version"] and
          .source == "trafficcop-lite" and .version == $version and .host == "fixture-node" and .event == "test" and
          .level == "info" and .title == "测试消息" and (.text | contains("测试消息")) and .time == $timestamp and
          (.time | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{2}:[0-9]{2}$"))))' \
        "$WORK_DIR/http-requests" >/dev/null || return 1
    if grep -Fq '/followed' "$WORK_DIR/http-requests" || grep -Fq 'synthetic-webhook-' "$CRON_LOG"; then return 1; fi
    printf '%s\n' "https://127.0.0.1:$NTC222_HTTP_PORT/webhook/accepted" '' > "$WORK_DIR/webhook-input"
    main --notify webhook --url - --header - < "$WORK_DIR/webhook-input" >/dev/null || return 1
    printf -v machine '%*s' 6500 ''
    machine=${machine// /汉\"}
    expected="🔔 [$machine]测试消息。收到这条消息，说明 NTC 通知可以正常推送。"
    sed -i "s/^MACHINE_NAME=.*/MACHINE_NAME=$machine/" "$CONFIG_FILE" || return 1
    main --notify test webhook >/dev/null || return 1
    jq -es --arg host "$machine" --arg text "$expected" 'length == 5 and
        (last | (.headers | has("Authorization") | not) and (.body | fromjson | .host == $host and .text == $text))' \
        "$WORK_DIR/http-requests" >/dev/null
}

test_ntc222_notify_webhook_over_loopback() {
    local rc=0 NTC222_HTTP_PID='' NTC222_HTTP_PORT=''
    ntc222_notify_fixture || return 1
    if ntc222_notify_loopback_start; then
        ntc222_notify_webhook_http_cases || rc=$?
    else
        rc=1
    fi
    if [ -n "$NTC222_HTTP_PID" ]; then
        ntc222_notify_loopback_stop || rc=1
    fi
    return "$rc"
}

test_ntc222_notify_webhook_header_is_private_and_validated() {
    local before header output url
    ntc222_notify_fixture || return 1
    before=$(sha256sum "$WORK_DIR/crontab") || return 1
    if main --notify webhook --header - <<< 'header without colon' >/dev/null 2>&1; then return 1; fi
    [ ! -e "$NTC222_CHANNEL_CONFIG" ] && [ "$(sha256sum "$WORK_DIR/crontab")" = "$before" ] || return 1
    output=$(main --notify status) || return 1
    [[ "$output" == *Webhook* && "$output" != *自定义请求头* ]] || return 1
    [ ! -e "$NTC222_CHANNEL_CONFIG" ] || return 1
    printf '%s\n' 'http://fixture.invalid/webhook?key=synthetic-webhook-url' 'X-NTC-Audit: synthetic-webhook-value=1' > "$WORK_DIR/webhook-input"
    main --notify webhook --url - --header - --enable < "$WORK_DIR/webhook-input" >/dev/null || return 1
    [ "$(stat -c %a "$NTC222_CHANNEL_CONFIG")" = 600 ] || return 1
    output=$(main --notify status) || return 1
    [[ "$output" == *'http://fixture.invalid/***-url'* && "$output" == *'自定义请求头'* && "$output" != *synthetic-webhook-* && "$output" != *X-NTC-Audit* ]] || return 1
    before=$(sha256sum "$NTC222_CHANNEL_CONFIG")
    for url in 'file:///etc/passwd' 'http://name:secret@fixture.invalid/webhook' $'http://fixture.invalid/webhook\rheader=bad'; do
        if main --notify webhook --url - <<< "$url" >/dev/null 2>&1; then return 1; fi
        [ "$(sha256sum "$NTC222_CHANNEL_CONFIG")" = "$before" ] || return 1
    done
    for header in 'Authorization' 'Bad Name: x' $'X-Good: x\rX-Other: y' 'Content-Type: text/plain' 'Content-Length: 1' 'Transfer-Encoding: chunked'; do
        if main --notify webhook --header - <<< "$header" >/dev/null 2>&1; then return 1; fi
        [ "$(sha256sum "$NTC222_CHANNEL_CONFIG")" = "$before" ] || return 1
    done
    if main --notify webhook --header 'X-NTC-Audit: inline' >/dev/null 2>&1; then return 1; fi
    if main --notify wecom --header - <<< 'X-NTC-Audit: x' >/dev/null 2>&1; then return 1; fi
    output=$(main <<< $'7\n4\n5\nX-NTC-Menu: synthetic-menu-value\n\n0\n0\n0') || return 1
    [[ "$output" == *'http:// 地址不加密'* && "$output" == *'设置自定义请求头'* && "$output" != *synthetic-menu-value* ]] || return 1
    [ "$(ntc_kv "$NTC222_CHANNEL_CONFIG" WEBHOOK_HEADER)" = 'X-NTC-Menu: synthetic-menu-value' ] || return 1
    command rm -- "$CONFIG_FILE" || return 1
    output=$(main <<< $'2\n4\n0\n0\n0') || return 1
    [[ "$output" == *未配置* && "$output" == *'设置自定义请求头'* ]] || return 1
    sed -i 's/^WEBHOOK_HEADER=.*/WEBHOOK_HEADER=invalid/' "$NTC222_CHANNEL_CONFIG" || return 1
    output=$(main --notify status) || return 1
    [[ "$output" == *配置不完整* ]] || return 1
    if main --notify test webhook >/dev/null 2>&1; then return 1; fi
    [ ! -e "$WORK_DIR/channel-requests" ]
}

test_ntc222_notify_webhook_header_matches_dog() {
    local before header name output failed=0
    local denied='Proxy-*、Host、Content-Type、Content-Length、Transfer-Encoding、Expect、Connection、Upgrade、Trailer、TE、Keep-Alive'
    local -a invalid=('X:v' 'X: ' 'X:v: w' $'X: v\ttext' $'X: v\177')
    ntc222_notify_fixture || return 1
    sed -i 's/^TG_DISABLED=false/TG_DISABLED=true/' "$CONFIG_FILE" || return 1
    curl() {
        command cat >/dev/null || return 1
        printf '%s\n' 'request' >> "$WORK_DIR/header-curl-calls"
        printf '\n202'
    }

    printf '%s\n' 'http://fixture.invalid/webhook' 'X-Audit:  synthetic header: value' > "$WORK_DIR/webhook-input"
    main --notify webhook --url - --header - --enable < "$WORK_DIR/webhook-input" >/dev/null || return 1
    [ "$(ntc_kv "$NTC222_CHANNEL_CONFIG" WEBHOOK_HEADER)" = 'X-Audit:  synthetic header: value' ] || return 1
    before=$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab") || return 1
    main --notify <<< $'4\n5\n\n\n0\n0' >/dev/null || return 1
    [ "$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab")" = "$before" ] || return 1
    main --notify test webhook >/dev/null || return 1

    for name in 'pRoXy-Authorization' 'Proxy-Custom' 'hOsT' 'Content-Type' 'Content-Length' \
        'Transfer-Encoding' 'EXpect' 'Connection' 'Upgrade' 'TRAILER' 'tE' 'Keep-Alive'; do
        invalid+=("$name: synthetic-header-value")
    done
    for header in "${invalid[@]}"; do
        before=$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab") || return 1
        if output=$(main --notify webhook --header - <<< "$header" 2>&1); then
            printf 'Webhook accepted invalid request header %q\n' "$header" >&2
            failed=1
        elif [[ "$output" != *'名称: 值'* || "$output" != *"$denied"* || "$output" == *synthetic-header-value* ]]; then
            printf '%s\n' 'Webhook did not show its header format and forbidden names' >&2
            failed=1
        fi
        if [ "$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab")" != "$before" ]; then
            printf '%s\n' 'Invalid Webhook request header changed configuration or cron' >&2
            failed=1
        fi
    done

    main --notify webhook --header - <<< '' >/dev/null || return 1
    grep -Fxq 'WEBHOOK_HEADER=' "$NTC222_CHANNEL_CONFIG" || return 1
    sed -i 's/^WEBHOOK_HEADER=$/WEBHOOK_HEADER=PrOxY-Custom: synthetic-header-value/' "$NTC222_CHANNEL_CONFIG" || return 1
    output=$(main --notify status) || return 1
    if [[ "$output" != *配置不完整* || "$output" == *synthetic-header-value* ]]; then
        printf '%s\n' 'Webhook status did not safely identify the invalid persisted header' >&2
        failed=1
    fi
    if main --notify test webhook >/dev/null 2>&1; then
        printf '%s\n' 'A persisted forbidden header could still send a test request' >&2
        failed=1
    fi
    ntc22_tg_cron || return 1
    if [ "$(wc -l < "$WORK_DIR/header-curl-calls")" != 1 ] || [ -e "$WORK_DIR/notify-channel-state" ]; then
        printf '%s\n' 'An invalid persisted Webhook header reached curl or notification state' >&2
        failed=1
    fi
    return "$failed"
}

ntc222_notify_webhook_event_rounds() {
    sed -i -e 's/^TG_DISABLED=false/TG_DISABLED=true/' -e 's/^WARN_PERCENTS=off/WARN_PERCENTS=80,90/' "$CONFIG_FILE" || return 1
    main --notify wecom --url - --enable <<< "https://127.0.0.1:$NTC222_HTTP_PORT/accepted" >/dev/null || return 1
    main --notify webhook --url - --enable <<< "http://127.0.0.1:$NTC222_HTTP_PORT/webhook/events" >/dev/null || return 1
    ntc22_tg_cron || return 1
    [ ! -e "$WORK_DIR/http-requests" ] || return 1
    NTC22_EPOCH=$((NTC22_EPOCH + 86400))
    ntc22_tg_usage normal 425
    printf 'HEALTH=error\nREASON=synthetic-monitor-error\nUPDATED_EPOCH=%s\n' "$NTC22_EPOCH" > "$MONITOR_HEALTH_FILE"
    : > "$WORK_DIR/reject-webhook"
    ntc22_tg_cron || return 1
    [ "$(jq -s '[.[] | select(.path == "/accepted")] | length' "$WORK_DIR/http-requests")" = 3 ] || return 1
    [ ! -e "$WORK_DIR/notify-channel-state/webhook/last_monitor_alert" ] || return 1
    [ -z "$(ntc_kv "$WORK_DIR/notify-channel-state/webhook/last_traffic_notification" WARN_SENT)" ] || return 1
    command rm -- "$WORK_DIR/reject-webhook" || return 1
    ntc22_tg_cron || return 1
    [ "$(jq -s '[.[] | select(.path == "/accepted")] | length' "$WORK_DIR/http-requests")" = 3 ] || return 1
    [ "$(ntc_kv "$WORK_DIR/notify-channel-state/webhook/last_traffic_notification" WARN_SENT)" = 80 ] || return 1
    ntc22_tg_usage limited 499
    ntc22_tg_cron || return 1
    ntc22_tg_usage shutdown 499
    ntc22_tg_cron || return 1
    ntc22_tg_usage normal 100
    printf 'HEALTH=ok\nREASON=\nUPDATED_EPOCH=%s\n' "$NTC22_EPOCH" > "$MONITOR_HEALTH_FILE"
    ntc22_tg_cron || return 1
    printf '2026-11-26\n' > "$PERIOD_STATE_FILE"
    sed -i 's/^PERIOD_START=.*/PERIOD_START=2026-11-26/' "$USAGE_STATE_FILE" || return 1
    ntc22_tg_cron || return 1
    ntc22_tg_cron || return 1
    jq -es '[.[] | select(.path == "/webhook/events") | .body | fromjson] |
        ([.[] | select(.event == "monitor_error") | .text | contains("\n")] | all) and
        map(.event + ":" + .level) == ["quota_warning:warning","monitor_error:critical","daily_report:info",
        "quota_warning:warning","monitor_error:critical","daily_report:info","limit_applied:warning","quota_warning:critical",
        "shutdown_warning:critical","limit_lifted:info","monitor_recovered:info","new_cycle:info"]' \
        "$WORK_DIR/http-requests" >/dev/null
}

test_ntc222_notify_webhook_event_levels_and_retry() {
    local rc=0 NTC222_HTTP_PID='' NTC222_HTTP_PORT=''
    ntc222_notify_fixture || return 1
    if ntc222_notify_loopback_start; then
        ntc222_notify_webhook_event_rounds || rc=$?
    else
        rc=1
    fi
    if [ -n "$NTC222_HTTP_PID" ]; then
        ntc222_notify_loopback_stop || rc=1
    fi
    return "$rc"
}

run_test 'Webhook loopback keeps its JSON contract, optional header and HTTP semantics' test_ntc222_notify_webhook_over_loopback
run_test 'Webhook headers stay private and malformed headers do not reach curl' test_ntc222_notify_webhook_header_is_private_and_validated
run_test 'Webhook header format and forbidden names match Dog' test_ntc222_notify_webhook_header_matches_dog
run_test 'Webhook emits all automatic event levels and only retries its failures' test_ntc222_notify_webhook_event_levels_and_retry

test_ntc223_notify_enable_requires_address() {
    local channel output before status failed=0
    ntc222_notify_fixture || return 1
    command rm -- "$CONFIG_FILE" || return 1
    for channel in wecom feishu dingtalk webhook; do
        main --notify "$channel" --url - --disable <<< '' >/dev/null || return 1
        before=$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab") || return 1
        status=0
        output=$(main --notify "$channel" --enable 2>&1) || status=$?
        if [ "$status" -ne 1 ] || [[ "$output" != *'请先填写地址再开启'* ]] ||
            [ "$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab")" != "$before" ]; then
            printf 'CLI allowed enabling %s without an address or changed saved state\n' "$channel" >&2
            failed=1
        fi
        main --notify "$channel" --disable >/dev/null || return 1
    done

    before=$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab") || return 1
    output=$(main --notify <<< $'4\n2\n\n0\n0' 2>&1) || return 1
    if [[ "$output" != *'请先填写地址再开启'* ]] ||
        [ "$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab")" != "$before" ]; then
        printf '%s\n' 'Menu allowed enabling Webhook without an address or changed saved state' >&2
        failed=1
    fi

    main --notify webhook --url - --enable <<< 'http://fixture.invalid/webhook' >/dev/null || return 1
    before=$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab") || return 1
    status=0
    output=$(main --notify webhook --url - <<< '' 2>&1) || status=$?
    if [ "$status" -ne 1 ] || [[ "$output" != *'请先填写地址再开启'* ]] ||
        [ "$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab")" != "$before" ]; then
        printf '%s\n' 'CLI cleared the address while Webhook was still enabled' >&2
        failed=1
    fi
    main --notify webhook --url - --disable <<< '' >/dev/null || return 1
    grep -Fxq 'WEBHOOK_URL=' "$NTC222_CHANNEL_CONFIG" && grep -Fxq 'WEBHOOK_ENABLED=false' "$NTC222_CHANNEL_CONFIG" || return 1
    [ "$(command cat "$WORK_DIR/crontab")" = '# fixture user task' ] || return 1
    return "$failed"
}

run_test 'enabling notifications requires an address in CLI and menu' test_ntc223_notify_enable_requires_address

test_ntc223_notify_reports_saved_config_when_cron_fails() {
    local entry output before status failed=0
    local message='配置已保存，但定时任务没有更新'
    ntc222_notify_fixture || return 1
    command rm -- "$CONFIG_FILE" || return 1
    crontab() {
        case "$#:${1:-}" in
            1:-l) command cat "$WORK_DIR/crontab" ;;
            1:*)
                [ ! -e "$WORK_DIR/fail-cron-write" ] || return 73
                command cp "$1" "$WORK_DIR/crontab"
                ;;
            *) return 90 ;;
        esac
    }
    for entry in cli menu; do
        ntc222_notify_configure_wecom || return 1
        before=$(sha256sum "$WORK_DIR/crontab") || return 1
        : > "$WORK_DIR/fail-cron-write"
        : > "$CRON_LOG"
        status=0
        if [ "$entry" = cli ]; then
            output=$(main --notify wecom --disable 2>&1) || status=$?
            [ "$status" -eq 1 ] || return 1
        else
            output=$(main --notify <<< $'1\n3\n\n0\n0' 2>&1) || return 1
        fi
        [ "$(ntc_kv "$NTC222_CHANNEL_CONFIG" WECOM_ENABLED)" = false ] || return 1
        [ "$(ntc_kv "$NTC222_CHANNEL_CONFIG" WECOM_URL)" = 'https://fixture.invalid/wecom?key=synthetic-channel-value' ] || return 1
        [ "$(sha256sum "$WORK_DIR/crontab")" = "$before" ] || return 1
        if [[ "$output" != *"$message"* || "$output" != *'sudo ntc notify wecom --disable'* || "$output" != *'再选一次 3 停用自动通知'* ]] ||
            ! grep -Fq "$message。请重试 ntc notify wecom --disable，或在该渠道菜单重选第 3 项（停用自动通知）。" "$CRON_LOG"; then
            printf 'Surviving config write lacked the saved-state or repair diagnostic in %s\n' "$entry" >&2
            failed=1
        fi
        command rm -- "$WORK_DIR/fail-cron-write" || return 1
        if [ "$entry" = cli ]; then
            main --notify wecom --disable >/dev/null || return 1
        else
            main --notify <<< $'1\n3\n\n0\n0' >/dev/null || return 1
        fi
        [ "$(command cat "$WORK_DIR/crontab")" = '# fixture user task' ] || return 1
    done

    # Failure to create cron before enabling is still a pre-save failure.
    before=$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab") || return 1
    : > "$WORK_DIR/fail-cron-write"
    status=0
    output=$(main --notify wecom --enable 2>&1) || status=$?
    [ "$status" -eq 1 ] && [[ "$output" == *'通知渠道未保存'* && "$output" != *"$message"* ]] || return 1
    [ "$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab")" = "$before" ] || return 1
    return "$failed"
}

run_test 'a saved notification configuration reports cron failure and permits retry' test_ntc223_notify_reports_saved_config_when_cron_fails

test_ntc223_notify_optional_fields_can_be_cleared_from_menu() {
    local output before cron_before key failed=0
    ntc222_notify_fixture || return 1
    command rm -- "$CONFIG_FILE" || return 1
    main --notify webhook --url - --header - --enable <<< $'http://fixture.invalid/webhook\nX-Fixture: synthetic-head' >/dev/null || return 1
    main --notify feishu --url - --secret - --keyword - --enable <<< $'https://fixture.invalid/feishu\nsynthetic-feishu-key\nsynthetic-feishu-word' >/dev/null || return 1
    main --notify dingtalk --url - --secret - --keyword - --enable <<< $'https://fixture.invalid/dingtalk\nsynthetic-ding-key\nsynthetic-ding-word' >/dev/null || return 1

    before=$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab") || return 1
    output=$(main --notify <<< $'4\n5\n\n\n0\n2\n5\n\n\n6\n\n\n0\n3\n5\n\n\n6\n\n\n0\n0') || return 1
    [ "$(sha256sum "$NTC222_CHANNEL_CONFIG" "$WORK_DIR/crontab")" = "$before" ] || return 1
    if [[ "$output" != *'回车不变，输入 - 清除'* ]]; then
        printf '%s\n' 'Notification menu did not show the optional-field clear gesture' >&2
        failed=1
    fi

    cron_before=$(sha256sum "$WORK_DIR/crontab") || return 1
    output=$(main --notify <<< $'4\n5\n-\n\n0\n2\n5\n-\n\n6\n-\n\n0\n3\n5\n-\n\n6\n-\n\n0\n0') || return 1
    for key in WEBHOOK_HEADER FEISHU_SECRET FEISHU_KEYWORD DINGTALK_SECRET DINGTALK_KEYWORD; do
        if ! grep -Fxq "$key=" "$NTC222_CHANNEL_CONFIG"; then
            printf 'Notification menu did not clear %s\n' "$key" >&2
            failed=1
        fi
    done
    for key in WEBHOOK FEISHU DINGTALK; do
        [ "$(ntc_kv "$NTC222_CHANNEL_CONFIG" "${key}_ENABLED")" = true ] || return 1
    done
    [ "$(sha256sum "$WORK_DIR/crontab")" = "$cron_before" ] || return 1
    [[ "$output" != *synthetic-head* && "$output" != *synthetic-feishu-key* && "$output" != *synthetic-ding-key* ]] || return 1

    # A literal dash is interpreted only by the menu. The CLI still uses an empty line.
    if main --notify webhook --header - <<< '-' >/dev/null 2>&1; then return 1; fi
    main --notify feishu --keyword - <<< '-' >/dev/null || return 1
    grep -Fxq 'FEISHU_KEYWORD=-' "$NTC222_CHANNEL_CONFIG" || return 1
    main --notify feishu --keyword - <<< '' >/dev/null || return 1
    grep -Fxq 'FEISHU_KEYWORD=' "$NTC222_CHANNEL_CONFIG" || return 1
    [ ! -e "$WORK_DIR/channel-requests" ] || return 1
    return "$failed"
}

run_test 'notification menus can clear optional credentials and keywords without changing CLI input' test_ntc223_notify_optional_fields_can_be_cleared_from_menu

test_ntc223_notify_saves_unknown_lines_unchanged() {
    local entry output expected_size cron_before failed=0
    ntc222_notify_fixture || return 1
    command rm -- "$CONFIG_FILE" || return 1
    ntc222_notify_configure_wecom || return 1
    {
        printf '%s\n' 'FUTURE_HEADER=  synthetic-unknown\value=more  ' $'FUTURE_HEADER=another\tvalue\r'
        printf '%s' 'FUTURE_SECRET=synthetic-final-without-newline'
    } > "$WORK_DIR/unknown-lines" || return 1
    command cat "$WORK_DIR/unknown-lines" >> "$NTC222_CHANNEL_CONFIG" || return 1
    expected_size=$(wc -c < "$WORK_DIR/unknown-lines") || return 1
    cron_before=$(sha256sum "$WORK_DIR/crontab") || return 1
    for entry in cli menu; do
        if [ "$entry" = cli ]; then
            output=$(main --notify wecom --url - <<< 'https://fixture.invalid/wecom?key=synthetic-new-cli-url') || return 1
            [ "$(ntc_kv "$NTC222_CHANNEL_CONFIG" WECOM_URL)" = 'https://fixture.invalid/wecom?key=synthetic-new-cli-url' ] || return 1
        else
            output=$(main --notify <<< $'2\n6\nsynthetic-menu-word\n\n0\n0') || return 1
            [ "$(ntc_kv "$NTC222_CHANNEL_CONFIG" FEISHU_KEYWORD)" = 'synthetic-menu-word' ] || return 1
        fi
        if ! cmp -s "$WORK_DIR/unknown-lines" <(tail -c "$expected_size" "$NTC222_CHANNEL_CONFIG"); then
            printf 'Unknown configuration lines changed after %s save\n' "$entry" >&2
            failed=1
            # Give the menu an independent baseline even if the CLI already dropped the lines.
            if [ "$entry" = cli ]; then
                sed -i '/^FUTURE_/d' "$NTC222_CHANNEL_CONFIG" || return 1
                command cat "$WORK_DIR/unknown-lines" >> "$NTC222_CHANNEL_CONFIG" || return 1
            fi
        fi
        [[ "$output" != *synthetic-unknown* && "$output" != *synthetic-final-without-newline* ]] || return 1
        [ "$(stat -c %a "$NTC222_CHANNEL_CONFIG")" = 600 ] || return 1
        [ "$(sha256sum "$WORK_DIR/crontab")" = "$cron_before" ] || return 1
    done
    [ ! -e "$WORK_DIR/channel-requests" ] || return 1
    return "$failed"
}

run_test 'notification CLI and menu preserve unknown configuration lines byte for byte' test_ntc223_notify_saves_unknown_lines_unchanged

test_ntc223_notify_distinguishes_network_failures() {
    local scenario reason output status fixture_curl_status=0 failed=0
    ntc222_notify_fixture || return 1
    sed -i 's/^TG_DISABLED=false/TG_DISABLED=true/' "$CONFIG_FILE" || return 1
    main --notify webhook --url - --header - --enable <<< $'http://fixture.invalid/webhook?token=synthetic-timeout-url\nX-Audit: synthetic-timeout-header' >/dev/null || return 1
    curl() {
        local config options="$*"
        config=$(command cat) || return 95
        [[ "$options" != *synthetic-timeout-* && "$options" != *synthetic-token* ]] || return 95
        case "$config" in
            'url = "http://fixture.invalid/webhook?token=synthetic-timeout-url"'$'\n'*)
                [[ "$config" == *'header = "X-Audit: synthetic-timeout-header"'* ]] || return 95
                printf '%s\n' "${options%% --config *}" >> "$WORK_DIR/webhook-curl-options"
                if [ "$fixture_curl_status" -ne 0 ]; then
                    printf '%s\n' 'synthetic-timeout-response'
                    printf '%s\n' 'synthetic-timeout-stderr' >&2
                    return "$fixture_curl_status"
                fi
                printf '\n204'
                ;;
            'url = "https://api.telegram.org/bot123:synthetic-token/sendMessage"')
                printf '%s\n' "${options%% --config *}" >> "$WORK_DIR/telegram-curl-options"
                printf '%s\n200' '{"ok":true,"result":{}}'
                ;;
            *) return 95 ;;
        esac
    }
    for scenario in '6:DNS 解析失败' '7:连接失败' '28:请求超时' '35:网络请求失败'; do
        fixture_curl_status=${scenario%%:*}
        reason=${scenario#*:}
        : > "$CRON_LOG"
        status=0
        output=$(main --notify test webhook 2>&1) || status=$?
        if [ "$status" -ne 1 ]; then
            printf 'CLI returned %s with requested fixture curl exit %s\n' "$status" "$fixture_curl_status" >&2
            return 1
        fi
        if [[ "$output" != *"$reason"* ]] || ! grep -Fq "Webhook：发送失败（$reason）" "$CRON_LOG"; then
            printf 'Webhook did not classify curl exit %s in UI and log\n' "$fixture_curl_status" >&2
            failed=1
        fi
        if [[ "$output" == *synthetic-timeout-* ]] || grep -Fq 'synthetic-timeout-' "$CRON_LOG"; then
            printf 'Webhook disclosed fixture request or response details on curl exit %s\n' "$fixture_curl_status" >&2
            return 1
        fi
    done

    ntc22_tg_cron || return 1
    ntc22_tg_usage limited 499
    : > "$CRON_LOG"
    fixture_curl_status=28
    ntc22_tg_cron || return 1
    if ! grep -Fq 'Webhook：发送失败（请求超时）' "$CRON_LOG"; then
        printf '%s\n' 'Scheduled notification did not log the timeout' >&2
        failed=1
    fi
    fixture_curl_status=0
    ntc22_tg_cron || return 1
    if [ "$(ntc_kv "$WORK_DIR/notify-channel-state/webhook/last_traffic_notification" STATUS)" != 限速 ]; then
        printf '%s\n' 'Scheduled notification did not advance after a successful retry' >&2
        return 1
    fi
    if [ "$(wc -l < "$WORK_DIR/webhook-curl-options")" != 6 ]; then
        printf '%s\n' 'The fixture did not observe four manual and two scheduled Webhook requests' >&2
        return 1
    fi
    if grep -vE -q -- '(^| )--connect-timeout 5 --max-time 10( |$)' "$WORK_DIR/webhook-curl-options"; then
        printf '%s\n' 'Webhook did not use the fixed 5-second connection and 10-second total timeout' >&2
        failed=1
    fi
    if ! main --test >/dev/null; then
        printf '%s\n' 'The Telegram test entry failed in the timeout fixture' >&2
        return 1
    fi
    [ "$(wc -l < "$WORK_DIR/telegram-curl-options")" = 2 ] || return 1
    if grep -vE -q -- '(^| )--connect-timeout 10 --max-time 30( |$)' "$WORK_DIR/telegram-curl-options"; then return 1; fi
    return "$failed"
}

run_test 'notifications classify network errors and retain Telegram timeout settings' test_ntc223_notify_distinguishes_network_failures
