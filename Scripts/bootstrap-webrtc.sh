#!/bin/bash
# Pure macOS native shell bootstrap for LiveKitWebRTC.framework (zero Python).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.build"
CACHE="$BUILD/webrtc-cache"
FRAMEWORKS="$BUILD/frameworks"
TARGET="$FRAMEWORKS/LiveKitWebRTC.framework"
MARKER="$FRAMEWORKS/.livekit-webrtc-version"

VERSION="150.7871.10"
URL="https://github.com/livekit/webrtc-xcframework/releases/download/${VERSION}/LiveKitWebRTC.xcframework.zip"
ARCHIVE_SHA256="8a521ec9ce843b143310c92260077717d3ddb4df82c21f3d99da92c455b7dd60"
SLICE_PREFIX="LiveKitWebRTC.xcframework/macos-arm64_x86_64/LiveKitWebRTC.framework"

if [ -d "$TARGET" ] && [ -f "$MARKER" ] && [ "$(cat "$MARKER")" = "${VERSION}:${ARCHIVE_SHA256}" ]; then
    exit 0
fi

mkdir -p "$CACHE" "$FRAMEWORKS"
ARCHIVE="$CACHE/LiveKitWebRTC-${VERSION}.xcframework.zip"

verify_sha() {
    local got
    got="$(/usr/bin/shasum -a 256 "$1" | /usr/bin/awk '{print $1}')"
    [ "$got" = "$ARCHIVE_SHA256" ]
}

if [ ! -f "$ARCHIVE" ] || ! verify_sha "$ARCHIVE"; then
    PART="$CACHE/LiveKitWebRTC-${VERSION}.part"
    echo "Downloading LiveKitWebRTC.xcframework ${VERSION}..."
    /usr/bin/curl -fSL --retry 3 --connect-timeout 20 -C - -o "$PART" "$URL"
    if ! verify_sha "$PART"; then
        rm -f "$PART"
        echo "LiveKitWebRTC SHA-256 mismatch!" >&2
        exit 1
    fi
    mv "$PART" "$ARCHIVE"
fi

echo "Extracting macOS LiveKitWebRTC.framework slice..."
STAGE="$(mktemp -d "$CACHE/webrtc-extract.XXXXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
/usr/bin/unzip -q "$ARCHIVE" "${SLICE_PREFIX}/*" -d "$STAGE"
rm -rf "$TARGET"
/usr/bin/ditto "$STAGE/$SLICE_PREFIX" "$TARGET"
printf '%s:%s\n' "$VERSION" "$ARCHIVE_SHA256" > "$MARKER"
rm -f "$ARCHIVE"
echo "Ready: $TARGET"
