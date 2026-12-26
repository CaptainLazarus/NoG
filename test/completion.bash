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

# Exercise completion against the executable built by stack test.
export PATH="$(stack path --local-install-root)/bin:$PATH"
temporary=$(mktemp -d)
trap 'rm -rf -- "$temporary"' EXIT
cd "$temporary"
[[ -z $(complete_for nog switch '') ]]
nog init Lab >/dev/null
cd Lab
nog init "A project" >/dev/null
nog init B >/dev/null
nog commit -m "initial projects" >/dev/null
nog -p "A project" switch 'topic with spaces' >/dev/null
nog -p "A project" switch '$(touch unexpected)' >/dev/null
nog -p "A project" switch 'feature/one' >/dev/null
nog -p B switch other >/dev/null
nog config set policy release "A project" 'feature/one'
mapfile -t result < <(complete_for nog -p 'A project' switch '')
contains 'topic with spaces' "${result[@]}"
contains '$(touch unexpected)' "${result[@]}"
contains 'feature/one' "${result[@]}"
[[ ! -e unexpected ]]
[[ $(complete_for nog -p B switch o) == other ]]
[[ -z $(complete_for nog -p B switch f) ]]
[[ $(complete_for nog switch re) == release ]]
[[ $(complete_for nog branch '') == release ]]
[[ $(complete_for nog config set policy m) == main ]]
[[ $(complete_for nog config unset policy '') == release ]]
[[ $(complete_for nog config get policy '') == release ]]
[[ $(complete_for nog config set policy release 'A project' f) == feature/one ]]
[[ -z $(complete_for nog -p missing switch '') ]]
[[ -z $(complete_for nog switch main '') ]]
nog checkout 1 >/dev/null
[[ -z $(complete_for nog switch det) ]]
# Completion never rebuilds the cache or attempts journal recovery.
printf 'cache' > .nog/manifest
[[ $(complete_for nog switch m) == main ]]
[[ $(cat .nog/manifest) == cache ]]
printf 'pending' > .nog/pending
[[ -z $(complete_for nog switch '') ]]
[[ $(cat .nog/pending) == pending ]]
echo 'Bash completion tests passed.'
