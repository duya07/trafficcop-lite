# 光有 flock 命令不够：busybox 自带的不支持 -w。用共享锁试一次，不会与任何 NTC 锁冲突。
flock_supports_wait() {
    command -v flock >/dev/null 2>&1 && flock -s -w 1 0 </dev/null >/dev/null 2>&1
}

# 加锁失败时用：flock 本身不能用就直说，否则显示 $1（锁被占用等原因）。
flock_error() {
    if flock_supports_wait; then
        ui_err "$1"
    else
        ui_err "系统里没有可用的 flock（自带的精简版不支持 -w），NTC 无法加锁。请先安装完整版，Alpine 运行：apk add flock"
    fi
}
