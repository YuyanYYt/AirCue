#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo ">>> 正在回退 AirCue 到稳定基线 v53806d6-stable (commit 53806d6)..."
pkill -x AirCue 2>/dev/null || true
sleep 0.4

git checkout -f v53806d6-stable -- Sources Core Resources Scripts build.sh Tests
git clean -fd Sources Tests

ZIP_BACKUP="dist/AirCue-20261221-53806d6-实测版.zip"
if [ -f "$ZIP_BACKUP" ]; then
    echo ">>> 发现已签名稳定版安装包备份 ($ZIP_BACKUP)，直接秒级还原 dist/AirCue.app..."
    rm -rf dist/AirCue.app
    ditto -x -k "$ZIP_BACKUP" dist/
    if [ ! -d "dist/AirCue.app" ]; then
        echo ">>> 压缩包结构含子目录，重新编译稳定版..."
        ./build.sh
    fi
else
    echo ">>> 正在从 v53806d6-stable 源码重新编译稳定版..."
    ./build.sh
fi

codesign --verify --strict --deep dist/AirCue.app
PREF_BAK="$HOME/Library/Application Support/AirCue/preferences.v53806d6.bak.json"
PREF_CUR="$HOME/Library/Application Support/AirCue/preferences.json"
if [ -f "$PREF_BAK" ]; then
    cp "$PREF_BAK" "$PREF_CUR"
    echo ">>> 已同步还原 v53806d6 稳定版模型与语音配置。"
fi
open dist/AirCue.app
echo ">>> 已成功回退并重新启动稳定版 AirCue (v53806d6-stable)！"
