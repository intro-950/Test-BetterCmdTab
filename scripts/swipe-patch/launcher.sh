#!/bin/bash
set -euo pipefail

readonly bundle_id=pro.bettercmdtab.BetterCmdTab

fail() { printf '%s\n' "$*" >&2; exit 1; }

select_target() {
    local status=0
    if [[ $# -eq 0 ]]; then
        picker=yes
        target=$(/usr/bin/osascript -e 'set targetApp to choose file of type {"com.apple.application-bundle"} with prompt "Выберите установленный BetterCmdTab.app." default location (path to applications folder)' -e 'return POSIX path of targetApp' 2>&1) ||
            status=$?
        if [[ $status != 0 ]]; then
            [[ "$target" == *'(-128)'* ]] && exit 0
            fail "$target"
        fi
    elif [[ $# -eq 1 ]]; then
        target=$1
    else
        fail "Укажите один путь к BetterCmdTab.app."
    fi
    target=${target%/}
    [[ ${target##*/} == BetterCmdTab.app && -d $target && ! -L $target ]] ||
        fail "Выберите BetterCmdTab.app."
    local parent
    parent=$(cd -P -- "$(dirname -- "$target")" && pwd -P)
    target="$parent/BetterCmdTab.app"
    lock="$parent/.BetterCmdTab-Swipe.lock"
    /bin/mkdir -m 700 -- "$lock" 2>/dev/null || fail "Этот BetterCmdTab.app уже обрабатывается."
    trap '/bin/rmdir -- "$lock"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

wait_until_closed() {
    local processes
    processes=$(/bin/ps -ax -o comm=) || fail "Не удалось проверить запуск BetterCmdTab."
    while /usr/bin/grep -Fxq "$target/Contents/MacOS/BetterCmdTab" <<< "$processes"; do
        printf 'Завершите BetterCmdTab через меню ⌘ в строке меню и нажмите Return.\n'
        read -r || fail "Сначала завершите BetterCmdTab."
        processes=$(/bin/ps -ax -o comm=) || fail "Не удалось проверить запуск BetterCmdTab."
    done
}
