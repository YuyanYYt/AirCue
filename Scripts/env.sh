# shellcheck shell=bash
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
if [ -d "$ROOT/.build/rust/bin" ]; then
    export PATH="$ROOT/.build/rust/bin:$PATH"
elif [ -d "$ROOT/../CptDive/.build/rust/bin" ]; then
    export PATH="$ROOT/../CptDive/.build/rust/bin:$PATH"
fi
export CARGO_HOME="$ROOT/.build/cargo-home"
export CARGO_TARGET_DIR="$ROOT/.build/cargo-target"
export MACOSX_DEPLOYMENT_TARGET=14.0
mkdir -p "$ROOT/.build/modules"
