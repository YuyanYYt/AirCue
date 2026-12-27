#!/usr/bin/env bash
set -euo pipefail

# AirCue Android verification script
# Runs: unit tests -> compileDebugKotlin -> lintDebug (optional) -> assembleDebug -> APK verification
# Never modifies any macOS files under Sources/, Core/, Tests/.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# 1. Resolve JDK 21 (prefer existing JAVA_HOME, fallback to local Temurin 21)
if [[ -z "${JAVA_HOME:-}" || ! -x "${JAVA_HOME}/bin/java" ]]; then
  if [[ -x "/Users/yuyan/.local/opt/temurin-21/Contents/Home/bin/java" ]]; then
    export JAVA_HOME="/Users/yuyan/.local/opt/temurin-21/Contents/Home"
  fi
fi
if [[ -z "${JAVA_HOME:-}" || ! -x "${JAVA_HOME}/bin/java" ]]; then
  echo "ERROR: JDK 21 not found. Set JAVA_HOME." >&2
  exit 1
fi
export PATH="${JAVA_HOME}/bin:${PATH}"

# 2. Resolve Android SDK (env may not pre-populate ANDROID_HOME)
if [[ -z "${ANDROID_HOME:-}" || ! -d "${ANDROID_HOME}" ]]; then
  if [[ -n "${ANDROID_SDK_ROOT:-}" && -d "${ANDROID_SDK_ROOT}" ]]; then
    export ANDROID_HOME="${ANDROID_SDK_ROOT}"
  elif [[ -d "${HOME}/Library/Android/sdk" ]]; then
    export ANDROID_HOME="${HOME}/Library/Android/sdk"
  else
    echo "ERROR: Android SDK not found. Set ANDROID_HOME." >&2
    exit 1
  fi
fi
export ANDROID_SDK_ROOT="${ANDROID_HOME}"

BUILD_TOOLS_DIR="${ANDROID_HOME}/build-tools/35.0.0"
if [[ ! -d "${BUILD_TOOLS_DIR}" ]]; then
  BUILD_TOOLS_DIR="$(find "${ANDROID_HOME}/build-tools" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1 || true)"
fi

# 3. Resolve Gradle (prefer working ./gradlew if wrapper jar exists, else local gradle-8.9)
GRADLE_CMD=()
if [[ -x "${SCRIPT_DIR}/gradlew" && -f "${SCRIPT_DIR}/gradle/wrapper/gradle-wrapper.jar" ]]; then
  GRADLE_CMD=("${SCRIPT_DIR}/gradlew")
elif [[ -x "/Users/yuyan/.local/opt/gradle-8.9/bin/gradle" ]]; then
  GRADLE_CMD=("/Users/yuyan/.local/opt/gradle-8.9/bin/gradle")
elif command -v gradle >/dev/null 2>&1; then
  GRADLE_CMD=("$(command -v gradle)")
else
  echo "ERROR: Neither gradlew (with wrapper jar) nor Gradle 8.9 found." >&2
  exit 1
fi

GRADLE_FLAGS=(--no-daemon --stacktrace)
if [[ "${VERIFY_OFFLINE:-0}" == "1" ]]; then
  GRADLE_FLAGS+=(--offline)
fi

echo "=== AirCue Android Verify ==="
echo "JAVA_HOME=${JAVA_HOME}"
JAVA_VER_OUT="$(java -version 2>&1)"
echo "${JAVA_VER_OUT%%$'\n'*}"
echo "ANDROID_HOME=${ANDROID_HOME}"
echo "GRADLE=${GRADLE_CMD[*]}"
echo "BUILD_TOOLS=${BUILD_TOOLS_DIR:-MISSING}"

cd "${SCRIPT_DIR}"

TASKS=(testDebugUnitTest compileDebugKotlin)
if [[ "${VERIFY_SKIP_LINT:-0}" != "1" ]]; then
  TASKS+=(lintDebug)
fi
TASKS+=(assembleDebug)

echo "=== Running Gradle tasks: ${TASKS[*]} ==="
"${GRADLE_CMD[@]}" "${GRADLE_FLAGS[@]}" "${TASKS[@]}"

APK_PATH="${SCRIPT_DIR}/app/build/outputs/apk/debug/app-debug.apk"
if [[ ! -f "${APK_PATH}" ]]; then
  echo "ERROR: Expected APK not found at ${APK_PATH}" >&2
  exit 1
fi

echo "=== APK Metadata & Integrity ==="
ls -lh "${APK_PATH}"
shasum -a 256 "${APK_PATH}"

if [[ -n "${BUILD_TOOLS_DIR}" && -x "${BUILD_TOOLS_DIR}/aapt2" ]]; then
  echo "--- aapt2 dump badging (summary) ---"
  AAPT2_OUT="$("${BUILD_TOOLS_DIR}/aapt2" dump badging "${APK_PATH}")"
  printf '%s\n' "${AAPT2_OUT}" | grep -E "^(package:|sdkVersion:|targetSdkVersion:|application-label:|uses-permission:)" || true
fi

if [[ -n "${BUILD_TOOLS_DIR}" && -x "${BUILD_TOOLS_DIR}/zipalign" ]]; then
  echo "--- zipalign check ---"
  "${BUILD_TOOLS_DIR}/zipalign" -c 4 "${APK_PATH}"
  echo "zipalign: OK"
fi

if [[ -n "${BUILD_TOOLS_DIR}" && -x "${BUILD_TOOLS_DIR}/apksigner" ]]; then
  echo "--- apksigner verify ---"
  APKSIGNER_OUT="$("${BUILD_TOOLS_DIR}/apksigner" verify --verbose --print-certs "${APK_PATH}")"
  printf '%s\n' "${APKSIGNER_OUT}" | awk 'NR<=20'
fi

echo "=== Git Status Check (repo root, read-only) ==="
git -C "${REPO_ROOT}" status -s

echo "=== VERIFY PASSED ==="
