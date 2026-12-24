<p align="center">
  <img src="docs/assets/aircue-logo.png" width="128" height="128" alt="AirCue Logo" />
</p>

<h1 align="center">AirCue</h1>

<p align="center">
  <strong>Native macOS 14+ Menu-Bar Real-Time Voice + Vision Autonomous Desktop Agent</strong><br/>
  Swift 5 + AppKit + Rust Safety Kernel + WebRTC Full-Duplex Live · Fast/Slow Dual-Brain · Pluggable Open Model Layer
</p>

<p align="center">
  <a href="README.md">简体中文</a> | <strong>English</strong>
</p>

<p align="center">
  <a href="https://github.com/YuyanYYt/AirCue/releases/latest">
    <img src="https://img.shields.io/badge/Release-v0.3.0-007AFF?style=flat-square" alt="Release v0.3.0" />
  </a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-1D1D1F?style=flat-square&logo=apple" alt="macOS 14+ Apple Silicon" />
  <img src="https://img.shields.io/badge/Skydive%20Parity-~85%25-34C759?style=flat-square" alt="Skydive Parity ~85%" />
  <a href="#license">
    <img src="https://img.shields.io/badge/License-MIT%20OR%20Apache--2.0-blue?style=flat-square" alt="License: MIT OR Apache-2.0" />
  </a>
</p>

<p align="center">
  <a href="#install-with-an-ai-agent">AI-assisted install</a> ·
  <a href="#capability-milestone-85-skydive-parity">Capabilities (~85%)</a> ·
  <a href="#real-world-benchmarks">Benchmarks</a> ·
  <a href="#quick-install--permissions">Install</a> ·
  <a href="#model-configuration-guide">Configuration</a> ·
  <a href="#architecture--safety-boundaries">Architecture</a> ·
  <a href="#build--test-from-source">Build</a> ·
  <a href="#license">License</a>
</p>

---

## Install with an AI agent

On an **Apple silicon Mac running macOS 14 or later**, paste this request into an AI assistant that can operate your Mac. You can install the app before you have an API key. **Enter your API key in AirCue and keep it out of chat.**

```text
Please install AirCue on this Mac, set up speech and vision, and help me try it.
Read the project guide first.
https://raw.githubusercontent.com/YuyanYYt/AirCue/main/docs/INSTALL_AGENT.en.md
Check compatibility and existing installs. Preserve my profiles. Download and
verify the latest official release from YuyanYYt/AirCue if needed.
Ask which provider and spoken language I use. If I have no API access yet,
explain how to get it and what it may cost. Pick compatible models and fill in
the service URLs and model IDs. Let me approve permissions and enter keys locally.
Never ask me to share keys. Explain what will be sent and get my OK before testing.
Report installation, permissions, API connectivity and the voice-to-screen test separately.
```

[Read the agent guide](docs/INSTALL_AGENT.en.md) · [Download manually](https://github.com/YuyanYYt/AirCue/releases/latest) · [Configure models](#model-configuration-guide)

## Overview

**AirCue** (`com.aircue.mac`) is a minimalist, menu-bar-only (`LSUIElement` / `.accessory`) native macOS multimodal desktop assistant. Speak your goal or intent naturally, and AirCue observes your screen in real time, autonomously decides which app and actions to take, and executes clicks, typing, search, scrolling, multi-step plans, or read-only visual annotations—while remaining interruptible at any moment.

Unlike closed, vendor-locked desktop agents, AirCue provides a **fully pluggable model layer**: freely combine WebRTC full-duplex audio/video Live models, dedicated high-resolution vision models, or streaming ASR with any OpenAI-compatible HTTP vision model. All API keys are entered by the user and stored strictly locally—**neither this public repository nor public release installers contain any bundled API keys or credentials**.

---

## Capability Milestone: ~85% Skydive Parity

As of **`v0.3.0`**, AirCue has reached **~85% functional parity with Skydive** across real-time voice interaction, autonomous reasoning, parallel Fast/Slow Dual-Brain execution, and local safety enforcement—with **zero single-app hardcoding** (no hardcoded app coordinates or site-specific hacks; routing relies on verified macOS metadata and multimodal model reasoning).

| Capability Area | Status | Details |
| --- | :---: | --- |
| **WebRTC Full-Duplex Voice + On-Demand Live Vision** | Shipped | Automatic SDP negotiation, on-demand frame transmission (up to `1280px`), real-time clicking & post-click visual re-check |
| **Millisecond Barge-In, Live Steering & Global `Esc` Stop** | Shipped | New speech immediately freezes undispatched actions and releases held keys/buttons; supports mid-run text steering bar and global `Esc` kill switch |
| **Parallel Fast/Slow Dual-Brain + 3-Tier Visual Routing** | Shipped | Fast Live brain executes clear steps directly; automatically escalates to high-res grounding or parallel Slow-Brain planning on complex layouts or stalls |
| **Autonomous App Selection & Cross-App Understanding** | Shipped | Supplies a compact macOS installed-app capability summary so the model chooses between staying in-window or switching to the best native app |
| **Address-Bar Autocomplete Guard & Click Alignment** | Shipped | Strict Accessibility read-back strips browser inline autocomplete suffixes before submitting; local Vision OCR refines click targets |
| **3-Tier Working Memory + On-Demand Long-Term Memory** | Shipped | Short-term/task working memory preserves multi-step context; long-term user preferences are recalled strictly on demand without context bloat |
| **Local Rust Safety Kernel** | Shipped | `< 1 ms` enforcement blocking password-manager automation, high-risk terminal commands, and irreversible payment/deletion actions with tiered risk confirmations |
| **Screen Guide Mode (Annotate-Only) + Floating Notes** | Shipped | Click-through transparent overlays (`box` / `circle` / `arrow` / callout bubble) excluded from screen capture, plus persistent frosted-glass notes |
| **Remaining ~15% Roadmap** | Planned | Simultaneous multi-display continuous tracking, cross-session replay recording, Apple Developer ID notarized auto-updates |

---

## Real-World Benchmarks

The measurements below come directly from real Apple Silicon (`macOS 14+`) desktop telemetry logs (the 12 most recent `AirCue-*.jsonl` timeline sessions) and automated verification suites, highlighting **single-step local execution overhead, real-time transport setup, single-step model latency, and localization accuracy**:

### 1. Single-Step Local Execution & Safety Kernel Latency

| Metric (Timeline Event) | Samples (`n`) | Median (P50) | Fastest Observed | Notes |
| --- | :---: | :---: | :---: | --- |
| **Local Rust Safety Review** (`safety.finished`) | 272 | **`< 1 ms`** | **`0.1 ms`** | JSON action schema validation + tiered risk gating |
| **Lightweight Target Preflight** (`target.preflight`) | 159 | **`12 ms`** | **`2 ms`** | Window, focus & control check to skip redundant captures |
| **Single Key Dispatch** (`input.key`) | 21 | **`44 ms`** | — | Atomic single-key & shortcut execution |
| **Private Virtual Pointer Glide** (`cursor.move`) | 169 | **`101 ms`** | — | 60/120fps `DisplayLink` motion; zero CPU when idle |
| **Single Scroll Step** (`input.scroll`) | 20 | **`104 ms`** | — | Smooth wheel scrolling |
| **Atomic Address-Bar Search + AX Read-Back** | Measured | **`110 ms`** | — | `input.search` (`77 ms`) + `verify.search` (`33 ms`) |
| **Local Window Capture** (`capture`) | 716 | **`128 ms`** | **`32 ms`** | `SCStream` `FrameSlot` latest-frame reuse |
| **Full Safe Single Click** (`input.click`) | 119 | **`208 ms`** | — | Target re-check, glide, press/release & state restore |
| **Post-Action Local Verification** (`verify`) | 244 | **`294 ms`** | **`64 ms`** | Confirms real UI delta after action dispatch |

### 2. Full-Duplex Real-Time Channel & Single-Step Model Latency

| Metric (Timeline Event) | Samples (`n`) | P25 / Median (P50) | Fastest Observed | Notes |
| --- | :---: | :---: | :---: | --- |
| **Live Tool Receipt Ack** (`live.receipt.ack`) | 146 | P50 **`103 ms`** | **`73 ms`** | Async tool result round-trip acknowledgement (non-blocking) |
| **WebRTC Media Connect** (`webrtc.connected`) | 27 | P50 **`672 ms`** | **`569 ms`** | SDP negotiation + ready audio/video tracks |
| **Live End-to-End Voice Routing** (`live.route`) | 139 | P25 **`763 ms`** / P50 **`871 ms`** | **`43 ms`** | Speech turn to decision / action dispatch |
| **Fast Real-Time Brain** (`qwen3.8-omni-flash-realtime`) | 255 | P25 **`1.40 s`** / P50 **`1.67 s`** | **`880 ms`** | Direct live screen understanding + single-step action |
| **High-Res Visual Grounding** (`qwen4-35b-a3b`) | 41 | P50 **`2.69 s`** | **`1.65 s`** | Dense controls, small icons & fine UI localization |
| **Flagship Slow-Brain Director** (`qwen4-max`) | 22 | P50 **`2.97 s`** | **`2.26 s`** | Multi-step task decomposition & course correction |

### 3. Localization Accuracy & Automated Regression Suites

- **Live Synthetic Static-Scene Localization Hit Rate**: **`94.4%` (`17 / 18`, 6 layouts × 3 rounds)**
- **Automated Regression Suite Pass Rate**: **`100%`** (Rust safety kernel `12/12` + Swift Core & Skydive Parity suites + `12` `--live` specialized checks + Python telemetry unit tests `4/4`)

> Note: Cloud model RTT depends on your chosen provider and network conditions. Model names above reflect real benchmark runs only—AirCue is vendor-agnostic and works with any compatible endpoint you configure.

---

## Quick Install & Permissions

### Step 1: Download & Install

Download the latest release from [GitHub Releases](https://github.com/YuyanYYt/AirCue/releases/latest) (**macOS 14.0 Sonoma or newer**, **Apple Silicon `arm64`**):

- **Recommended**: `AirCue-v0.3.0-macos-arm64.dmg` — open the disk image and drag `AirCue.app` into `Applications`.
- **Portable Archive**: `AirCue-v0.3.0-macos-arm64.zip` — unzip and move `AirCue.app` into `/Applications`.
- Verify download integrity with the accompanying `SHA256SUMS.txt`.

> **First launch** · v0.3.0 is locally signed and has no Apple notarization. If macOS cannot verify the developer, check the source and checksum first. If you trust the app, follow [Apple’s instructions](https://support.apple.com/en-us/102445) to choose **Open Anyway** in **System Settings → Privacy & Security**. Stop and investigate if macOS reports damage or malware.

### Step 2: Grant macOS Permissions

After launch, AirCue runs cleanly in the top menu bar (no Dock icon). Click the AirCue menu-bar icon → **系统权限 (Permissions)**, or open **System Settings → Privacy & Security** and enable:

1. **Accessibility (`辅助功能`)**: Inspect foreground UI controls, verify address-bar text, and dispatch mouse/keyboard input (**Required**).
2. **Screen & System Audio Recording (`屏幕录制`)**: Capture the active window for visual grounding and Live vision (system audio is never recorded; **Required**).
3. **Microphone (`麦克风`)**: Voice commands and real-time barge-in (**Required**).
4. **Speech Recognition (`语音识别`)**: Only required if you select native **macOS System Dictation**.

---

## Model Configuration Guide

Click the menu-bar **AirCue icon → 模型方案 (Model Profiles)**. On first launch, every endpoint URL, model ID, and API key is **completely empty** (zero bundled credentials).

Click **空白导入 (New Blank Profile)** to create a profile (or **复制 (Duplicate)** to branch an existing one). Changes only take effect after clicking **保存并启用 (Save & Enable)**; click **还原 (Revert)** to discard drafts. You can save multiple profiles and switch anytime via **我的方案 (My Profiles)** or right-click menu bar → **切换方案 (Switch Profile)**.

### Three Supported Configurations

| Mode | Voice Input | Vision & Grounding | Best For |
| --- | --- | --- | --- |
| **1. WebRTC · Shared Live Model** | Real-time audio/video model (SDP + live transcription) | Same live model sees screen & acts (optional high-res grounding fallback) | **Lowest latency** full-duplex Live experience |
| **2. WebRTC · Dedicated Vision Model** | WebRTC real-time voice (optional Live screen sharing) | Independent Chat / Responses / WebSocket vision model | Instant voice barge-in paired with any flagship HTTP VLM |
| **3. ASR + Vision** | macOS Dictation / HTTP STT / WebSocket Streaming ASR | Any OpenAI-compatible Chat / Responses / WebSocket vision model | **Maximum flexibility** with any LLM provider + dedicated ASR |

---

### Step-by-Step Setup

#### Option A: WebRTC · Shared Live Model (Recommended for Lowest Latency)

1. In **模型方案 (Model Profiles)**, name your profile and select **WebRTC（实时音视频）**.
2. Open **实时模型 (Realtime Model)**:
   - Check **允许实时模型看画面 (Allow realtime model to view screen)**. This may be on by default. Leave it on only if you want to send screen images to this provider for Live mode.
   - Enter your provider's HTTPS API base URL (**服务地址**), **API Key**, and a multimodal realtime model ID (or click **获取 (Fetch)** to query `/models`).
   - Leave the optional SDP signaling URL blank to auto-derive.
3. Open **视觉模型 (Vision Model)**:
   - Keep **共用实时模型 (Share Realtime Model)** selected.
   - **Recommended (Optional)**: Under **视觉定位 (Visual Grounding)**, add a non-realtime high-resolution **定位模型 (Grounding Model)** (or pick an independent grounding provider) so dense icons, pickers, and complex text entry escalate automatically.
4. Click **保存并启用 (Save & Enable)**.

#### Option B: WebRTC · Dedicated Vision Model

1. Select **WebRTC（实时音视频）**, then configure your realtime voice endpoint, model ID, and API key under **实时模型 (Realtime Model)** (optionally enable Live screen viewing).
2. Open **视觉模型 (Vision Model)** and switch to **独立视觉模型 (Dedicated Vision Model)**:
   - Choose protocol: `Chat` (`/chat/completions`), `Responses` (`/responses`), or `WebSocket`.
   - Enter the vision API base URL, API key, and primary vision model ID.
   - Optionally set a **备用模型 (Fallback Model)** on the same endpoint for automatic L1 → L2 escalation if two consecutive steps stall.
3. Click **保存并启用 (Save & Enable)**.

#### Option C: ASR + Vision (Any Speech Recognizer + Any Vision Model)

1. Select **ASR + 视觉（语音转文字）**.
2. Open **语音识别 (Speech Recognition)** and choose one of three routes:
   - **系统听写 (macOS Dictation)** uses Mandarin Chinese (`zh-CN`) in AirCue. No speech API key is required. For other languages, check language support on a compatible WebSocket or WebRTC service and verify with a live test.
   - **HTTP**: Enter an OpenAI-compatible `/audio/transcriptions` base URL, model ID and API key. v0.3.0 requests Chinese transcription (`language=zh`).
   - **WebSocket**: Enter the HTTPS API base URL under **服务地址**, plus the model ID and key. Use **直连地址** for a custom `wss://` URL or leave it blank for automatic discovery. Fill in **转写模型** if a separate transcription model is required.
     - *Volcengine Ark Plan Bidirectional Streaming ASR*: Paste `https://ark.cn-beijing.volces.com/api/plan/v3` or `wss://openspeech.bytedance.com/api/v3/plan/sauc/bigmodel_async` into **语音识别 → WebSocket**, then enter your own Ark Plan API key—AirCue automatically configures the bidirectional protocol without querying `/models`.
3. Open **视觉模型 (Vision Model)**, pick `Chat` / `Responses` / `WebSocket`, and enter any vision-capable model endpoint, API key, and model ID (plus optional fallback model).
4. Click **保存并启用 (Save & Enable)**.

#### Advanced Settings (`模型方案 → 高级设置`)

- **动作输出与思考 (Action Output & Thinking)**: For non-realtime / dedicated grounding models, switch between **工具调用 (Tool Calls)** and **JSON**, configure **思考等级 (Thinking Level)**, and choose the thinking **参数字段 (Parameter Style)** (including disabling thinking fields for relays that reject them).
- **复杂任务规划 (Complex Task Planning / Dual-Brain)**: Enable to designate a planner endpoint, planner model (leave blank for auto-selection), and thinking level. Fast brain handles simple steps directly while Slow brain plans and corrects complex multi-step tasks in parallel.
- **按需长期偏好记忆 (On-Demand Long-Term Memory)**: Stores stable style/tool preferences locally and recalls only relevant entries on demand without inflating prompts. Clear session working memory (**清空本次对话记忆**) or long-term memory (**清空长期记忆**) with one click.

---

### Check local settings from Terminal (optional)

Check the primary model, credential flags and selected permissions. Check Speech Recognition separately in **系统权限** for system dictation. [Test connectivity](docs/INSTALL_AGENT.en.md#verify-the-setup) after saving.

```bash
/Applications/AirCue.app/Contents/MacOS/AirCue --status
```

> Use the **API 密钥** field in AirCue. Advanced users can supply two lines (service URL, then key) to `--configure-stdin` via protected standard input. Keep secrets out of shell commands and chat. This command can switch the active endpoint and replace a shared key. New endpoints default to `Chat` with an empty model ID. Confirm the protocol, select a model and save in **模型方案**.

### Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌥ Space` | Tap to toggle continuous listening; in ASR mode, hold `> 0.5s` and release for push-to-talk |
| `⌃⌥ Space` | Open top floating command bar (steer or redirect an in-flight task with text) |
| `Esc` | Global emergency stop while a task is active—cancels execution and releases held input |

---

## Architecture & Safety Boundaries

- **Pure Menu-Bar Frosted-Glass UI (SwiftUI / AppKit)**
  - Runs as `.accessory` (`LSUIElement = true`) with no Dock icon; renders a 60/120fps `DisplayLink` virtual black pointer (`QuartzCore`) with zero idle CPU usage and full support for macOS Reduce Motion and Reduce Transparency.
  - Includes **Guide Mode** (read-only screen annotations with `ignoresMouseEvents = true` and `sharingType = .none` so overlays never pollute subsequent captures) and a persistent floating Notes panel.
- **Local Rust Safety Kernel (`Core/src/lib.rs`, `libcptdive_core`)**
  - Performs strict JSON action schema validation (`cpt_validate`), tiered risk assessment (`cpt_review`), coordinate mapping (`cpt_map`), and frame delta analysis (`cpt_delta`).
  - Enforces one action per turn, blocks password-manager automation, high-risk terminal commands, and irreversible payment/deletion actions, and presents `Low` / `Medium` / `High` risk badges on confirmation cards.
- **Autonomous App Routing, Address-Bar Protection & Click Alignment**
  - Shares a sanitized installed-app capability summary (no installation paths, private UTIs, or custom URL schemes) when the user states an open-ended goal.
  - Validates browser address-bar text via macOS Accessibility and strips inline autocomplete predictions before pressing Return to prevent mis-navigation.
  - Pairs local Vision OCR with Accessibility hit-testing to refine coordinate clicks and verify foreground stability before dispatch.
- **Local Data Storage, Privacy & Diagnostics**
  - Profiles live in `~/Library/Application Support/AirCue/preferences.json`; API keys live in `credentials.json` (`0700` dir / `0600` file, **never committed or bundled**).
  - History and notes are stored in `~/Library/Application Support/AirCue/history.sqlite3` (SQLite WAL mode, redacted before persistence; screenshots and audio are never persisted).
  - Diagnostic timelines reside in `~/Library/Application Support/AirCue/Logs/AirCue-<timestamp>.jsonl` with automatic **2 GB** quota rollover.

---

## Build & Test from Source

Requirements: macOS 14+ (Apple Silicon), Xcode Command Line Tools (Swift 5), and Rust `>= 1.85` (or run `python3 Scripts/bootstrap-rust.py` to install a local toolchain under `.build`).

```bash
# 1. Run core unit tests (Rust safety kernel + Swift Core & Skydive Parity suites)
Scripts/test-core.sh

# 2. Run offline Live session, receipts, interruption & log-rollover tests
Scripts/test-core.sh --live

# 3. Additional targeted offline test suites
Scripts/test-core.sh --model-config
Scripts/test-core.sh --app-routing
Scripts/test-core.sh --click-alignment

# 4. Initialize a local signing identity on first build (skip if already configured)
python3 Scripts/sign-local.py init

# 5. Build and sign dist/AirCue.app
./build.sh
codesign --verify --strict --verbose=2 dist/AirCue.app
```

---

## License

AirCue is dual-licensed under **MIT** and **Apache License, Version 2.0** (`MIT OR Apache-2.0`). You may choose either license at your option:

- [MIT License](LICENSE-MIT)
- [Apache License, Version 2.0](LICENSE-APACHE)

Unless you explicitly state otherwise, any contribution intentionally submitted for inclusion in this project shall be dual-licensed as above, without any additional terms or conditions.
