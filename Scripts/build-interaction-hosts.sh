#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/env.sh
out="$ROOT/.build/fixtures"
mkdir -p "$out"
swiftc -parse-as-library -swift-version 5 -module-cache-path .build/modules Tests/InteractionHost.swift -o "$out/InteractionHost"
for n in native motion menu ; do
    case "$n" in
        native) title="控件练习" ;;
        motion) title="动态练习" ;;
        menu) title="菜单练习" ;;
    esac
    root="$out/$title.app"
    mkdir -p "$root/Contents/MacOS"
    cp "$out/InteractionHost" "$root/Contents/MacOS/InteractionHost"
    cat > "$root/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$title</string>
<key>CFBundleDisplayName</key><string>$title</string>
<key>CFBundleIdentifier</key><string>local.cptdive.fixture.$n</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>InteractionHost</string>
</dict></plist>
EOF
    codesign --force --sign - "$root"
    codesign --verify --strict "$root"
done
