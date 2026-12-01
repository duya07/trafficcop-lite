# 只按 cron 的执行命令位置识别脚本，保留把脚本路径当参数或注释的外部任务。
# $1=keep（保留外部任务）或 owned（只取自有任务），其余参数为脚本绝对路径。
filter_crontab_scripts() {
    local mode="$1"
    shift
    case "$mode" in keep|owned) ;; *) return 2 ;; esac
    awk -v mode="$mode" '
        BEGIN {
            for (i = 1; i < ARGC; i++) {
                scripts[ARGV[i]] = 1
                delete ARGV[i]
            }
        }
        function unquote(value) {
            if (value ~ /^".*"$/) return substr(value, 2, length(value) - 2)
            return value
        }
        function owned(    pos, cmd) {
            if ($1 ~ /^#/) return 0
            if ($1 ~ /^@(reboot|yearly|annually|monthly|weekly|daily|midnight|hourly)$/) pos = 2
            else if (NF >= 6 && $1 ~ /^[0-9*]/) pos = 6
            else return 0
            cmd = unquote($pos)
            if (cmd == "bash" || cmd == "/bin/bash" || cmd == "/usr/bin/bash") cmd = unquote($(pos + 1))
            return cmd in scripts
        }
        { if ((mode == "owned") == owned()) print }
    ' "$@"
}

acquire_root_crontab_lock() {
    local shared_lock_file="${TRAFFIC_TOOLS_CRONTAB_LOCK_FILE:-/run/lock/traffic-tools-crontab.lock}"
    mkdir -p "$(dirname "$ROOT_CRONTAB_LOCK_FILE")" || return 1
    exec 7>"$ROOT_CRONTAB_LOCK_FILE" || return 1
    if ! flock -w 15 7; then
        exec 7>&-
        return 1
    fi
    # 顺序固定：自身锁先，共享锁最后；动态描述符不占用Telegram的fd8。
    NTC_ROOT_CRONTAB_SHARED_FD=''
    if ! mkdir -p "$(dirname "$shared_lock_file")" \
        || ! exec {NTC_ROOT_CRONTAB_SHARED_FD}>>"$shared_lock_file" \
        || ! flock -w 30 "$NTC_ROOT_CRONTAB_SHARED_FD"; then
        release_root_crontab_lock
        return 1
    fi
}

release_root_crontab_lock() {
    if [[ "${NTC_ROOT_CRONTAB_SHARED_FD:-}" =~ ^[0-9]+$ ]]; then
        flock -u "$NTC_ROOT_CRONTAB_SHARED_FD" 2>/dev/null || true
        exec {NTC_ROOT_CRONTAB_SHARED_FD}>&-
        unset NTC_ROOT_CRONTAB_SHARED_FD
    fi
    flock -u 7 2>/dev/null || true
    exec 7>&-
}
