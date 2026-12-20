#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/.build/fixtures/列表练习.app"
mkdir -p "$app/Contents/MacOS"
swiftc -parse-as-library -swift-version 5 -module-cache-path .build/modules-results-host \
    -target "$(uname -m)-apple-macosx14.0" Tests/ResultsHost.swift \
    -o "$app/Contents/MacOS/ResultsHost"
cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>列表练习</string>
<key>CFBundleDisplayName</key><string>列表练习</string>
<key>CFBundleIdentifier</key><string>local.cptdive.fixture.results</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>ResultsHost</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
EOF
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "$app"
