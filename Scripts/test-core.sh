#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/env.sh
bash Scripts/bootstrap-webrtc.sh
if [[ "${1:-}" != "--model-config" && "${1:-}" != "--app-routing" && "${1:-}" != "--click-alignment" && "${1:-}" != "--live" && "${1:-}" != "--wave8" && "${1:-}" != "--filter" ]]; then
  cargo test --locked --offline --manifest-path Core/Cargo.toml
fi
cargo build --release --locked --offline --manifest-path Core/Cargo.toml
sources=()
for file in Sources/*.swift; do
  if [ "$file" != Sources/Application.swift ]; then sources+=("$file"); fi
done
swiftc -swift-version 5 -module-cache-path .build/modules -parse-as-library -import-objc-header Core/CptCore.h \
  -F "$ROOT/.build/frameworks" -framework LiveKitWebRTC \
  -Xlinker -rpath -Xlinker "$ROOT/.build/frameworks" \
  -target "$(uname -m)-apple-macosx14.0" "${sources[@]}" Tests/CoreTests.swift Tests/ActionFeedbackTests.swift Tests/SpeechCommandsTests.swift \
  Tests/SteeringTests.swift Tests/WebScopeTests.swift Tests/PageInputTests.swift Tests/SkydiveParityTests.swift Tests/AppRoutingTests.swift Tests/ClickAlignmentTests.swift Tests/Live*Tests.swift \
  -L "$CARGO_TARGET_DIR/release" -lcptdive_core -lsqlite3 -lz -o .build/CoreTests
.build/CoreTests "$@"
