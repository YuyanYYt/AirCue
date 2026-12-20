#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dest="$PWD/.build/fixtures/遮挡练习.app"
mkdir -p "$dest/Contents/MacOS"
swiftc -parse-as-library -swift-version 5 -module-cache-path .build/modules Tests/OcclusionHost.swift -o "$dest/Contents/MacOS/OcclusionHost"
cat > "$dest/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>遮挡练习</string>
<key>CFBundleDisplayName</key><string>遮挡练习</string>
<key>CFBundleIdentifier</key><string>local.cptdive.fixture.cover</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>OcclusionHost</string>
</dict></plist>
EOF
codesign --force --sign - "$dest"
codesign --verify --strict "$dest"
