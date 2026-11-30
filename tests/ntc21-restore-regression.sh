#!/usr/bin/env bash
# 由 regression.sh 装载；保留真实恢复/启用/回滚/锁/清理/cron 调用链，只桩外部命令。
# shellcheck disable=SC2034,SC2317,SC2329
ntc21_restore_case() {
    local initial="$1" failure="${2:-none}" work name rc=0
    local monitor_locked=false first_publication=true lock_attempts=0 now=1800000000
    local source_file target_file candidate_disabled state_mode state_until
    work=$(mktemp -d "$TEST_ROOT/ntc21-restore.XXXXXX") || return 1
    WORK_DIR="$work"
    CONFIG_FILE="$work/config"
    BACKUP_CONFIG_FILE="$work/config.disabled.backup"
    ENFORCEMENT_STATE_FILE="$work/enforcement"
    TC_STATE_FILE="$work/tc-state"
    SHUTDOWN_STATE_FILE="$work/shutdown-state"
    MONITOR_LOCK_FILE="$work/monitor.lock"
    ROOT_CRONTAB_LOCK_FILE="$work/cron.lock"
    SCRIPT_PATH="$work/monitor.sh"
    CRON_COMMENT='# TrafficCop-Lite Monitor'
    TMPDIR="$work"
    printf '%s\n' '# fixture, never executed' > "$SCRIPT_PATH"
    printf '%s\n' LIMIT_MODE=tc TRAFFIC_LIMIT=50 > "$BACKUP_CONFIG_FILE"
    printf '%s\n' LIMIT_MODE=tc TRAFFIC_LIMIT=100 > "$CONFIG_FILE"
    case "$initial" in
        disabled|disabled-paused) printf '%s\n' DISABLED=true >> "$CONFIG_FILE" ;;
        missing) rm -f "$CONFIG_FILE" ;;
    esac
    case "$initial" in
        paused|disabled-paused)
            printf '%s\n' MODE=paused UNTIL_EPOCH=0 REASON=manual > "$ENFORCEMENT_STATE_FILE"
            ;;
        grace)
            printf '%s\n' MODE=grace "UNTIL_EPOCH=$((now + 3600))" REASON=manual > "$ENFORCEMENT_STATE_FILE"
            ;;
        expired)
            printf '%s\n' MODE=grace "UNTIL_EPOCH=$((now - 60))" REASON=manual > "$ENFORCEMENT_STATE_FILE"
            ;;
    esac
    [ ! -f "$CONFIG_FILE" ] || cp "$CONFIG_FILE" "$work/config.before" || return 1
    [ ! -f "$ENFORCEMENT_STATE_FILE" ] || cp "$ENFORCEMENT_STATE_FILE" "$work/enforcement.before" || return 1
    printf '%s\n' owned-tc > "$TC_STATE_FILE"
    printf '%s\n' 'MAILTO=fixture@example.invalid' > "$work/crontab"
    cp "$work/crontab" "$work/crontab.before" || return 1

    for name in restore_machine_limit enable_machine_limit begin_enable_grace rollback_enable_machine_limit \
        enable_rollback_state_text write_enforcement_state_file acquire_monitor_cleanup_lock \
        release_monitor_cleanup_lock clear_tc_rules clear_tc_rules_with_lock cancel_owned_shutdown \
        has_pending_shutdown pending_shutdown_matches_owned_state shutdown_task_token_from_state \
        add_cron_job read_current_crontab acquire_root_crontab_lock release_root_crontab_lock \
        filter_crontab_scripts; do
        load_function "$ROOT_DIR/trafficcop-lite-machine-limit.sh" "$name" || return 1
    done

    # 只在外部命令边界观察发布/cron 可见状态；绝不替换产品 helper。
    date() {
        if [ "${1:-}" = +%s ]; then
            printf '%s\n' "$now"
        else
            command date "$@"
        fi
    }
    flock() {
        local descriptor="${!#}"
        if [ "$descriptor" = 9 ]; then
            if [ "${1:-}" = -u ]; then
                monitor_locked=false
                # 模拟 cron 在释放监控锁后立刻运行。
                if grep -Fxq TRAFFIC_LIMIT=50 "$CONFIG_FILE" 2>/dev/null &&
                   ! grep -Fxq DISABLED=true "$CONFIG_FILE"; then
                    state_mode=$(ntc_kv "$ENFORCEMENT_STATE_FILE" MODE) || state_mode=''
                    state_until=$(ntc_kv "$ENFORCEMENT_STATE_FILE" UNTIL_EPOCH) || state_until=0
                    if [ "$state_mode" != paused ] &&
                       { [ "$state_mode" != grace ] || [ "$state_until" -le "$now" ]; }; then
                        printf '%s\n' 'cron saw an active restored config without a safe guard' >> "$work/violations"
                    fi
                fi
            else
                lock_attempts=$((lock_attempts + 1))
                if { [ "$failure" = publish-lock ] && [ "$lock_attempts" -eq 1 ]; } ||
                   { [ "$failure" = enable-lock ] && [ "$lock_attempts" -eq 2 ]; }; then
                    : > "$work/failure-fired"
                    return 1
                fi
                monitor_locked=true
            fi
        fi
    }
    cp() {
        if [ "$failure" = candidate ] && [ "${1:-}" = "$BACKUP_CONFIG_FILE" ]; then
            : > "$work/failure-fired"
            return 1
        fi
        command cp "$@"
    }
    mv() {
        source_file="${*: -2:1}"
        target_file="${!#}"
        # 每个移动源和目的地都必须属于本用例的私有夹具。
        case "$source_file:$target_file" in "$work/"*:"$work/"*) ;; *) return 1 ;; esac
        if [ "$target_file" = "$CONFIG_FILE" ] && grep -Fxq TRAFFIC_LIMIT=50 "$source_file"; then
            if $first_publication; then
                first_publication=false
                candidate_disabled=false
                grep -Fxq DISABLED=true "$source_file" && candidate_disabled=true
                printf 'locked=%s disabled=%s\n' "$monitor_locked" "$candidate_disabled" > "$work/publication"
                if ! $monitor_locked || ! $candidate_disabled; then
                    printf '%s\n' 'restored config was first published before a locked disabled candidate' >> "$work/violations"
                fi
                if [ "$failure" = publish ]; then
                    : > "$work/failure-fired"
                    return 1
                fi
            elif ! grep -Fxq DISABLED=true "$source_file"; then
                state_mode=$(ntc_kv "$ENFORCEMENT_STATE_FILE" MODE) || state_mode=''
                state_until=$(ntc_kv "$ENFORCEMENT_STATE_FILE" UNTIL_EPOCH) || state_until=0
                if [ "$state_mode" != paused ] &&
                   { [ "$state_mode" != grace ] || [ "$state_until" -le "$now" ]; }; then
                    printf '%s\n' 'active restored config was published without a safe guard' >> "$work/violations"
                fi
                if [ "$failure" = activate ] && [ ! -e "$work/failure-fired" ]; then
                    : > "$work/failure-fired"
                    return 1
                fi
            fi
        fi
        if [ "$failure" = grace-commit ] && [ "$target_file" = "$ENFORCEMENT_STATE_FILE" ] &&
           [[ "$source_file" == *.enable-candidate.* ]]; then
            : > "$work/failure-fired"
            return 1
        fi
        command mv "$@" || return 1
        if [ "$target_file" = "$CONFIG_FILE" ] && ! $monitor_locked &&
           grep -Fxq TRAFFIC_LIMIT=50 "$CONFIG_FILE" && ! grep -Fxq DISABLED=true "$CONFIG_FILE"; then
            state_mode=$(ntc_kv "$ENFORCEMENT_STATE_FILE" MODE) || state_mode=''
            state_until=$(ntc_kv "$ENFORCEMENT_STATE_FILE" UNTIL_EPOCH) || state_until=0
            if [ "$state_mode" != paused ] &&
               { [ "$state_mode" != grace ] || [ "$state_until" -le "$now" ]; }; then
                printf '%s\n' 'cron could enforce the over-limit restored config immediately after publication' >> "$work/violations"
            fi
        fi
    }
    bash() {
        [ "${1:-}" = "$SCRIPT_PATH" ] || return 1
        case "${2:-}" in
            --tc-clear-owned)
                $monitor_locked || { printf '%s\n' 'TC cleanup ran without monitor lock' >> "$work/violations"; return 1; }
                if [ "$failure" = clear ] && [ ! -e "$work/failure-fired" ]; then
                    : > "$work/failure-fired"
                    return 1
                fi
                rm -f "$TC_STATE_FILE"
                printf '%s\n' clear >> "$work/calls"
                ;;
            --check)
                if $monitor_locked; then
                    printf '%s\n' 'monitor check would deadlock behind restore monitor lock' >> "$work/violations"
                    return 1
                fi
                printf '%s\n' check >> "$work/calls"
                if [ "$failure" = check ]; then
                    : > "$work/failure-fired"
                    return 1
                fi
                ;;
            *) return 1 ;;
        esac
    }
    crontab() {
        if [ "${1:-}" = -l ]; then
            command cat "$work/crontab"
        else
            if [ "$failure" = cron ]; then
                : > "$work/failure-fired"
                return 1
            fi
            command cp "$1" "$work/crontab"
        fi
    }
    shutdown() {
        printf '%s\n' 'unexpected shutdown command' >> "$work/violations"
        return 1
    }
    systemctl() {
        printf '%s\n' 'unexpected systemctl command' >> "$work/violations"
        return 1
    }
    tc() {
        printf '%s\n' 'unexpected direct TC command' >> "$work/violations"
        return 1
    }
    busctl() {
        return 1
    }
    pgrep() {
        return 1
    }

    restore_machine_limit > "$work/out" 2>&1 || rc=$?
    if [ -s "$work/violations" ]; then
        command cat "$work/violations" >&2
        return 1
    fi
    $monitor_locked && return 1
    if [ "$failure" = none ]; then
        [ "$rc" -eq 0 ] || { command cat "$work/out" >&2; return 1; }
        assert_file_content 'locked=true disabled=true' "$work/publication" || return 1
        ! grep -q '^DISABLED=' "$CONFIG_FILE" || return 1
        grep -Fxq TRAFFIC_LIMIT=50 "$CONFIG_FILE" || return 1
        [ ! -f "$TC_STATE_FILE" ] || return 1
        case "$initial" in
            paused|grace) cmp -s "$work/enforcement.before" "$ENFORCEMENT_STATE_FILE" || return 1 ;;
            *)
                grep -Fxq MODE=grace "$ENFORCEMENT_STATE_FILE" &&
                    grep -Fxq "UNTIL_EPOCH=$((now + 600))" "$ENFORCEMENT_STATE_FILE" &&
                    grep -Fxq REASON=enable "$ENFORCEMENT_STATE_FILE" || return 1
                ;;
        esac
        grep -Fxq check "$work/calls" || return 1
        grep -Fq "$SCRIPT_PATH --run" "$work/crontab" || return 1
    else
        [ "$rc" -ne 0 ] && [ -e "$work/failure-fired" ] || return 1
        if [ -e "$work/config.before" ]; then
            cmp -s "$work/config.before" "$CONFIG_FILE" || return 1
        else
            [ ! -e "$CONFIG_FILE" ] || return 1
        fi
        cmp -s "$work/crontab.before" "$work/crontab" || return 1
        case "$initial:$failure" in
            disabled-paused:publish-lock|disabled-paused:candidate|disabled-paused:publish|disabled-paused:enable-lock)
                cmp -s "$work/enforcement.before" "$ENFORCEMENT_STATE_FILE" || return 1
                ;;
            disabled-paused:*) [ ! -e "$ENFORCEMENT_STATE_FILE" ] || return 1 ;;
            *)
                if [ -e "$work/enforcement.before" ]; then
                    cmp -s "$work/enforcement.before" "$ENFORCEMENT_STATE_FILE" || return 1
                else
                    [ ! -e "$ENFORCEMENT_STATE_FILE" ] || return 1
                fi
                ;;
        esac
        case "$failure" in
            publish-lock|candidate|publish|enable-lock) [ -e "$TC_STATE_FILE" ] || return 1 ;;
            *) [ ! -e "$TC_STATE_FILE" ] || return 1 ;;
        esac
    fi
}

test_ntc21_restore_publishes_only_locked_disabled_candidate() {
    ntc21_restore_case disabled
}

test_ntc21_restore_preserves_enabled_pause_and_valid_grace() {
    local state
    for state in paused grace; do
        ( ntc21_restore_case "$state" ) || return 1
    done
}

test_ntc21_restore_installs_fresh_enable_grace_when_needed() {
    local state
    for state in active expired disabled-paused missing; do
        ( ntc21_restore_case "$state" ) || return 1
    done
}

test_ntc21_restore_failures_restore_original_config_and_guard() {
    local state failure scenarios=0
    for state in disabled-paused paused grace active missing; do
        for failure in candidate publish-lock publish enable-lock clear grace-commit activate check cron; do
            # 已启用的暂停/有效宽限不提交新 grace，自然不会触发该外部失败点。
            if [ "$failure" = grace-commit ] && { [ "$state" = paused ] || [ "$state" = grace ]; }; then
                continue
            fi
            ( ntc21_restore_case "$state" "$failure" ) || {
                printf 'restore rollback failed: initial=%s failure=%s\n' "$state" "$failure" >&2
                return 1
            }
            scenarios=$((scenarios + 1))
        done
    done
    printf 'restore external failure matrix: %s scenarios passed\n' "$scenarios"
}

run_test 'restore publishes a disabled candidate under the monitor lock (2.1)' test_ntc21_restore_publishes_only_locked_disabled_candidate
run_test 'restore keeps enabled pause and valid grace without deadlocking the monitor (2.1)' test_ntc21_restore_preserves_enabled_pause_and_valid_grace
run_test 'restore gives active, expired, disabled and missing configs a fresh enable grace (2.1)' test_ntc21_restore_installs_fresh_enable_grace_when_needed
run_test 'restore external failures roll back config and enforcement at every transaction stage (2.1)' test_ntc21_restore_failures_restore_original_config_and_guard
