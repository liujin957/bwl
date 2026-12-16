#!/bin/sh
# 构建 aarch64-unknown-linux-musl 静态 bwl-rs，并复制到 module/bin/bwl-rs
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export HOME="${HOME:-/root}"
export CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}"
TOOLCHAIN_BIN="$HOME/.rustup/toolchains/stable-aarch64-unknown-linux-gnu/lib/rustlib/aarch64-unknown-linux-gnu/bin/rust-lld"
export PATH="${CARGO_HOME}/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
if [ ! -x "$TOOLCHAIN_BIN" ]; then
  TOOLCHAIN_BIN="$(find "$HOME/.rustup" -name rust-lld 2>/dev/null | head -n 1)"
fi
export RUSTFLAGS="${RUSTFLAGS:--C linker=$TOOLCHAIN_BIN}"
cd "$ROOT/rust"
cargo build --release --target aarch64-unknown-linux-musl
mkdir -p "$ROOT/module/bin"
cp "target/aarch64-unknown-linux-musl/release/bwl-rs" "$ROOT/module/bin/bwl-rs"
chmod 755 "$ROOT/module/bin/bwl-rs"
printf 'built %s (%s bytes)\n' "$ROOT/module/bin/bwl-rs" "$(wc -c <"$ROOT/module/bin/bwl-rs" | tr -d ' ')"
