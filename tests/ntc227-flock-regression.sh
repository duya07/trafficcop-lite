#!/usr/bin/env bash
# busybox 自带的 flock 不支持 -w：要在加锁前认出来并补装，且不能说成“另一个 NTC 操作正在进行”。
# shellcheck disable=SC1090,SC1091,SC2030,SC2031,SC2034,SC2317,SC2329

# 与 busybox 一致：遇到 -w 就报错，其余用法正常。$work/flock-ready 存在后换成完整版。
ntc227_busybox_flock() {
    flock() {
        if [ ! -e "$work/flock-ready" ]; then
            case " $* " in *' -w '*) printf 'flock: unrecognized option: w\n' >&2; return 1 ;; esac
        fi
        command flock "$@"
    }
}

test_ntc227_flock_without_wait_is_missing_dependency() {
    local work script
    work=$(mktemp -d "$TEST_ROOT/ntc227-missing.XXXXXX") || return 1
    for script in trafficcop-lite.sh trafficcop-lite-monitor.sh trafficcop-lite-telegram.sh trafficcop-lite-machine-limit.sh; do
        (
            # shellcheck source=/dev/null
            source "$ROOT_DIR/$script" || exit 1
            case "$script" in
                trafficcop-lite.sh) probe() { dependency_tools_available util-linux flock; } ;;
                trafficcop-lite-monitor.sh) probe() { required_command_available flock && dependency_tools_available util-linux flock; } ;;
                trafficcop-lite-telegram.sh) probe() { local out; out=$(check_runtime_dependencies cron 2>&1); [[ "$out" != *缺少运行依赖：*flock* ]]; } ;;
                *) probe() { local out; out=$(machine_require_dependencies batch 2>&1); [[ "$out" != *缺少运行依赖：*flock* ]]; } ;;
            esac
            probe || { echo "$script：完整版 flock 被当成缺失" >&2; exit 1; }
            ntc227_busybox_flock
            ! probe || { echo "$script：没认出不支持 -w 的 flock" >&2; exit 1; }
        ) || return 1
    done
}

test_ntc227_alpine_flock_package() {
    (
        source "$ROOT_DIR/trafficcop-lite.sh" || exit 1
        work="$TEST_ROOT"; ntc227_busybox_flock
        dependency_non_apt_report apk > /dev/null
        case " ${DEPENDENCY_MISSING_PACKAGES[*]} " in *' flock '*) ;; *) exit 1 ;; esac
        dependency_non_apt_report dnf > /dev/null
        case " ${DEPENDENCY_MISSING_PACKAGES[*]} " in *' util-linux '*) ;; *) exit 1 ;; esac
    ) || return 1
    (
        source "$ROOT_DIR/trafficcop-lite-monitor.sh" || exit 1
        PACKAGE_MANAGER=apk; packages_to_install=()
        add_package_for_command flock
        [ "${packages_to_install[*]}" = flock ]
    )
}

# 走真实 main：$1=ok（能装上）|fail（装不上），$2=参数。
ntc227_run_monitor() {
    local result="$1"
    shift
    (
        source "$ROOT_DIR/trafficcop-lite-monitor.sh" || exit 1
        WORK_DIR="$work"; LOCK_FILE="$work/monitor.lock"; LOG_FILE="$work/monitor.log"; CONFIG_FILE="$work/config"
        ntc227_busybox_flock
        detect_package_manager() { echo apk; }
        run_privileged() {
            printf '%s\n' "$*" >> "$work/packages"
            [ "$result" = ok ] || return 1
            : > "$work/flock-ready"
        }
        check_and_install_packages() { return 0; }
        config_set_cli() { echo saved; }
        configure_menu() { echo menu; }
        main "$@"
    ) > "$work/output" 2>&1
}

test_ntc227_config_installs_flock_before_locking() {
    local work action expected
    for action in --config-set --configure; do
        work=$(mktemp -d "$TEST_ROOT/ntc227-install.XXXXXX") || return 1
        [ "$action" = --configure ] && expected=menu || expected=saved
        ntc227_run_monitor ok "$action" || { cat "$work/output" >&2; return 1; }
        [ "$(cat "$work/packages")" = 'apk add --no-cache flock' ] || return 1
        grep -Fxq "$expected" "$work/output" || return 1
        ! grep -q '另一个' "$work/output" || return 1
    done
}

test_ntc227_unusable_flock_is_not_reported_as_busy() {
    local work action
    for action in --config-set --check --tc-recover-owned; do
        work=$(mktemp -d "$TEST_ROOT/ntc227-unusable.XXXXXX") || return 1
        ! ntc227_run_monitor fail "$action" || return 1
        grep -Fq 'apk add flock' "$work/output" || { cat "$work/output" >&2; return 1; }
        ! grep -q '另一个' "$work/output" || return 1
    done
    # 只有配置入口会安装软件包。
    [ ! -e "$work/packages" ]
}

test_ntc227_busy_lock_keeps_its_message() {
    local work
    work=$(mktemp -d "$TEST_ROOT/ntc227-busy.XXXXXX") || return 1
    (
        source "$ROOT_DIR/trafficcop-lite-monitor.sh" || exit 1
        WORK_DIR="$work"; LOCK_FILE="$work/monitor.lock"; LOG_FILE="$work/monitor.log"
        flock() { [ "$*" != '-w 15 9' ] || return 1; command flock "$@"; }
        ! main --check
    ) > "$work/output" 2>&1 || return 1
    grep -Fq '另一个 NTC 操作正在进行' "$work/output" && ! grep -Fq 'apk add flock' "$work/output"
}

test_ntc227_update_explains_unusable_flock() {
    local work
    work=$(mktemp -d "$TEST_ROOT/ntc227-update.XXXXXX") || return 1
    (
        source "$ROOT_DIR/trafficcop-lite.sh" || exit 1
        WORK_DIR="$work/install"
        ntc227_busybox_flock
        update_scripts_locked() { : > "$work/updated"; }
        ! update_scripts
    ) > "$work/output" 2>&1 || return 1
    grep -Fq 'apk add flock' "$work/output" && [ ! -e "$work/updated" ]
}

run_test 'flock without -w counts as a missing dependency in all four scripts' test_ntc227_flock_without_wait_is_missing_dependency
run_test 'Alpine installs the flock package' test_ntc227_alpine_flock_package
run_test 'configuration installs a usable flock before locking' test_ntc227_config_installs_flock_before_locking
run_test 'an unusable flock is not reported as another NTC operation' test_ntc227_unusable_flock_is_not_reported_as_busy
run_test 'a busy lock keeps its own message' test_ntc227_busy_lock_keeps_its_message
run_test 'update explains an unusable flock' test_ntc227_update_explains_unusable_flock
