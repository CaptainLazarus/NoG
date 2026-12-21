#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

if ! command -v pacman >/dev/null; then
  echo "This installer supports Omarchy and Arch Linux. With Stack installed, run stack install --test." >&2
  exit 1
fi

# Keep an existing Stack installation, including one managed by GHCup.
packages=(gcc binutils make gmp libffi ncurses zlib perl tar xz gzip bzip2 curl git python)
command -v stack >/dev/null || packages+=(stack)
if command -v omarchy >/dev/null; then
  omarchy pkg add "${packages[@]}"
elif ! pacman -Q "${packages[@]}" >/dev/null 2>&1; then
  sudo pacman -S --needed "${packages[@]}"
fi

bin_dir=${NOG_BIN_DIR:-"$HOME/.local/bin"}
mkdir -p -- "$bin_dir"
stack --install-ghc --local-bin-path "$bin_dir" install --test
"$bin_dir/nog" --version
echo "Installed $bin_dir/nog"
if [[ :$PATH: != *:"$bin_dir":* ]]; then
  printf 'To use nog in this shell, run: export PATH=%q:$PATH\n' "$bin_dir"
fi
