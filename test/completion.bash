#!/usr/bin/env bash
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/completion/nog.bash"

complete_for() {
    COMP_WORDS=( "$@" )
    COMP_CWORD=$((${#COMP_WORDS[@]} - 1))
    COMPREPLY=()
    _nog_complete
    printf '%s\n' "${COMPREPLY[@]}"
}

contains() {
    local needle=$1
    shift
    printf '%s\n' "$@" | grep -Fxq -- "$needle"
}

mapfile -t result < <(complete_for nog '')
contains import "${result[@]}"
contains sync "${result[@]}"
contains config "${result[@]}"
contains status "${result[@]}"

mapfile -t result < <(complete_for nog import '')
contains git "${result[@]}"

mapfile -t result < <(complete_for nog sync '')
contains git "${result[@]}"
mapfile -t result < <(complete_for nog sync git . '')
for option in --base --dry-run -n --output -o; do
    contains "$option" "${result[@]}"
done

mapfile -t result < <(complete_for nog export git . '')
contains --separate "${result[@]}"
contains --with-recovery "${result[@]}"
contains -s "${result[@]}"
contains --depth "${result[@]}"
contains -D "${result[@]}"
contains --all "${result[@]}"
contains -a "${result[@]}"
contains --root "${result[@]}"
contains -R "${result[@]}"
contains --dry-run "${result[@]}"
contains -n "${result[@]}"
contains --output "${result[@]}"
contains -o "${result[@]}"

mapfile -t result < <(complete_for nog status '')
contains --details "${result[@]}"
contains -d "${result[@]}"
contains --porcelain "${result[@]}"
contains -P "${result[@]}"

mapfile -t result < <(complete_for nog -p . '')
contains init "${result[@]}"
contains export "${result[@]}"
mapfile -t result < <(complete_for nog -p . export '')
contains git "${result[@]}"
mapfile -t result < <(complete_for nog -p . export git . '')
contains --separate "${result[@]}"
contains --root "${result[@]}"
contains --depth "${result[@]}"

mapfile -t result < <(complete_for nog config set '')
contains policy "${result[@]}"
contains pins "${result[@]}"
mapfile -t result < <(complete_for nog config set pins '')
contains inherit "${result[@]}"
for command in extract detach attach; do
    mapfile -t result < <(complete_for nog -p . "$command" . '')
    contains --pins "${result[@]}"
    mapfile -t result < <(complete_for nog "$command" --pins '')
    for mode in auto preserve inherit; do
        contains "$mode" "${result[@]}"
    done
done

echo 'Bash completion tests passed.'
