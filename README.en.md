<p align="center">
  <img src="docs/assets/aircue-logo.png" width="120" height="120" alt="AirCue Logo" />
</p>

<h1 align="center">AirCue</h1>

<p align="center">
  <strong>You speak, it sees your screen and acts.</strong><br/>
  Real-time voice &amp; vision agent for <strong>macOS 14+</strong> and <strong>Android 11–16</strong>
</p>

<p align="center">
  <a href="README.md">简体中文</a> | <strong>English</strong>
</p>

<p align="center">
  <a href="https://github.com/YuyanYYt/AirCue/releases/latest">
    <img src="https://img.shields.io/badge/macOS-v0.6.3-007AFF?style=flat-square&logo=apple&logoColor=white" alt="macOS Release v0.6.3" />
  </a>
  <a href="#android-preview">
    <img src="https://img.shields.io/badge/Android-v0.1.0--preview.2-3DDC84?style=flat-square&logo=android&logoColor=white" alt="Android Preview v0.1.0-preview.2" />
  </a>
  <img src="https://img.shields.io/badge/Platforms-macOS%2014%2B%20%7C%20Android%2011--16-1D1D1F?style=flat-square" alt="macOS 14+ and Android 11-16" />
  <img src="https://img.shields.io/badge/Stack-Swift%2FRust%20%7C%20Kotlin%2FCompose-F05138?style=flat-square" alt="Swift/Rust and Kotlin/Compose" />
  <a href="#benchmarks-skydive-arena">
    <img src="https://img.shields.io/badge/Skydive--Arena%20Core%204-818.5-34C759?style=flat-square" alt="Skydive-Arena Core 4: 818.5" />
  </a>
  <a href="#license">
    <img src="https://img.shields.io/badge/License-MIT%20OR%20Apache--2.0-blue?style=flat-square" alt="License: MIT OR Apache-2.0" />
  </a>
</p>

<p align="center">
  <a href="#supported-platforms">Platforms</a> ·
  <a href="#features">Features</a> ·
  <a href="#benchmarks-skydive-arena">Benchmarks</a> ·
  <a href="#macos-installation">macOS Setup</a> ·
  <a href="#android-preview">Android Setup</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#build-from-source">Build</a> ·
  <a href="#license">License</a>
</p>

---

**AirCue** is an open multimodal voice and screen-control agent available on both **macOS** (stable `v0.6.3`) and **Android** (pre-release `android-v0.1.0-preview.2`). Speak naturally and AirCue observes your screen, plans actions, and performs taps/clicks, typing, scrolling, multi-step workflows, or read-only visual annotations—while staying interruptible at any moment.

Both clients share an open, pluggable model design supporting Realtime audio/WebSocket APIs, streaming ASR, and OpenAI-compatible vision models. All profiles and API keys remain strictly local (`0600` files on macOS, `AES-256-GCM` encryption on Android).

## Supported Platforms

| Platform | Version | Requirements | Stack | Download & Guide |
| :--- | :--- | :--- | :--- | :--- |
| **macOS Desktop** (Stable) | `v0.6.3` (`Latest`) | macOS 14+ · Apple Silicon | Swift 5 · AppKit · Rust | [Download DMG / ZIP](https://github.com/YuyanYYt/AirCue/releases/latest) · [Setup](#macos-installation) |
| **Android Mobile** (Preview) | `android-v0.1.0-preview.2` (`Pre-release`) | Android 11–16 (HarmonyOS 4.x / EMUI; no NEXT 5.0+) | Kotlin · Jetpack Compose · AccessibilityService | [Direct APK](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.0-preview.2/AirCue-Android-v0.1.0-preview.2.apk) · [Setup](#android-preview) |

---

## Features

### macOS Desktop (Stable `v0.6.3`)

#### Real-Time Voice & Interruption Control
- **Full-Duplex Live Interaction**: Supports WebRTC audio/video and Realtime WebSocket streams alongside streaming ASR + HTTP vision pipelines.
- **Instant Barge-In & Mid-Run Steering**: New speech immediately freezes undispatched actions and releases held inputs; press `⌃⌥ Space` for mid-task text steering or `Esc` for a global kill switch.
- **Typing-Noise & Screen-Lock Audio Guard**: Suppresses idle mechanical keyboard noise (`1.25 s` holdoff) without cutting off active speech—injecting zeroed silence frames so ASR trailing-silence clocks and WebSocket keepalives stay healthy—and auto-mutes on macOS screen lock.

#### Precision Visual Grounding & Adaptive Reflection
- **14px-Aligned Capture & Dual Coordinate Spaces**: Aligns captures to 14-pixel multiples and supports both `0..1000` normalized coordinates and native `W×H` image pixels to eliminate wide-screen aspect distortion.
- **Voice-Onset Temporal Keyframe Recall**: Adaptively buffers scene-deduplicated keyframes in pure RAM while listening (~110 ms during visual motion, backing off to 650 ms when idle) and aligns up to 5 relative frames (offsets `-2` to `+2`) to the local zero-RTT acoustic voice-onset timestamp—resolving temporal references like *"the previous one"* or *"that slide"* with zero extra images or tokens on static screens, and purging immediately on screen lock or password-vault focus.
- **Per-Step Crosshair + Shared-KV On-Demand Reflection**: Stamps a window-bound offscreen crosshair after pointer actions; keeps smooth turns fast with zero extra thinking overhead, while escalating on demand over the same KV prefix when clicks miss or stall.
- **Keyboard-First & Form Micro-Batching**: Prefers native shortcuts, supports `click → text → TAB → text` form micro-batches while blocking blind multi-click confirmations, and supports 15-second same-window repeat scrolling (*"scroll a bit more"*).
- **Address-Bar Guard & Target Calibration**: Reads back browser address bars via macOS Accessibility to strip inline autocomplete predictions before submission, paired with local Vision OCR alignment.

#### Local Safety Kernel & Screen Guide
- **Sub-Millisecond Rust Policy Engine**: Validates action schemas and enforces two-tier irreversible risk gating (`< 1 ms`) against password managers, destructive shell commands, payments, and deletions—including Unicode variation-selector evasion defense—with tiered confirmation dialogs.
- **Read-Only Screen Guide & Floating Notes**: Click-through transparent overlay supporting boxes, circles, arcs, arrows, polylines, and labels excluded from subsequent screenshots, plus persistent frosted-glass notes.

### Android Mobile (Preview `android-v0.1.0-preview.2`)

- **Fast Accessibility Execution**: Measured on Redmi K60 Ultra (HyperOS OS3.0): `t4.a11y_tree` `4.8–26 ms` and `t5` dispatch `13.2–25.2 ms`, with honest end-of-list detection to prevent rubber-band scroll loops.
- **Compact Draggable Floating Pill**: Single-row status dot, one-line reply bubble, and a single button (**Stop** while running / **Hide** when idle without killing the app or unbinding Accessibility).
- **Persistent Mute & Flexible Model Combos**: Toggle TTS mute, read-only annotations, and floating pill visibility from `控制台`; supports Shared Realtime, Realtime Voice + Separate Vision, and ASR + Vision with `0..1000` or native `W×H` pixel coordinates.
- **Local Key Encryption & Privacy Guards**: Write-only API keys encrypted locally with `AES-256-GCM`; automatic hard-mute and cache purge on banking, payment, password-manager, lock-screen, and `FLAG_SECURE` screens, plus cross-newline secret detection.

---

## Benchmarks (Skydive-Arena)

> **Scope note**: The Skydive-Arena benchmark results below evaluate the **macOS desktop architecture (`v0.6.3`)**. See [Android Preview](#android-preview) for on-device Android details.

### Benchmark Attribution

Evaluations use [**Skydive-Arena**](https://github.com/MiG-NJU/MiniSkydive/blob/main/skydive-arena/README.md), an open real-time human-agent desktop collaboration benchmark created by the **MiG Lab at Nanjing University ([MiG-NJU / MiniSkydive](https://github.com/MiG-NJU/MiniSkydive))** in [*MiniSkydive: Exploring Open-Source Full-Duplex Agents for Real-Time Computer Use and Interaction* (arXiv:2612.35593)](https://arxiv.org/pdf/2612.35593) ([try online on Hugging Face Spaces](https://huggingface.co/spaces/lxysl/skydive-arena)).

Unlike offline desktop benchmarks that pause the world during inference, Skydive-Arena drives continuous animations and audio streams on a **non-blocking world clock** across **5 capability dimensions and 13 interactive tasks**, using a unified black-box screen+audio / mouse+keyboard interface with programmatic 1,000-point scoring.

> **Methodology Notes**:
> 1. Published leaderboard baselines for MiniSkydive, Baseline CUA, Open-Skydive, and Freefall all share `DeepSeek-V4.1-Flash` as the vision backbone. AirCue was evaluated on the same vision backbone through a black-box runner mirroring AirCue's execution architecture, with all scores exported directly from Skydive-Arena's official report screen.
> 2. Tables report the **best recorded score per task on the same model**. Comparisons currently focus on the four completed core tasks under the new architecture—**`B1 That` (voice-onset temporal grounding)**, **`C1 Stop` (selective voice stop)**, **`C2 Studio` (collaborative poster editing)**, and **`E2 Desk` (live spreadsheet updates)**. The remaining 9 tasks will be added once re-evaluated.

---

### 1. AirCue Version Evolution: Score Gains & Token Reduction (3-Task Regression, `DeepSeek-V4.1-Flash`)

Holding the vision model fixed (`DeepSeek-V4.1-Flash`), evolving AirCue on the **`C1 / C2 / E2` 3-task regression suite** from `v0.5` through `v0.6.1` to `v0.6.2` (14px pixel coordinates + per-step crosshair + Shared-KV on-demand reflection + keyboard-first micro-batching) simultaneously multiplies task accuracy while cutting token usage and wall-clock time:

- **3-Task Average Score**: `293.7` → **`807.0`** (**`2.75×`** vs baseline, `2.03×` vs `v0.6.1` dual-channel)
- **Vision Model Token Reduction**: `5.06M` → **`1.85M`** (**`-63.4%`**, with `49.3%` Shared-KV prefix cache hit rate)
- **Total Token Reduction (incl. Realtime Voice Channel)**: `5.06M` → **`2.72M`** (**`-46.2%`** net vs `v0.5`, `-16.6%` vs `v0.6.1` Omni)
- **Tokens per Score Point**: `17.2k` → **`3.4k`** (**`-80.4%`**); total wall-clock time cut from `1007.7 s` to **`676.7 s` (`-32.8%`)**

<p align="center">
  <img src="docs/assets/benchmark-evolution.png" width="100%" alt="AirCue Version Evolution and Token Reduction on Skydive-Arena" />
</p>

| AirCue Version | C1 Stop | C2 Studio | E2 Desk | **3-Task Avg ↑** | Vision Tokens (Reduction) | **Total Tokens (Reduction) ↓** | Total Wall Time |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| AirCue v0.5 (Initial Baseline · ASR) | 541 | 201 | 139 | 293.7 | `5.06M` (baseline) | `5.06M` (baseline) | `1007.7 s` (baseline) |
| AirCue v0.6.1 (Single-Channel ASR · KV Delta) | 295 | 41 | 128 | 154.7 | `2.39M` (**-52.6%**) | `2.39M` (**-52.6%**) | `1076.0 s` (+6.8%) |
| AirCue v0.6.1 (Dual-Channel Omni) | 549 | 288 | 358 | 398.3 | `2.52M` (**-50.2%**) | `3.27M` (**-35.4%**) | `890.2 s` (-11.7%) |
| **AirCue v0.6.3 (Current)** | **747** | **802** | **872** | **807.0** (**2.75×**) | **`1.85M` (-63.4%)** | **`2.72M` (-46.2%)** | **`676.7 s` (-32.8%)** |

> **`B1 That` voice-onset temporal recall runs (same backbone: `DeepSeek-V4.1-Flash` + `qwen3.8-omni-flash-realtime`)**: Two consecutive runs scored **`786`** and **`853`** (`8.5%` run-to-run variance, **`6.46×`** over `132` without temporal recall). The best run (`853`) achieved L1 `980` (`3/3`), L2 `991` (`3/3`), L3 `985` (`3/3`), L4 `985` (`3/3`), L5 `326` (`1/3`) in `200.1 s` with `0.57M` vision tokens (`34.3%` prefix cache hit rate).

---

### 2. Comparison Against Skydive & Open-Source Desktop Agent Projects (Core 4 Tasks)

On the shared `DeepSeek-V4.1-Flash` backbone, **AirCue v0.6.3** reaches **`818.5`** across the four completed core tasks (**`3.23×`** over AirCue's `v0.5` baseline `253.3`)—ranking **#1 among listed open-source desktop agents**, ahead of **MiniSkydive (`705.8`, `+112.7`)**, **Baseline CUA (`541.3`)**, **Open-Skydive (`453.0`)**, and **Freefall (`386.5`)**. AirCue leads open-source projects on both **`B1 That` (`853`, `2.58×` MiniSkydive's `330` and `85.8%` of proprietary Skydive's `994`)** and **`C1 Stop` (`747`)**.

<p align="center">
  <img src="docs/assets/benchmark-comparison.png" width="100%" alt="Core 4-task comparison against Skydive and open-source desktop agent projects" />
</p>

| Project | Category | Vision Backbone | B1 That | C1 Stop | C2 Studio | E2 Desk | **4-Task Avg ↑** |
| :--- | :--- | :--- | :---: | :---: | :---: | :---: | :---: |
| *Skydive* | *Proprietary Reference* | *Closed* | *994* | *972* | *938* | *989* | *973.3* |
| **AirCue v0.6.3 (Ours)** | **Open Native macOS Agent** | `DeepSeek-V4.1-Flash` | **853** | **747** | 802 | 872 | **818.5** |
| **MiniSkydive** | Open Full-Duplex Agent (MiG-NJU) | `DeepSeek-V4.1-Flash` | 330 | 680 | **889** | **924** | **705.8** |
| Baseline CUA | Slow-Thinking CUA | `DeepSeek-V4.1-Flash` | 130 | 347 | 841 | 847 | 541.3 |
| Open-Skydive | Open Real-Time Agent | `DeepSeek-V4.1-Flash` | 128 | 742 | 306 | 636 | 453.0 |
| Freefall | Open Real-Time Agent | `DeepSeek-V4.1-Flash` | 0 | 450 | 627 | 469 | 386.5 |
| GUI-Owl-1.5 | Open GUI Agent | `GUI-Owl-1.5-32B` | 184 | 43 | 14 | 192 | 108.3 |
| OpenCUA | Open GUI Agent | `OpenCUA-72B` | 127 | 58 | 10 | 70 | 66.3 |

> Long-horizon memory tasks have also been re-evaluated: **`D1 Courier` reached `528`** (`3.24×` over `v0.5`'s `163`, ahead of Open-Skydive `307` and Freefall `285`) and **`D2 Festival` reached `345`** (`9.86×` over `v0.5`'s `35`, ahead of Open-Skydive `40` and Freefall `132`), bringing the 6-task average to `691.2`. The remaining 7 tasks will be published once re-evaluated.

---

### 3. Native macOS Runtime Latency

Measured on Apple Silicon (macOS 14+):

| Metric | Median / Measured | Details |
| :--- | :---: | :--- |
| Rust safety policy check (`safety.finished`) | **`< 1 ms`** (`0.1 ms` min) | Schema validation + two-tier irreversible risk gating |
| Window target preflight (`target.preflight`) | **`12 ms`** | Focus & control verification without redundant captures |
| Key dispatch / Virtual cursor glide | **`44 ms` / `101 ms`** | 60/120fps `DisplayLink` animation, zero idle CPU |
| Window capture (`SCStream` `capture`) | **`128 ms`** (`32 ms` min) | 14px-aligned high-resolution capture |
| Realtime WebSocket session ack | **`522 ms`** | Connection + session/tool acknowledgement |
| WebRTC audio/video connect (`webrtc.connected`) | **`672 ms`** | SDP negotiation + media tracks ready |
| `v0.6.2` native E2E simulation (`Responses` + `imagePixels`) | **`4.45 s`** (4 steps / 0 retries) | `DeepSeek-V4.1-Flash` at `0.85–1.34 s/step` |

---

## macOS Installation

### Download Release

Get the latest build from [GitHub Releases](https://github.com/YuyanYYt/AirCue/releases/latest) (**macOS 14.0 Sonoma+**, **Apple Silicon**):

- **Disk Image (Recommended)**: Download `AirCue-v0.6.3-macos-arm64.dmg` and drag `AirCue.app` into `Applications`.
- **Archive**: Download `AirCue-v0.6.3-macos-arm64.zip`, unzip, and move `AirCue.app` to `/Applications`.
- Verify integrity with the accompanying `SHA256SUMS.txt`.

> **First Launch**: Release builds are locally signed (not Apple-notarized). After verifying the checksum, follow [Apple's guide](https://support.apple.com/en-us/102445) under **System Settings → Privacy & Security** to allow opening.

### Install with an AI Agent

Paste the snippet below into a local AI assistant to guide installation, permission setup, and model configuration (always enter API keys directly inside AirCue):

```text
Please install AirCue on this Mac, set up speech and vision, and help me try it.
Read the project guide first.
https://raw.githubusercontent.com/YuyanYYt/AirCue/main/docs/INSTALL_AGENT.en.md
Check compatibility and existing installs. Preserve my profiles. Download and
verify the latest official release from YuyanYYt/AirCue if needed.
Ask which provider and spoken language I use. If I have no API access yet,
explain how to get it and what it may cost. Pick compatible models, fill in
the service URLs and model IDs, and set the matching coordinate space
(0..1000 or native image pixels)—re-calibrating if the live highlight is off.
Let me approve permissions and enter keys locally. Never ask me to share keys.
Explain what will be sent and get my OK before testing.
Report installation, permissions, API connectivity, coordinate calibration and
the voice-to-screen test separately.
```

### Required Permissions

Open the menu bar icon → **System Permissions** (or **System Settings → Privacy & Security**):

1. **Accessibility**: Inspect foreground window controls and dispatch keyboard/mouse events.
2. **Screen Recording**: Capture active windows during task execution or Live view.
3. **Microphone**: Voice commands and live barge-in.
4. **Speech Recognition**: Only needed when using macOS system dictation.

---

## macOS Model Configuration

Open **AirCue menu bar icon → Model Profiles** to create, duplicate, and hot-switch between saved configurations.

| Mode | Voice Channel | Vision & Grounding | Best For |
| :--- | :--- | :--- | :--- |
| **WebRTC · Shared Realtime** | WebRTC audio/video | Same realtime model (+ optional high-res grounding fallback) | Lowest latency full-duplex Live use |
| **WebRTC · Separate Vision** | WebRTC voice | Dedicated Chat / Responses / WebSocket vision model | Real-time barge-in + complex visual tasks |
| **ASR + Vision** | System / HTTP / WebSocket ASR | Any OpenAI-compatible Chat / Responses / WebSocket vision model | Maximum flexibility across providers |

- **Coordinate Space**: Choose `0..1000` normalized coordinates (e.g., Doubao / Qwen) or native `W×H` image pixels (e.g., DeepSeek / GLM / OpenAI) per visual provider.
- **Shortcuts**: `⌥ Space` toggles continuous listening (hold `> 0.5 s` in ASR mode for push-to-talk); `⌃⌥ Space` opens the mid-run text steering bar; `Esc` stops execution immediately.
- **Status CLI**: Run `/Applications/AirCue.app/Contents/MacOS/AirCue --status` to inspect active configuration and permissions.

---

## Android Preview

> **Pre-release notice**: Android builds are published as pre-releases from the [`feat/android-aircue`](https://github.com/YuyanYYt/AirCue/tree/feat/android-aircue) branch (commit `f16d1ff`) and keep macOS `v0.6.3` as `Latest`.

- **Release page**: [AirCue Android v0.1.0-preview.2](https://github.com/YuyanYYt/AirCue/releases/tag/android-v0.1.0-preview.2)
- **Direct APK download**: [AirCue-Android-v0.1.0-preview.2.apk](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.0-preview.2/AirCue-Android-v0.1.0-preview.2.apk) (`28,793,499` bytes, ~`27.5 MB`)
- **Checksum file**: [AirCue-Android-v0.1.0-preview.2.apk.sha256](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.0-preview.2/AirCue-Android-v0.1.0-preview.2.apk.sha256)
- **SHA-256**: `653283b77277e83a3321ee8f295dc56ecd369717c79b2eb2dddfae5711e9a9bc`
- **Requirements**: **Android 11–16** (`minSdk=30`, `targetSdk=35`). HarmonyOS 4.x / EMUI supported; **HarmonyOS NEXT 5.0+ is not supported**.
- **Install**: Download directly on-device (on Android 13+, unlock sideloaded Accessibility via **App info → ⋮ → Allow restricted settings**), or verify and install via ADB:

```bash
shasum -a 256 -c AirCue-Android-v0.1.0-preview.2.apk.sha256
adb install -r AirCue-Android-v0.1.0-preview.2.apk
```

- **Permissions (`权限` tab)**: Enable **Notifications**, **Microphone**, **Display over other apps**, **Accessibility Service (required)**, and set **Battery** to Unrestricted (**MediaProjection** is single-use per session). On Xiaomi/HyperOS, OPPO, vivo, Huawei, and Samsung, lock AirCue in Recents and enable Autostart / Lock-screen whitelist to prevent Accessibility from being force-stopped by OEM cleaners. Reinstalling an APK resets Accessibility once.
- **Model Setup (`模型方案` tab)**: Supports `Omni / Realtime 共用`, `Realtime 语音 + 独立视觉`, and `ASR + 兼容视觉模型`, with built-in presets for DeepSeek V4, Bailian Qwen-VL, Volcengine Doubao, Zhipu GLM, OpenAI, and local Ollama (`http://127.0.0.1:11434/v1`). Match coordinates (`0..1000` vs native `W×H` pixels) if taps are offset. API keys are write-only and encrypted locally with AES-256-GCM.
- **Controls & Floating Pill**: Toggle **Guide Annotations**, **Floating Control Bar**, and persistent **Mute** (TTS off while keeping bubble replies active) from `控制台`. The draggable single-row pill shows a status dot, one-line reply bubble, and a single button (**Stop** while active / **Hide** when idle without killing the app or unbinding Accessibility). See [README.md](README.md#安卓版下载与配置) for the full Chinese walkthrough.

---

## Architecture

### macOS Desktop (`main` branch)

| Layer | Technologies | Responsibilities |
| :--- | :--- | :--- |
| **Native UI** | Swift 5 · SwiftUI · AppKit · QuartzCore | Menu-bar accessory app, 60/120fps virtual cursor, click-through overlay & notes |
| **Capture & Audio** | ScreenCaptureKit · AVAudioEngine · Vision | 14px-aligned frame capture, VAD, typing-noise holdoff & screen-lock mute |
| **Transport** | LiveKitWebRTC · URLSessionWebSocket | WebRTC Live, Realtime WebSocket, OpenAI Chat & Responses SSE |
| **Execution & Memory** | SharedKVMemory · ActionFeedback · DualBrain | Append-only KV prefix sharing, crosshair self-correction & on-demand reflection |
| **Safety Kernel** | Rust (`Core/src/lib.rs`, `libcptdive_core`) | `< 1 ms` action validation, drawing DSL parsing & two-tier risk gating |
| **Local Storage** | JSON (`0600`) · SQLite WAL · JSONL | Local profile & key isolation, redacted history & 2 GB rolling logs |

### Android Mobile (`feat/android-aircue` branch)

| Layer | Technologies | Responsibilities |
| :--- | :--- | :--- |
| **UI & Overlay** | Kotlin · Jetpack Compose · `OverlayManager` | 4-tab console (`控制台`/`模型方案`/`权限`/`诊断`), click-through annotations & compact pill |
| **System Control** | `AccessibilityService` · `MediaProjection` | Node tree inspection, taps/swipes/input, per-session capture & a11y screenshot fallback |
| **Voice & Models** | `EchoAwareTtsManager` · WS / HTTP SSE | Persistent mute, 3 composition modes, 6 built-in presets & dual coordinate spaces |
| **Safety & Storage** | `ActionValidator` · `TextSecurity` · `AES-256-GCM` | Sensitive-screen hard-mute, cross-newline secret checks & write-only encrypted key slots |

---

## Build from Source

### macOS Desktop (`main` branch)

Requires **macOS 14+ (Apple Silicon)**, Xcode Command Line Tools (Swift 5), and Rust `>= 1.85` (or run `python3 Scripts/bootstrap-rust.py`).

```bash
# Core test suite (Rust safety kernel + Swift regression suites)
Scripts/test-core.sh

# Targeted offline suites
Scripts/test-core.sh --live
Scripts/test-core.sh --model-config
Scripts/test-core.sh --app-routing
Scripts/test-core.sh --click-alignment

# Initialize local signing identity on first build
python3 Scripts/sign-local.py init

# Build and verify dist/AirCue.app
./build.sh
codesign --verify --strict --verbose=2 dist/AirCue.app
```

### Android Mobile (`feat/android-aircue` branch)

Requires **JDK 21**, **Android SDK (`compileSdk=35` / `build-tools 35.0.0`)**, and Gradle 8.9 (or `./gradlew`).

```bash
git checkout feat/android-aircue
cd android

# Runs unit tests, compileDebugKotlin, lintDebug, assembleDebug, and APK signature checks
./verify.sh
```

---

## Acknowledgments

- Thanks to the **MiG Lab at Nanjing University ([MiG-NJU / MiniSkydive](https://github.com/MiG-NJU/MiniSkydive))** for open-sourcing [**Skydive-Arena**](https://github.com/MiG-NJU/MiniSkydive/blob/main/skydive-arena/README.md) and publishing their technical report, providing a rigorous quantitative benchmark for real-time desktop agents.

## License

Dual-licensed under **MIT** or **Apache License, Version 2.0** (`MIT OR Apache-2.0`):

- [MIT License](LICENSE-MIT)
- [Apache License, Version 2.0](LICENSE-APACHE)
