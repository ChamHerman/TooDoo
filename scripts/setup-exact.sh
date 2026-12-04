#!/usr/bin/env bash
# Bootstraps the Exact toolchain pinned in exact-toolchain.json: the pinned
# Bun, the pinned expo/exact checkout, and everything `exact setup` provisions.
# Run from the repository root on the host the app is built on (WSL 2 Ubuntu,
# Linux, or macOS). Windows itself is not a supported build host.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

read_json() {
  node -e "const v=require('./exact-toolchain.json')['$1'];if(!v)process.exit(1);process.stdout.write(v)"
}

sha="$(read_json commit)"
checkout="$(read_json checkout)"
bun_pin="$(read_json bun)"
bun_dir="$HOME/.bun-$bun_pin"

version_is_at_least() {
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]
}

install_bun() {
  local arch zip
  case "$(uname -m)" in
    x86_64) arch=x64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) echo "unsupported machine: $(uname -m)" >&2; exit 1 ;;
  esac
  case "$(uname -s)" in
    Linux) zip="bun-linux-$arch.zip" ;;
    Darwin) zip="bun-darwin-$arch.zip" ;;
    *) echo "unsupported OS: $(uname -s)" >&2; exit 1 ;;
  esac
  mkdir -p "$bun_dir"
  echo "installing Bun $bun_pin into $bun_dir"
  curl -fsSL "https://github.com/oven-sh/bun/releases/download/bun-v$bun_pin/$zip" -o "$bun_dir/$zip"
  unzip -oq "$bun_dir/$zip" -d "$bun_dir"
  mv -f "$bun_dir/bun-${zip%.zip}/bun" "$bun_dir/bun"
  rm -rf "$bun_dir/$zip" "$bun_dir/bun-${zip%.zip}"
  chmod +x "$bun_dir/bun"
}

if [ -x "$bun_dir/bun" ] && version_is_at_least "$("$bun_dir/bun" --version)" "$bun_pin"; then
  bun="$bun_dir/bun"
elif command -v bun >/dev/null && version_is_at_least "$(bun --version)" "$bun_pin"; then
  bun="$(command -v bun)"
else
  install_bun
  bun="$bun_dir/bun"
fi
echo "bun $("$bun" --version) at $bun"

if ! command -v rustup >/dev/null; then
  echo "rustup is required: install it from https://rustup.rs and rerun" >&2
  exit 1
fi

if [ ! -d "$checkout/.git" ]; then
  echo "cloning expo/exact at $sha into $checkout"
  mkdir -p "$(dirname "$checkout")"
  git clone https://github.com/expo/exact "$checkout"
fi
git -C "$checkout" fetch --depth 1 origin "$sha"
git -C "$checkout" checkout --detach "$sha"

cd "$checkout"
BUN="$bun" "$bun" scripts/exact.mjs setup
