#!/usr/bin/env bash
# F2：真实NTC cron写入口和模拟Dog协议写者双进程；只替换外部crontab。
# 两个用例各有隔离子shell，锁路径覆写有意不回写父进程。
# shellcheck disable=SC2016,SC2030,SC2031,SC2034,SC2317,SC2329

ntc21_shared_cron_wait_file() {
    local path="$1" n
    for ((n = 0; n < 500; n++)); do
        [ ! -e "$path" ] || return 0
        sleep 0.01
    done
    printf 'timed out waiting for %s\n' "$path" >&2
    return 1
}

ntc21_shared_cron_fixture() {
    local work="$1"
    mkdir -p "$work/bin" || return 1
    printf '@daily /fixture/base-job\n' > "$work/current"
    cat > "$work/bin/crontab" <<'CRONTAB'
#!/usr/bin/env bash
if [ "$*" = -l ]; then
    command cat "$FIXTURE_WORK/current" || exit 1
    if [ "$FIXTURE_ROLE" = ntc ]; then
        : > "$FIXTURE_WORK/ntc-read"
        for ((n = 0; n < 500; n++)); do
            [ ! -e "$FIXTURE_WORK/release-ntc" ] || exit 0
            sleep 0.01
        done
        exit 1
    fi
else
    cp "$1" "$FIXTURE_WORK/current"
fi
CRONTAB
    cat > "$work/ntc-writer.sh" <<'NTC'
#!/usr/bin/env bash
source "$1"
WORK_DIR="$2"
LOG_FILE="$WORK_DIR/ntc-log"
SCRIPT_PATH="$WORK_DIR/monitor.sh"
ROOT_CRONTAB_LOCK_FILE="$WORK_DIR/ntc-own.lock"
# 产品顶部会重置PATH：必须在source之后绑定，且函数只调用已知mock绝对路径。
export PATH="$WORK_DIR/bin:$PATH"
crontab() {
    "$WORK_DIR/bin/crontab" "$@"
}
[ "$(type -P crontab)" = "$WORK_DIR/bin/crontab" ] || exit 97
[ "$(command -v crontab)" = crontab ] || exit 97
setup_crontab
NTC
    cat > "$work/dog-writer.sh" <<'DOG'
#!/usr/bin/env bash
work="$1"
crontab() {
    "$work/bin/crontab" "$@"
}
[ "$(type -P crontab)" = "$work/bin/crontab" ] || exit 97
[ "$(command -v crontab)" = crontab ] || exit 97
exec 9>"$work/dog-own.lock"
flock -w 5 9 || exit 1
: > "$work/dog-attempt"
exec 8>"$TRAFFIC_TOOLS_CRONTAB_LOCK_FILE"
flock -w 5 8 || exit 1
current=$(crontab -l) || exit 1
printf '%s\n@reboot /fixture/dog-job\n' "$current" > "$work/dog-candidate" || exit 1
crontab "$work/dog-candidate" || exit 1
flock -u 8
flock -u 9
: > "$work/dog-done"
DOG
    chmod +x "$work/bin/crontab" || return 1
}

test_ntc21_shared_cron_two_writers_preserve_both_jobs() {
    (
        local work ntc_pid='' dog_pid='' child_pid='' ntc_status=0 dog_status=0 shared_was_free=false
        work=$(mktemp -d "$TEST_ROOT/ntc21-shared-cron.XXXXXX") || exit 1
        ntc21_shared_cron_fixture "$work" || exit 1
        export FIXTURE_WORK="$work" TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$work/shared.lock"
        export PATH="$work/bin:$PATH"
        trap 'for child_pid in "$ntc_pid" "$dog_pid"; do if [ -n "$child_pid" ]; then kill "$child_pid" 2>/dev/null || true; wait "$child_pid" 2>/dev/null || true; fi; done' EXIT
        FIXTURE_ROLE=ntc bash "$work/ntc-writer.sh" "$MONITOR_SCRIPT" "$work" > "$work/ntc-output" 2>&1 &
        ntc_pid=$!
        ntc21_shared_cron_wait_file "$work/ntc-read" || exit 1
        if flock -n "$TRAFFIC_TOOLS_CRONTAB_LOCK_FILE" true; then shared_was_free=true; fi
        FIXTURE_ROLE=dog bash "$work/dog-writer.sh" "$work" > "$work/dog-output" 2>&1 &
        dog_pid=$!
        ntc21_shared_cron_wait_file "$work/dog-attempt" || exit 1
        if $shared_was_free; then
            ntc21_shared_cron_wait_file "$work/dog-done" || exit 1
        else
            [ ! -e "$work/dog-done" ] || exit 1
        fi
        : > "$work/release-ntc"
        wait "$ntc_pid" || ntc_status=$?
        ntc_pid=''
        wait "$dog_pid" || dog_status=$?
        dog_pid=''
        [ "$ntc_status" -eq 0 ] && [ "$dog_status" -eq 0 ] || exit 1
        grep -Fxq '@daily /fixture/base-job' "$work/current" || exit 1
        grep -Fq "$work/monitor.sh --run" "$work/current" || exit 1
        if ! grep -Fxq '@reboot /fixture/dog-job' "$work/current"; then
            printf 'concurrent NTC write lost the Dog job\n' >&2
            exit 1
        fi
    )
}

test_ntc21_shared_cron_timeout_closes_both_locks() {
    (
        local work status=0
        work=$(mktemp -d "$TEST_ROOT/ntc21-shared-timeout.XXXXXX") || exit 1
        # shellcheck source=/dev/null
        source "$MONITOR_SCRIPT"
        WORK_DIR="$work"
        ROOT_CRONTAB_LOCK_FILE="$work/own.lock"
        LOG_FILE="$work/log"
        export TRAFFIC_TOOLS_CRONTAB_LOCK_FILE="$work/shared.lock" FIXTURE_WORK="$work"
        mkdir -p "$work/bin" || exit 1
        cat > "$work/bin/crontab" <<'CRONTAB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIXTURE_WORK/crontab-calls"
CRONTAB
        chmod +x "$work/bin/crontab" || exit 1
        export PATH="$work/bin:$PATH"
        crontab() {
            "$work/bin/crontab" "$@"
        }
        [ "$(type -P crontab)" = "$work/bin/crontab" ] || exit 97
        [ "$(command -v crontab)" = crontab ] || exit 97
        flock() {
            printf '%s\n' "$*" >> "$work/flock-calls"
            if [ "${1:-}" = -w ] && [ "${2:-}" = 30 ]; then return 1; fi
            command flock "$@"
        }
        setup_crontab > "$work/output" 2>&1 || status=$?
        [ "$status" -eq 1 ] || exit 1
        [ ! -e "$work/crontab-calls" ] || exit 1
        grep -Fq '无法取得 TrafficCop-Lite crontab 锁' "$work/output" || exit 1
        grep -q '^-w 30 ' "$work/flock-calls" || exit 1
        command flock -n "$ROOT_CRONTAB_LOCK_FILE" true || exit 1
        command flock -n "$TRAFFIC_TOOLS_CRONTAB_LOCK_FILE" true || exit 1
    )
}

run_test 'F2 NTC and Dog protocol writers keep both cron jobs' test_ntc21_shared_cron_two_writers_preserve_both_jobs
run_test 'F2 shared timeout reports failure before crontab and releases locks' test_ntc21_shared_cron_timeout_closes_both_locks
