#!/usr/bin/env bash
# 真实生命周期入口 + 外部命令桩；所有文件和锁均限制在 TEST_ROOT 内。
# shellcheck disable=SC2034,SC2317,SC2329
ntc21_lifecycle_wait() {
    local path="$1" deadline=$((SECONDS + 12))
    while [ ! -e "$path" ]; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.01
    done
}

ntc21_lifecycle_bundle() {
    local directory="$1" version="$2" name
    mkdir -p "$directory" || return 1
    for name in trafficcop-lite.sh trafficcop-lite-monitor.sh trafficcop-lite-telegram.sh trafficcop-lite-machine-limit.sh; do
        printf '#!/bin/bash\nSCRIPT_VERSION="%s"\n# lifecycle fixture\n' "$version" > "$directory/$name" || return 1
    done
    (cd "$directory" && sha256sum trafficcop-lite*.sh > SHA256SUMS)
}

ntc21_lifecycle_worker() {
    local source_file="$1" work="$2" role="$3" action="$4" status=0
    export TMPDIR="$work/tmp"
    export TRAFFICCOP_LIFECYCLE_LOCK_FILE="$work/lifecycle.lock"
    export TRAFFICCOP_ROOT_CRONTAB_LOCK_FILE="$work/cron.lock"
    export TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$work/shared-crontab.lock"
    export TRAFFIC_TOOLS_TC_RECOVERY_RUNNER="$work/recovery.sh"
    export TRAFFIC_TOOLS_TC_RECOVERY_UNIT_FILE="$work/recovery.service"
    export SYSTEMD_SHUTDOWN_SCHEDULED_FILE="$work/no-scheduled-shutdown"
    # 仅在副本中重写系统路径；source guard 保留，绝不执行产品顶层 main。
    sed -e "s|/etc/trafficcop-lite|$work/install|g" \
        -e "s|/usr/local/bin/ntc|$work/ntc|g" \
        -e "s|/usr/local/bin/ncl|$work/ncl|g" \
        -e "s|/usr/local/bin/tc|$work/tc-link|g" \
        -e "s|/usr/local/bin/port-traffic-dog.sh|$work/no-dog.sh|g" \
        -e "s|/etc/port-traffic-dog|$work/no-dog|g" \
        "$source_file" > "$work/source-$role.sh" || return 1
    # shellcheck source=/dev/null
    source "$work/source-$role.sh" || return 1
    RAW_BASE="https://fixture.invalid/$role"
    TC_BIN=tc
    TC_RECOVERY_SYSTEMCTL=systemctl
    curl() {
        local url='' destination='' argument
        while [ "$#" -gt 0 ]; do
            argument="$1"
            shift
            case "$argument" in
                -o) destination="$1"; shift ;;
                https://fixture.invalid/*) url="$argument" ;;
            esac
        done
        [ -n "$url" ] && [ -n "$destination" ] || return 1
        : > "$work/download-$role"
        command cp "$work/releases/$role/${url##*/}" "$destination"
    }
    cmp() {
        if [ "$role" = old ] && [[ "$*" == *'.trafficcop-lite-machine-limit.sh.new.'* ]] &&
            [ ! -e "$work/old-paused" ]; then
            : > "$work/old-paused"
            ntc21_lifecycle_wait "$work/release-old" || return 1
        fi
        command cmp "$@"
    }
    flock() {
        local descriptor="${!#}" target
        target=$(readlink "/proc/$BASHPID/fd/$descriptor" 2>/dev/null) || target=''
        if [ "$target" = "$TRAFFICCOP_LIFECYCLE_LOCK_FILE" ] && [ "${1:-}" != -u ]; then
            : > "$work/lock-attempt-$role"
            if [ "$action" = lock-fail ]; then
                : > "$work/lock-failed"
                return 1
            fi
        fi
        if [ "$target" = "$WORK_DIR/tg_notifier.lock" ] && [ "${1:-}" != -u ] &&
            [ "$action" = telegram-lock-fail ]; then
            : > "$work/telegram-lock-failed"
            return 1
        fi
        command flock "$@"
    }
    crontab() {
        if [ "${1:-}" = -l ]; then
            command cat "$work/crontab"
        else
            command cp "$1" "$work/crontab"
        fi
    }
    pkill() {
        return 0
    }
    systemctl() {
        printf '%s\n' "$*" >> "$work/systemctl-calls"
        return 0
    }
    shutdown() {
        printf '%s\n' "$*" >> "$work/shutdown-calls"
        return 1
    }
    tc() {
        printf '%s\n' "$*" >> "$work/tc-calls"
        return 1
    }
    mv() {
        local arg
        if [ "$action" = telegram-rollback ] && [ ! -f "$work/telegram-fault" ]; then
            for arg in "$@"; do
                if [ "$arg" = "$WORK_DIR/trafficcop-lite-telegram.sh" ]; then
                    printf 'changed during failed publish\n' > "$WORK_DIR/telegram-recipients/fixture/last_daily_report"
                    : > "$work/telegram-fault"
                    return 1
                fi
            done
        fi
        if [ "$action" = notify-rollback ] && [ ! -f "$work/notify-fault" ] &&
            [ "${*: -1}" = "$WORK_DIR/trafficcop-lite-telegram.sh" ]; then
            printf 'changed during failed publish\n' > "$WORK_DIR/notify_channels.conf"
            printf 'changed during failed publish\n' > "$WORK_DIR/notify-channel-state/wecom/last_daily_report"
            printf '1795608000\n' > "$WORK_DIR/notify-channel-state/wecom/last_monitor_alert"
            : > "$work/notify-fault"
            return 1
        fi
        command mv "$@"
    }
    rm() {
        local argument
        for argument in "$@"; do
            case "$argument" in
                -*) ;;
                "$work"/*) ;;
                *) printf 'unsafe rm: %s\n' "$argument" >&2; return 1 ;;
            esac
            if [ "$action" = shortcut-fail ] && [ "$argument" = "$SHORTCUT_PATH" ]; then
                : > "$work/rm-failed"
                return 1
            fi
        done
        command rm "$@"
    }
    case "$action" in
        uninstall|shortcut-fail)
            uninstall_lite < "$work/uninstall-input" || status=$?
            ;;
        *)
            update_scripts "$RAW_BASE" || status=$?
            printf '%s\n%s\n' "${UPDATE_PREVIOUS_VERSION:-missing}" "${UPDATE_NEW_VERSION:-missing}" > "$work/versions-$role"
            ;;
    esac
    printf '%s\n' "$status" > "$work/status-$role"
    return "$status"
}

ntc21_lifecycle_prepare() {
    local work="$1"
    mkdir -p "$work/tmp" "$work/install" "$work/releases" || return 1
    ntc21_lifecycle_bundle "$work/install" 2.0.0 || return 1
    ntc21_lifecycle_bundle "$work/releases/old" 2.1.0 || return 1
    ntc21_lifecycle_bundle "$work/releases/new" 2.2.0 || return 1
    printf '%s\n' '# external cron retained' > "$work/crontab"
    printf 'UNINSTALL\nn\n' > "$work/uninstall-input"
}

ntc21_lifecycle_spawn() {
    /bin/bash "$ROOT_DIR/tests/ntc21-lifecycle-regression.sh" --worker \
        "${NTC21_LIFECYCLE_SOURCE:-$ROOT_DIR/trafficcop-lite.sh}" "$@"
}

# 旧候选在全部验证后暂停；无锁时新版先结束，再让旧版晚覆盖。
# 有锁时新版先到达真实 flock 边界，然后旧版提交，新版重新读取并提交。
test_ntc21_lifecycle_updates_are_serialized() {
    local work old_pid new_pid status=0 deadline
    work=$(mktemp -d "$TEST_ROOT/ntc21-lifecycle-update.XXXXXX") || return 1
    ntc21_lifecycle_prepare "$work" || return 1
    ntc21_lifecycle_spawn "$work" old update > "$work/old-output" 2>&1 &
    old_pid=$!
    if ! ntc21_lifecycle_wait "$work/old-paused"; then
        : > "$work/release-old"
        wait "$old_pid" || true
        return 1
    fi
    ntc21_lifecycle_spawn "$work" new update > "$work/new-output" 2>&1 &
    new_pid=$!
    deadline=$((SECONDS + 12))
    while [ ! -e "$work/status-new" ] && [ ! -e "$work/lock-attempt-new" ]; do
        if [ "$SECONDS" -ge "$deadline" ]; then status=1; break; fi
        sleep 0.01
    done
    : > "$work/release-old"
    wait "$old_pid" || status=1
    wait "$new_pid" || status=1
    if ! grep -Fxq 'SCRIPT_VERSION="2.2.0"' "$work/install/trafficcop-lite.sh"; then
        printf 'stale candidate overwrote newer install: %s\n' "$work" >&2
        status=1
    fi
    # 输出变量须在调用者 shell 保留，而且新进程必须在旧进程提交后读取已安装版本。
    if [ "$(command cat "$work/versions-new")" != $'2.1.0\n2.2.0' ]; then
        printf 'update globals did not reflect serialized candidate read: %s\n' "$work" >&2
        status=1
    fi
    return "$status"
}

# 更新持锁暂停时卸载只能排队，不能先删掉仍在更新的目录。
test_ntc21_lifecycle_uninstall_waits_for_update() {
    local work old_pid uninstall_pid status=0 deadline
    work=$(mktemp -d "$TEST_ROOT/ntc21-lifecycle-uninstall.XXXXXX") || return 1
    ntc21_lifecycle_prepare "$work" || return 1
    ntc21_lifecycle_spawn "$work" old update > "$work/old-output" 2>&1 &
    old_pid=$!
    if ! ntc21_lifecycle_wait "$work/old-paused"; then
        : > "$work/release-old"
        wait "$old_pid" || true
        return 1
    fi
    ntc21_lifecycle_spawn "$work" remove uninstall > "$work/remove-output" 2>&1 &
    uninstall_pid=$!
    deadline=$((SECONDS + 12))
    while [ ! -e "$work/status-remove" ] && [ ! -e "$work/lock-attempt-remove" ]; do
        if [ "$SECONDS" -ge "$deadline" ]; then status=1; break; fi
        sleep 0.01
    done
    if [ ! -d "$work/install" ] || [ -e "$work/status-remove" ]; then
        printf 'uninstall deleted directory while update was paused: %s\n' "$work" >&2
        status=1
    fi
    : > "$work/release-old"
    wait "$old_pid" || status=1
    wait "$uninstall_pid" || status=1
    [ ! -d "$work/install" ] || status=1
    # 锁不能随安装目录一起删除；后继进程必须仍使用同一个 inode。
    [ -f "$work/lifecycle.lock" ] || status=1
    return "$status"
}

test_ntc21_lifecycle_shortcut_failure_is_reported() {
    local work status=0
    work=$(mktemp -d "$TEST_ROOT/ntc21-lifecycle-shortcut.XXXXXX") || return 1
    ntc21_lifecycle_prepare "$work" || return 1
    ln -s "$work/install/trafficcop-lite.sh" "$work/ntc" || return 1
    ln -s "$work/install/trafficcop-lite.sh" "$work/ncl" || return 1
    ln -s "$work/foreign-target" "$work/tc-link" || return 1
    ntc21_lifecycle_spawn "$work" remove shortcut-fail > "$work/remove-output" 2>&1 && status=1
    [ -e "$work/rm-failed" ] || status=1
    [ ! -d "$work/install" ] || status=1
    [ -L "$work/ntc" ] || status=1
    [ ! -L "$work/ncl" ] || status=1
    [ "$(readlink "$work/tc-link")" = "$work/foreign-target" ] || status=1
    if grep -Fq '卸载完成。' "$work/remove-output"; then status=1; fi
    grep -Fq '卸载未完整完成' "$work/remove-output" || status=1
    return "$status"
}

test_ntc21_lifecycle_lock_failure_is_nonmutating() {
    local work status=0
    work=$(mktemp -d "$TEST_ROOT/ntc21-lifecycle-lock-fail.XXXXXX") || return 1
    ntc21_lifecycle_prepare "$work" || return 1
    ntc21_lifecycle_spawn "$work" new lock-fail > "$work/output" 2>&1 && status=1
    [ -e "$work/lock-failed" ] || status=1
    [ ! -e "$work/download-new" ] || status=1
    grep -Fxq 'SCRIPT_VERSION="2.0.0"' "$work/install/trafficcop-lite.sh" || status=1
    return "$status"
}

if [ "${1:-}" = --worker ]; then
    shift
    ntc21_lifecycle_worker "$@"
    exit $?
fi

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
    : "${TMPDIR:?run with TMPDIR set to the task tmp directory}"
    TEST_ROOT=$(mktemp -d "$TMPDIR/ntc21-lifecycle.XXXXXX") || exit 1
    PASSED=0
    FAILED=0
    run_test() {
        local label="$1"
        shift
        if ("$@"); then
            printf 'PASS %s\n' "$label"
            PASSED=$((PASSED + 1))
        else
            printf 'FAIL %s\n' "$label"
            FAILED=$((FAILED + 1))
        fi
    }
fi

run_test 'lifecycle serializes candidate reads and preserves update globals (2.1)' test_ntc21_lifecycle_updates_are_serialized
run_test 'lifecycle uninstall waits for update and retains stable lock file (2.1)' test_ntc21_lifecycle_uninstall_waits_for_update
run_test 'uninstall reports shortcut rm failure without restoring deleted body (2.1)' test_ntc21_lifecycle_shortcut_failure_is_reported
run_test 'lifecycle lock failure leaves installed release untouched (2.1)' test_ntc21_lifecycle_lock_failure_is_nonmutating

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    printf 'lifecycle: %s passed, %s failed; evidence %s\n' "$PASSED" "$FAILED" "$TEST_ROOT"
    [ "$FAILED" -eq 0 ]
fi
