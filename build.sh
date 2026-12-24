#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
source Scripts/env.sh
if ! command -v cargo >/dev/null; then
    echo "请先安装 Rust，或执行 python3 Scripts/bootstrap-rust.py 安装到项目 .build。" >&2
    exit 1
fi
bash Scripts/bootstrap-webrtc.sh
WEBRTC_SRC="$ROOT/.build/frameworks/LiveKitWebRTC.framework"
ARCH="$(uname -m)"

ISOLATED=0
if [ "${1:-}" = "--isolated" ]; then
    ISOLATED=1
    shift
fi
if [ "$#" -ne 0 ]; then
    echo "用法: ./build.sh [--isolated]" >&2
    exit 1
fi

DESTINATION="${APP_DIR:-$ROOT/dist}"
RELEASE="$(mktemp -d "$ROOT/.build/release.XXXXXXXX")"
CANDIDATE="$RELEASE/AirCue.app"
CONTENTS="$CANDIDATE/Contents"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources" "$CONTENTS/Frameworks"

RUSTFLAGS="--remap-path-prefix=$ROOT=/src" cargo build --manifest-path Core/Cargo.toml --release --locked
cp Resources/AppIcon.icns "$CONTENTS/Resources/AppIcon.icns"
cp Resources/AirCue.svg "$CONTENTS/Resources/AirCue.svg"
cp Resources/AirCueMenuBar.svg "$CONTENTS/Resources/AirCueMenuBar.svg"
cp Resources/Info.plist "$CONTENTS/Info.plist"
SWIFT_FLAGS=()
SIGN_FLAGS=(--destination "$DESTINATION")
if [ "$ISOLATED" -eq 1 ]; then
    plutil -replace CFBundleIdentifier -string com.aircue.mac.dev "$CONTENTS/Info.plist"
    plutil -replace CFBundleName -string "AirCue Dev" "$CONTENTS/Info.plist"
    plutil -replace CFBundleDisplayName -string "AirCue Dev" "$CONTENTS/Info.plist"
    SWIFT_FLAGS=(-DAIRCUE_ISOLATED)
    SIGN_FLAGS=(--isolated)
fi
plutil -lint "$CONTENTS/Info.plist"

# Bundle LiveKitWebRTC.framework preserving versioned symlinks, stripping headers/stale sigs, thinning to host arch
FW_DST="$CONTENTS/Frameworks/LiveKitWebRTC.framework"
/usr/bin/ditto "$WEBRTC_SRC" "$FW_DST"
rm -rf "$FW_DST/_CodeSignature" "$FW_DST/Headers" "$FW_DST/PrivateHeaders" "$FW_DST/Modules" \
       "$FW_DST/Versions/A/_CodeSignature" "$FW_DST/Versions/A/Headers" "$FW_DST/Versions/A/PrivateHeaders" "$FW_DST/Versions/A/Modules"
FW_BIN="$FW_DST/Versions/A/LiveKitWebRTC"
if [ ! -f "$FW_BIN" ]; then FW_BIN="$FW_DST/LiveKitWebRTC"; fi
if /usr/bin/lipo -archs "$FW_BIN" | grep -qw "$ARCH" && [ "$(/usr/bin/lipo -archs "$FW_BIN" | wc -w)" -gt 1 ]; then
    /usr/bin/lipo -thin "$ARCH" "$FW_BIN" -output "$FW_BIN.thin"
    mv "$FW_BIN.thin" "$FW_BIN"
    chmod 0755 "$FW_BIN"
fi

swiftc -swift-version 5 -target "${ARCH}-apple-macosx14.0" -whole-module-optimization -O ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} \
  -module-cache-path .build/modules -module-name AirCue -parse-as-library -import-objc-header Core/CptCore.h \
  -F "$ROOT/.build/frameworks" -framework LiveKitWebRTC \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  Sources/*.swift -L "$CARGO_TARGET_DIR/release" -lcptdive_core -lsqlite3 -lz -o "$CONTENTS/MacOS/AirCue"
python3 Scripts/sign-local.py build "$CANDIDATE" "${SIGN_FLAGS[@]}"
