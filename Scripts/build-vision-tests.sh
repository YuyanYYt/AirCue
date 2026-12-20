#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/env.sh
bash Scripts/bootstrap-webrtc.sh
sources=()
for file in Sources/*.swift; do
    if [ "$file" != Sources/Application.swift ]; then sources+=("$file"); fi
done
for test in SceneBench LivePractice; do
    extra=()
    if [ "$test" = SceneBench ]; then extra+=(Tests/VisionScenes.swift); fi
    swiftc -swift-version 5 -module-cache-path .build/modules -parse-as-library -import-objc-header Core/CptCore.h \
      -F "$ROOT/.build/frameworks" -framework LiveKitWebRTC \
      -Xlinker -rpath -Xlinker "$ROOT/.build/frameworks" \
      -target "$(uname -m)-apple-macosx14.0" "${sources[@]}" ${extra[@]+"${extra[@]}"} "Tests/$test.swift" \
      -L "$CARGO_TARGET_DIR/release" -lcptdive_core -lsqlite3 -lz -o ".build/$test"
    echo "built $test"
done
