#!/usr/bin/env bash
set -euo pipefail

# Cross-compile AirCue's shared Rust core (Core/) for Windows via cargo-xwin.
# Usage:
#   ./windows/scripts/build-core-windows.sh [--check] [--debug|--release] [--crt-static] [--target <triple>]
#
# Environment variables (all optional if tools are already on PATH):
#   RUSTUP_HOME       Rustup home directory
#   CARGO_HOME        Cargo home directory
#   XWIN_CACHE_DIR    cargo-xwin cached Windows SDK/CRT directory
#   AIRCUE_TARGET     Rust target triple (default: x86_64-pc-windows-msvc)
#   AIRCUE_PROFILE    "release" or "debug" (default: release)
#   AIRCUE_CRT_STATIC Set to "1" to opt into static CRT (+crt-static); default "0" uses /MD
#   AIRCUE_OUT_DIR    Output directory for copied native artifacts
#   AIRCUE_CHECK_ONLY Set to "1" to run `cargo xwin check` instead of build

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
CORE_DIR="${REPO_ROOT}/Core"

TARGET="${AIRCUE_TARGET:-x86_64-pc-windows-msvc}"
PROFILE="${AIRCUE_PROFILE:-release}"
CRT_STATIC="${AIRCUE_CRT_STATIC:-0}"
CHECK_ONLY="${AIRCUE_CHECK_ONLY:-0}"
OUT_DIR="${AIRCUE_OUT_DIR:-${REPO_ROOT}/windows/artifacts/native/${TARGET}}"

usage() {
  sed -n '4,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check)
      CHECK_ONLY=1
      shift
      ;;
    --debug)
      PROFILE="debug"
      shift
      ;;
    --release)
      PROFILE="release"
      shift
      ;;
    --crt-static)
      CRT_STATIC=1
      shift
      ;;
    --target)
      if [[ $# -lt 2 ]]; then
        echo "error: --target requires a value" >&2
        exit 2
      fi
      TARGET="$2"
      OUT_DIR="${AIRCUE_OUT_DIR:-${REPO_ROOT}/windows/artifacts/native/${TARGET}}"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -n "${CARGO_HOME:-}" && -d "${CARGO_HOME}/bin" ]]; then
  export PATH="${CARGO_HOME}/bin:${PATH}"
fi
if [[ -n "${XWIN_CACHE_DIR:-}" ]]; then
  XWIN_TOOL_DIR="$(dirname "${XWIN_CACHE_DIR}")"
  if [[ -d "${XWIN_TOOL_DIR}" ]]; then
    export PATH="${XWIN_TOOL_DIR}:${PATH}"
  fi
fi

if [[ ! -f "${CORE_DIR}/Cargo.toml" ]]; then
  echo "error: missing ${CORE_DIR}/Cargo.toml" >&2
  exit 1
fi

if ! command -v cargo >/dev/null 2>&1; then
  echo "error: cargo not found on PATH. Export RUSTUP_HOME, CARGO_HOME, and add \$CARGO_HOME/bin to PATH." >&2
  exit 1
fi

if ! command -v cargo-xwin >/dev/null 2>&1; then
  echo "error: cargo-xwin not found on PATH. Export XWIN_CACHE_DIR and add the cargo-xwin directory to PATH." >&2
  exit 1
fi

if [[ "${CRT_STATIC}" == "1" ]]; then
  export RUSTFLAGS="${RUSTFLAGS:+${RUSTFLAGS} }-C target-feature=+crt-static"
  echo "[build-core-windows] CRT mode: static (+crt-static)"
else
  echo "[build-core-windows] CRT mode: dynamic (/MD, default)"
fi

if [[ -n "${XWIN_CACHE_DIR:-}" ]]; then
  echo "[build-core-windows] XWIN_CACHE_DIR=${XWIN_CACHE_DIR}"
fi
echo "[build-core-windows] target=${TARGET} profile=${PROFILE} check_only=${CHECK_ONLY}"

CARGO_ARGS=(--manifest-path "${CORE_DIR}/Cargo.toml" --target "${TARGET}" --locked)
if [[ "${PROFILE}" == "release" ]]; then
  CARGO_ARGS+=(--release)
fi

if [[ "${CHECK_ONLY}" == "1" ]]; then
  cargo xwin check "${CARGO_ARGS[@]}"
  echo "[build-core-windows] check succeeded"
  exit 0
fi

cargo xwin build "${CARGO_ARGS[@]}"

TARGET_OUT_DIR="${CORE_DIR}/target/${TARGET}/${PROFILE}"
DLL_PATH="${TARGET_OUT_DIR}/cptdive_core.dll"

if [[ ! -f "${DLL_PATH}" ]]; then
  echo "error: build completed but ${DLL_PATH} was not emitted." >&2
  echo "hint: ensure Core/Cargo.toml [lib] crate-type includes \"cdylib\"." >&2
  exit 1
fi

mkdir -p "${OUT_DIR}"
cp -f "${DLL_PATH}" "${OUT_DIR}/cptdive_core.dll"

for extra in cptdive_core.dll.lib cptdive_core.pdb cptdive_core.lib; do
  if [[ -f "${TARGET_OUT_DIR}/${extra}" ]]; then
    cp -f "${TARGET_OUT_DIR}/${extra}" "${OUT_DIR}/${extra}"
  fi
done

if command -v shasum >/dev/null 2>&1; then
  shasum -a 256 "${OUT_DIR}/cptdive_core.dll" > "${OUT_DIR}/cptdive_core.dll.sha256"
elif command -v sha256sum >/dev/null 2>&1; then
  sha256sum "${OUT_DIR}/cptdive_core.dll" > "${OUT_DIR}/cptdive_core.dll.sha256"
fi

echo "[build-core-windows] staged artifacts in ${OUT_DIR}:"
ls -lh "${OUT_DIR}"
