#!/usr/bin/env bash
# Only inspect the host lock. Regression cases must use private lock files.

snapshot_default_crontab_lock() {
    local path=/run/lock/traffic-tools-crontab.lock
    if [ -e "$path" ] || [ -L "$path" ]; then
        stat -c '%d:%i:%s:%y:%z' -- "$path"
    else
        printf 'absent\n'
    fi
}
