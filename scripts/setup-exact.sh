#!/usr/bin/env bash
# Puts this machine into the state the pinned Exact checkout needs:
#   * the pinned Bun, at ~/.bun-<pin>/bun (newer Bun is accepted);
#   * the expo/exact checkout pinned in exact-toolchain.json, at an exact commit;
#   * a Cargo config that reaches crates.io over plain HTTP through the local
#     mirror in scripts/crates-mirror.mjs (Windows shells whose schannel has no
#     credentials cannot talk to crates.io directly);
#   * rustup, if it is missing.
# Then runs `exact setup` when the platform is one Exact builds on.
#
# Usage (from a WSL 2 Ubuntu / Linux / macOS host):
#   scripts/setup-exact.sh            # install, then exact setup
#   scripts/setup-exact.sh --check    # only report what exact setup would do
#
# Bumping the pin: put the new full 40-character SHA in exact-toolchain.json
# (and raise bun / rust / androidNdk if the candidate's manifests raise their
# floor), then run --check and `scripts/parity-gates.sh`. Gate 0 fails when
# the pin and the checkout disagree, so a half-done bump cannot pass quietly.
# Commit exact-toolchain.json on its own, with the SHA in the message.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
check=false
[ "${1:-}" = "--check" ] && check=true

read_json() {
  node -e "const v=require('./exact-toolchain.json')['$1'];if(!v){console.error('$1 missing from exact-toolchain.json');process.exit(1)}process.stdout.write(v)"
}

sha="$(read_json commit)"
checkout="$(read_json checkout)"
bun_pin="$(read_json bun)"
bun_dir="$HOME/.bun-$bun_pin"
mirror_port="${EXACT_CRATES_MIRROR_PORT:-8781}"

# sort -V orders versions; the pin is a floor, so any newer Bun is accepted.
version_is_at_least() {
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]
}

install_bun() {
  local os arch zip bundle
  case "$(uname -s)" in
    Linux) os=linux ;;
    Darwin) os=darwin ;;
    *) echo "unsupported OS: $(uname -s) (Exact builds on Linux and macOS)" >&2; exit 1 ;;
  esac
  case "$(uname -m)" in
    x86_64 | amd64) arch=x64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) echo "unsupported machine: $(uname -m)" >&2; exit 1 ;;
  esac
  bundle="bun-$os-$arch"
  zip="$bundle.zip"
  echo "installing Bun $bun_pin into $bun_dir"
  mkdir -p "$bun_dir"
  curl -fsSL "https://github.com/oven-sh/bun/releases/download/bun-v$bun_pin/$zip" -o "$bun_dir/$zip"
  unzip -oq "$bun_dir/$zip" -d "$bun_dir"
  mv -f "$bun_dir/$bundle/bun" "$bun_dir/bun"
  rm -rf "$bun_dir/$zip" "$bun_dir/$bundle"
  chmod +x "$bun_dir/bun"
}

lower_rust_end() {
  sed -n '/^rust-version[[:space:]]*=/s/[^0-9.]//gp' "$@"
}

install_rust() {
  echo "installing rustup (https://rustup.rs)"
  curl -fsSL https://sh.rustup.rs -o "$root/.rustup-init.sh"
  sh "$root/.rustup-init.sh" -y --profile minimal --no-modify-path
  rm -f "$root/.rustup-init.sh"
  export PATH="$HOME/.cargo/bin:$PATH"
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
  if [ "$check" = true ]; then
    echo "rustup is missing; rerun without --check to install it" >&2
    exit 1
  fi
  install_rust
fi
rustup show active-toolchain

if [ ! -d "$checkout/.git" ]; then
  echo "cloning expo/exact into $checkout"
  mkdir -p "$(dirname "$checkout")"
  git clone https://github.com/expo/exact "$checkout"
fi
if ! git -C "$checkout" cat-file -e "$sha^{commit}" 2>/dev/null; then
  git -C "$checkout" fetch --depth 1 origin "$sha"
fi
git -C "$checkout" checkout --detach "$sha"
echo "expo/exact at $(git -C "$checkout" rev-parse HEAD)"

crate_floor="$(lower_rust_end "$checkout"/Cargo.toml)"
if [ -n "$crate_floor" ] && ! version_is_at_least "$(rustc --version | cut -d' ' -f2)" "$crate_floor"; then
  echo "rustc is older than $crate_floor, which the pinned checkout needs" >&2
  exit 1
fi

if [ -z "${CARGO_HOME:-}" ]; then
  CARGO_HOME="$HOME/.cargo"
fi
mkdir -p "$CARGO_HOME"
cargo_config="$CARGO_HOME/config.toml"
if ! grep -q "# exact crates mirror" "$cargo_config" 2>/dev/null; then
  cat >>"$cargo_config" <<EOF

# exact crates mirror
[source.crates-io]
replace-with = "local"

[source.local]
registry = "sparse+http://127.0.0.1:$mirror_port/index/"
EOF
fi

if [ "$check" = true ]; then
  (cd "$checkout" && BUN="$bun" "$bun" scripts/exact.mjs setup --check)
  exit $?
fi

# The mirror is this machine's route to crates.io; stop it when setup is done.
"$bun" "$root/scripts/crates-mirror.mjs" --port "$mirror_port" &
mirror_pid=$!
trap 'kill "$mirror_pid" 2>/dev/null || true' EXIT
for _ in $(seq 1 40); do
  if (exec 3<>"/dev/tcp/127.0.0.1/$mirror_port") 2>/dev/null; then
    exec 3>&-
    break
  fi
  sleep 0.25
done

cd "$checkout"
BUN="$bun" "$bun" scripts/exact.mjs setup
