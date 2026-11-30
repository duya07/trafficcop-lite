#!/usr/bin/env bash
# 真实公共 UI 与仪表盘；仅替换 crontab/date/hostname/clear 外部命令。
# shellcheck disable=SC2034,SC2317,SC2329

ntc21_ui_fixture() {
    local work="$1" state="${2:-normal}"
    # shellcheck source=/dev/null
    source "$ROOT_DIR/trafficcop-lite.sh"
    WORK_DIR="$work"
    ENFORCEMENT_STATE_FILE="$work/enforcement"
    LOG_FILE="$work/log"
    export TRAFFICCOP_ROOT_CRONTAB_LOCK_FILE="$work/cron.lock"
    UI_NOW=$(command date -u -d '2026-11-30 12:00:00' +%s) || return 1
    export TZ=UTC
    printf '%s\n' MAIN_INTERFACE=fixture0 TRAFFIC_MODE=total TRAFFIC_PERIOD=monthly \
        PERIOD_START_DAY=1 TRAFFIC_UNIT=decimal TRAFFIC_LIMIT=500 TRAFFIC_TOLERANCE=1 \
        LIMIT_MODE=tc LIMIT_SPEED=50 TC_BOOT_GRACE_MINUTES=10 > "$work/traffic_monitor_config.txt"
    printf '%s\n' "STATUS=$state" PERIOD_START=2026-11-01 PERIOD_END=2026-11-30 \
        USAGE=61.25 TRAFFIC_LIMIT=500 LIMIT_THRESHOLD=499 UNIT=GB "UPDATED_EPOCH=$UI_NOW" > "$work/current_traffic_state"
    printf '%s\n' HEALTH=ok REASON= "UPDATED_EPOCH=$UI_NOW" > "$work/monitor_health"
    printf '* * * * * %s/trafficcop-lite-monitor.sh --run >/dev/null 2>&1 # TrafficCop-Lite Monitor\n' "$work" > "$work/crontab"
    case "$state" in
        grace) printf '%s\n' MODE=grace "UNTIL_EPOCH=$((UI_NOW + 600))" REASON=manual > "$ENFORCEMENT_STATE_FILE" ;;
        error) printf '%s\n' HEALTH=error 'REASON=合成的长详情：数据库读取失败，请核对配置中的接口和日数据保留范围，再到状态详情查看最近检查结果。' "UPDATED_EPOCH=$UI_NOW" > "$work/monitor_health" ;;
    esac
    crontab() {
        [ "${1:-}" = -l ] || return 1
        command cat "$work/crontab"
    }
    hostname() {
        printf '%s\n' 'fixture-long-hostname-for-width-check.example.invalid'
    }
    date() {
        if [ "${1:-}" = +%s ]; then printf '%s\n' "$UI_NOW"; else command date "$@"; fi
    }
}

test_ntc21_ui_level_symbols_and_dashboard() {
    local work expected level state out
    work=$(mktemp -d "$TEST_ROOT/ntc21-ui-symbol.XXXXXX") || return 1
    ntc21_ui_fixture "$work" || return 1
    for level in ok warn err idle; do
        case "$level" in ok) expected='●' ;; warn) expected='▲' ;; err) expected='■' ;; idle) expected='○' ;; esac
        [ "$(ui_level_symbol "$level")" = "$expected" ] || return 1
    done
    for state in normal limited grace error; do
        ntc21_ui_fixture "$work" "$state" || return 1
        case "$state" in normal) expected='● 监控中' ;; limited) expected='■ 已限速' ;; grace) expected='▲ 宽限中' ;; error) expected='■ 异常' ;; esac
        out=$(COLUMNS=60 NO_COLOR=1 show_dashboard) || return 1
        grep -Fq "$expected" <<< "$out" || return 1
    done
}

test_ntc21_ui_groups_use_bold_headings() {
    local out
    # shellcheck source=/dev/null
    source "$ROOT_DIR/src/common/ui.sh"
    BOLD='<bold>'; DIM='<dim>'; NC='</>'; CYAN=''
    out=$(COLUMNS=80 ui_menu_groups 流量监控 系统维护 1 流量监控配置与执行限制 检查依赖安装和更新维护)
    grep -Fq '<bold>流量监控' <<< "$out" || return 1
    ! grep -Fq '<dim>流量监控' <<< "$out"
}

test_ntc21_ui_single_column_has_group_gap() {
    local out
    # shellcheck source=/dev/null
    source "$ROOT_DIR/src/common/ui.sh"
    BOLD=''; DIM=''; NC=''; CYAN=''
    out=$(COLUMNS=40 ui_menu_groups 流量监控 系统维护 1 流量监控配置与执行限制 检查依赖安装和更新维护)
    [[ "$out" == *$'执行限制\n\n   系统维护'* ]] && [[ "$out" != *$'执行限制\n\n\n   系统维护'* ]]
}

test_ntc21_ui_no_color_empty_value_keeps_terminal_style() {
    local work cmd value
    work=$(mktemp -d "$TEST_ROOT/ntc21-ui-color.XXXXXX") || return 1
    cat > "$work/render.sh" <<'SCRIPT'
#!/usr/bin/env bash
source "$1"
clear() {
    printf 'CLEARED\n'
}
menu_clear
printf '%bMARK%b\n' "$BOLD" "$NC"
SCRIPT
    for value in '' 1; do
        printf -v cmd 'env TERM=xterm NO_COLOR=%q bash %q %q' "$value" "$work/render.sh" "$ROOT_DIR/src/common/ui.sh"
        script -qec "$cmd" /dev/null < /dev/null > "$work/pty-${value:-empty}" 2>&1 || return 1
    done
    grep -Fq $'\033[' "$work/pty-empty" && grep -Fq CLEARED "$work/pty-empty" || return 1
    ! grep -Fq $'\033[' "$work/pty-1" && ! grep -Fq CLEARED "$work/pty-1" || return 1
    printf -v cmd 'env TERM=dumb NO_COLOR= bash %q %q' "$work/render.sh" "$ROOT_DIR/src/common/ui.sh"
    script -qec "$cmd" /dev/null < /dev/null > "$work/dumb" 2>&1 || return 1
    ! grep -Fq $'\033[' "$work/dumb" && ! grep -Fq CLEARED "$work/dumb" || return 1
    TERM=xterm NO_COLOR='' bash "$work/render.sh" "$ROOT_DIR/src/common/ui.sh" > "$work/redirected" || return 1
    ! grep -Fq $'\033[' "$work/redirected"
}

test_ntc21_ui_days_left_spacing() {
    local work out
    work=$(mktemp -d "$TEST_ROOT/ntc21-ui-days.XXXXXX") || return 1
    ntc21_ui_fixture "$work" || return 1
    out=$(COLUMNS=80 show_dashboard) || return 1
    grep -Fq '还剩不到 1 天' <<< "$out" || return 1
    ! grep -Fq '还剩 不到' <<< "$out" || return 1
    UI_NOW=$(command date -u -d '2026-11-18 00:00:00' +%s) || return 1
    printf '%s\n' HEALTH=ok REASON= "UPDATED_EPOCH=$UI_NOW" > "$work/monitor_health"
    out=$(COLUMNS=80 show_dashboard) || return 1
    grep -Fq '还剩 13 天' <<< "$out"
}

test_ntc21_ui_widths_and_hanging_details() {
    local work state cols out line prefix='            '
    work=$(mktemp -d "$TEST_ROOT/ntc21-ui-width.XXXXXX") || return 1
    for state in normal limited grace error; do
        ntc21_ui_fixture "$work" "$state" || return 1
        for cols in 100 80 60 40; do
            out="$work/$state-$cols"
            COLUMNS=$cols NO_COLOR=1 show_main_menu > "$out" || return 1
            if ! python3 - "$out" "$cols" <<'PY'
import pathlib,re,sys,unicodedata
limit=int(sys.argv[2])
for number,line in enumerate(pathlib.Path(sys.argv[1]).read_text().splitlines(),1):
    line=re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]','',line)
    width=sum(0 if unicodedata.combining(c) or 0x200b<=ord(c)<=0x200f or 0xfe00<=ord(c)<=0xfe0f else 2 if unicodedata.east_asian_width(c) in ('W','F') else 1 for c in line)
    if width>limit:
        raise SystemExit(f'{sys.argv[1]}:{number}: width {width} > {limit}: {line}')
PY
            then
                return 1
            fi
        done
    done
    # error 的长详情第二行必须与第一行详情的第 13 显示列对齐。
    line=$(command sed -n '5p' "$work/error-60")
    [[ "$line" = "$prefix"* ]]
}

test_ntc21_ui_dependency_menus_have_common_frame() {
    local work out tool bin
    work=$(mktemp -d "$TEST_ROOT/ntc21-ui-deps.XXXXXX") || return 1
    ntc21_ui_fixture "$work" || return 1
    DEPENDENCY_STATE_DIR="$work/ledger"
    dpkg-query() {
        printf 'installed\n'
    }
    out=$(COLUMNS=80 dependency_menu <<< '0') || return 1
    grep -Fq '依赖检测、安装与卸载' <<< "$out" || return 1
    ! grep -Fq '===' <<< "$out" || return 1
    [ "$(grep -c '─' <<< "$out")" -ge 2 ] || return 1
    bin="$work/bin"
    mkdir "$bin" || return 1
    printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/dnf"
    chmod 700 "$bin/dnf" || return 1
    for tool in awk sed tr stty; do
        ln -s "$(command -v "$tool")" "$bin/$tool" || return 1
    done
    out=$(COLUMNS=80 PATH="$bin" dependency_host_menu <<< '0') || return 1
    grep -Fq '依赖检测与安装' <<< "$out" || return 1
    ! grep -Fq '===' <<< "$out" || return 1
    [ "$(grep -c '─' <<< "$out")" -ge 2 ]
}

test_ntc21_ui_telegram_groups_have_bold_gap() {
    local out
    # shellcheck source=/dev/null
    source "$ROOT_DIR/src/common/ui.sh"
    # shellcheck source=/dev/null
    source "$ROOT_DIR/src/common/report.sh"
    load_function "$TELEGRAM_SCRIPT" telegram_menu_render || return 1
    BOLD='<bold>'; DIM='<dim>'; NC='</>'; CYAN=''
    BOT_TOKEN='synthetic-token'; CHAT_ID='synthetic-chat'; MACHINE_NAME=fixture
    DAILY_REPORT_TIME=12:00; REPORT_TIMEZONE=UTC; WARN_PERCENTS=off
    TG_DISABLED=false; TG_CRON_NOTE=''; TG_CRON_FIXED=false; TG_WARN_INVALID=''; TG_TRAFFIC_READY=true
    out=$(COLUMNS=80 telegram_menu_render true) || return 1
    grep -Fq '<bold>设置' <<< "$out" || return 1
    [[ "$out" == *$'阈值预警档位\n\n   <bold>操作'* ]] || return 1
    ! grep -Fq '<dim>操作' <<< "$out"
}

run_test '2.1 UI dependency menus use the common title and footer' test_ntc21_ui_dependency_menus_have_common_frame
run_test '2.1 UI Telegram group headings are bold with one gap' test_ntc21_ui_telegram_groups_have_bold_gap
run_test '2.1 UI health symbols follow level in helpers and actual dashboard' test_ntc21_ui_level_symbols_and_dashboard
run_test '2.1 UI group headings are bold without dim styling' test_ntc21_ui_groups_use_bold_headings
run_test '2.1 UI single column leaves exactly one group gap' test_ntc21_ui_single_column_has_group_gap
run_test '2.1 UI empty NO_COLOR preserves pty style and clear' test_ntc21_ui_no_color_empty_value_keeps_terminal_style
run_test '2.1 UI less-than-one-day wording has no extra space' test_ntc21_ui_days_left_spacing
run_test '2.1 UI stays inside 100/80/60/40 columns with hanging details' test_ntc21_ui_widths_and_hanging_details
