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
        [[ "$*" != *127.0.0.1* && "$*" != *synthetic* && "$*" != *testsecret* && "$*" != *AOc8oJ7* && "$*" != *7LVwF0dAF3* ]] || return 95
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
