<p align="center">
  <img src="docs/assets/aircue-logo.png" width="120" height="120" alt="AirCue Logo" />
</p>

<h1 align="center">AirCue</h1>

<p align="center">
  <strong>You speak, it sees your screen and acts.</strong><br/>
  A native macOS 14+ menu-bar voice &amp; vision desktop agent
</p>

<p align="center">
  <a href="README.md">简体中文</a> | <strong>English</strong>
</p>

<p align="center">
  <a href="https://github.com/YuyanYYt/AirCue/releases/latest">
    <img src="https://img.shields.io/badge/Release-v0.6.2-007AFF?style=flat-square" alt="Release v0.6.2" />
  </a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-1D1D1F?style=flat-square&logo=apple" alt="macOS 14+ Apple Silicon" />
  <img src="https://img.shields.io/badge/Stack-Swift%205%20%2B%20Rust-F05138?style=flat-square" alt="Swift 5 + Rust" />
  <a href="#benchmarks-skydive-arena">
    <img src="https://img.shields.io/badge/Skydive--Arena%20Core%203-807.0-34C759?style=flat-square" alt="Skydive-Arena Core 3: 807.0" />
  </a>
  <a href="#license">
    <img src="https://img.shields.io/badge/License-MIT%20OR%20Apache--2.0-blue?style=flat-square" alt="License: MIT OR Apache-2.0" />
  </a>
</p>

<p align="center">
  <a href="#features">Features</a> ·
  <a href="#benchmarks-skydive-arena">Benchmarks</a> ·
  <a href="#installation">Installation</a> ·
  <a href="#model-configuration">Configuration</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#build-from-source">Build</a> ·
  <a href="#license">License</a>
</p>

---

**AirCue** is a lightweight, menu-bar-native multimodal desktop agent for macOS built with **Swift 5 / AppKit** and a **Rust safety kernel**. Speak naturally and AirCue observes your live screen, plans actions, and executes clicks, typing, search, scrolling, multi-step workflows, or click-through visual annotations—while staying interruptible at every moment.

AirCue provides an open, pluggable model layer supporting WebRTC real-time audio/video models, Realtime WebSocket APIs, streaming ASR, and any OpenAI-compatible vision model. All profiles, credentials, and run logs stay strictly on your Mac.

---

## Features

### Real-Time Voice & Interruption Control
- **Full-Duplex Live Interaction**: Supports WebRTC audio/video and Realtime WebSocket streams alongside streaming ASR + HTTP vision pipelines.
- **Instant Barge-In & Mid-Run Steering**: New speech immediately freezes undispatched actions and releases held inputs; press `⌃⌥ Space` for mid-task text steering or `Esc` for a global kill switch.
- **Typing-Noise & Screen-Lock Audio Guard**: Suppresses idle mechanical keyboard noise (`1.25 s` holdoff) without cutting off active speech—injecting zeroed silence frames so ASR trailing-silence clocks and WebSocket keepalives stay healthy—and auto-mutes on macOS screen lock.

### Precision Visual Grounding & Adaptive Reflection
- **14px-Aligned Capture & Dual Coordinate Spaces**: Aligns captures to 14-pixel multiples and supports both `0..1000` normalized coordinates and native `W×H` image pixels to eliminate wide-screen aspect distortion.
- **Per-Step Crosshair + Shared-KV On-Demand Reflection**: Stamps a window-bound offscreen crosshair after pointer actions; keeps smooth turns fast with zero extra thinking overhead, while escalating on demand over the same KV prefix when clicks miss or stall.
- **Keyboard-First & Form Micro-Batching**: Prefers native shortcuts, supports `click → text → TAB → text` form micro-batches while blocking blind multi-click confirmations, and supports 15-second same-window repeat scrolling (*"scroll a bit more"*).
- **Address-Bar Guard & Target Calibration**: Reads back browser address bars via macOS Accessibility to strip inline autocomplete predictions before submission, paired with local Vision OCR alignment.

### Local Safety Kernel & Screen Guide
- **Sub-Millisecond Rust Policy Engine**: Validates action schemas and enforces two-tier irreversible risk gating (`< 1 ms`) against password managers, destructive shell commands, payments, and deletions—including Unicode variation-selector evasion defense—with tiered confirmation dialogs.
- **Read-Only Screen Guide & Floating Notes**: Click-through transparent overlay supporting boxes, circles, arcs, arrows, polylines, and labels excluded from subsequent screenshots, plus persistent frosted-glass notes.

---

## Benchmarks (Skydive-Arena)

### Benchmark Attribution

Evaluations use [**Skydive-Arena**](https://github.com/MiG-NJU/MiniSkydive/blob/main/skydive-arena/README.md), an open real-time human-agent desktop collaboration benchmark created by the **MiG Lab at Nanjing University ([MiG-NJU / MiniSkydive](https://github.com/MiG-NJU/MiniSkydive))** in [*MiniSkydive: Exploring Open-Source Full-Duplex Agents for Real-Time Computer Use and Interaction* (arXiv:2612.35593)](https://arxiv.org/pdf/2612.35593) ([try online on Hugging Face Spaces](https://huggingface.co/spaces/lxysl/skydive-arena)).

Unlike offline desktop benchmarks that pause the world during inference, Skydive-Arena drives continuous animations and audio streams on a **non-blocking world clock** across **5 capability dimensions and 13 interactive tasks**, using a unified black-box screen+audio / mouse+keyboard interface with programmatic 1,000-point scoring.

> **Methodology Notes**:
> 1. Published leaderboard baselines for MiniSkydive, Baseline CUA, Open-Skydive, and Freefall all share `DeepSeek-V4.1-Flash` as the vision backbone. AirCue was evaluated on the same vision backbone through a black-box runner mirroring AirCue's execution architecture, with all scores exported directly from Skydive-Arena's official report screen.
> 2. Tables report the **best recorded score per task on the same model**. Main comparisons focus on the three representative core tasks—**`C1 Stop` (selective voice stop)**, **`C2 Studio` (collaborative poster editing)**, and **`E2 Desk` (live spreadsheet updates)**—with full 13-task project results in the expandable table below.

---

### 1. AirCue Version Evolution: Score Gains & Token Reduction (Same Backbone: `DeepSeek-V4.1-Flash`)

Holding the vision model fixed (`DeepSeek-V4.1-Flash`), evolving AirCue from `v0.5` through `v0.6.1` to `v0.6.2` (14px pixel coordinates + per-step crosshair + Shared-KV on-demand reflection + keyboard-first micro-batching) simultaneously multiplies task accuracy while cutting token usage and wall-clock time:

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
| **AirCue v0.6.2 (Current)** | **747** | **802** | **872** | **807.0** (**2.75×**) | **`1.85M` (-63.4%)** | **`2.72M` (-46.2%)** | **`676.7 s` (-32.8%)** |

---

### 2. Comparison Against Skydive & Open-Source Desktop Agent Projects

On the shared `DeepSeek-V4.1-Flash` backbone, **AirCue v0.6.2** reaches **`807.0`** across the three core tasks—outperforming **Baseline CUA (`678.3`)**, **Open-Skydive (`561.3`)**, and **Freefall (`515.3`)**, reaching **`97.1%` of MiniSkydive (`831.0`)**, and achieving the **highest open-source project score on `C1 Stop` (`747`)**.

<p align="center">
  <img src="docs/assets/benchmark-comparison.png" width="100%" alt="Comparison against Skydive and open-source desktop agent projects" />
</p>

| Project | Category | Vision Backbone | C1 Stop | C2 Studio | E2 Desk | **3-Task Avg ↑** |
| :--- | :--- | :--- | :---: | :---: | :---: | :---: |
| *Skydive* | *Proprietary Reference* | *Closed* | *972* | *938* | *989* | *966.3* |
| **MiniSkydive** | Open Full-Duplex Agent (MiG-NJU) | `DeepSeek-V4.1-Flash` | 680 | **889** | **924** | **831.0** |
| **AirCue v0.6.2 (Ours)** | **Open Native macOS Agent** | `DeepSeek-V4.1-Flash` | **747** | 802 | 872 | **807.0** |
| Baseline CUA | Slow-Thinking CUA | `DeepSeek-V4.1-Flash` | 347 | 841 | 847 | 678.3 |
| Open-Skydive | Open Real-Time Agent | `DeepSeek-V4.1-Flash` | 742 | 306 | 636 | 561.3 |
| Freefall | Open Real-Time Agent | `DeepSeek-V4.1-Flash` | 450 | 627 | 469 | 515.3 |
| AirCue v0.5 (Initial) | Single-Channel Baseline | `DeepSeek-V4.1-Flash` | 541 | 201 | 139 | 293.7 |
| GUI-Owl-1.5 | Open GUI Agent | `GUI-Owl-1.5-32B` | 43 | 14 | 192 | 83.0 |
| OpenCUA | Open GUI Agent | `OpenCUA-72B` | 58 | 10 | 70 | 46.0 |

<details>
<summary><strong>Full 13-Task Skydive-Arena Project Breakdown</strong></summary>

<br/>

Full 13-task comparison against official open-source project baselines on Skydive-Arena. **AirCue (`DeepSeek-V4.1-Flash`)** combines `v0.6.2` best scores on C1/C2/E2 with initial baseline runs on the remaining 10 tasks; AirCue's initial full 13-task `GLM-5.4` run (`316.6` overall, including **`579` on `B1 That`**, `+249` ahead of MiniSkydive) is also included for reference.

| Project | A1 Cups | A2 Peng. | B1 That | B2 Chor. | B3 Foley | C1 Stop | C2 Stud. | D1 Cour. | D2 Fest. | E1 Duet | E2 Desk | E3 Mask | E4 Robot | **13-Task Avg ↑** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| *Skydive (Proprietary)* | *768* | *716* | *994* | *430* | *938* | *972* | *938* | *1000* | *982* | *754* | *989* | *799* | *311* | *814.7* |
| **MiniSkydive** | **355** | 316 | 330 | 93 | 52 | 680 | **889** | **934** | **546** | **37** | **924** | **277** | **456** | **453.0** |
| Baseline CUA | 227 | **406** | 130 | 0 | 13 | 347 | 841 | 753 | 426 | 11 | 847 | 209 | 246 | 342.8 |
| **AirCue (Initial Full · `GLM-5.4`)** | 174 | 268 | **579** | 0 | 0 | 378 | 758 | 764 | 198 | 31 | 894 | 72 | 0 | 316.6 |
| **AirCue (`DeepSeek-V4.1-Flash` · incl. v0.6.2 C1/C2/E2)** | 260 | 55 | 132 | 4 | 0 | **747** | 802 | 163 | 35 | 21 | 872 | 2 | 0 | 237.9 |
| Open-Skydive | 171 | 257 | 128 | **96** | **62** | 742 | 306 | 307 | 40 | 14 | 636 | 189 | 0 | 226.8 |
| Freefall | 163 | 241 | 0 | 10 | 0 | 450 | 627 | 285 | 132 | 2 | 469 | 226 | 0 | 200.4 |
| GUI-Owl-1.5 | 156 | 39 | 184 | 0 | 0 | 43 | 14 | 170 | 0 | 7 | 192 | 0 | 0 | 61.9 |
| OpenCUA | 45 | 86 | 127 | 0 | 0 | 58 | 10 | 32 | 0 | 0 | 70 | 3 | 0 | 33.2 |

</details>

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

## Installation

### Download Release

Get the latest build from [GitHub Releases](https://github.com/YuyanYYt/AirCue/releases/latest) (**macOS 14.0 Sonoma+**, **Apple Silicon**):

- **Disk Image (Recommended)**: Download `AirCue-v0.6.2-macos-arm64.dmg` and drag `AirCue.app` into `Applications`.
- **Archive**: Download `AirCue-v0.6.2-macos-arm64.zip`, unzip, and move `AirCue.app` to `/Applications`.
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

## Model Configuration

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

## Architecture

| Layer | Technologies | Responsibilities |
| :--- | :--- | :--- |
| **Native UI** | Swift 5 · SwiftUI · AppKit · QuartzCore | Menu-bar accessory app, 60/120fps virtual cursor, click-through overlay & notes |
| **Capture & Audio** | ScreenCaptureKit · AVAudioEngine · Vision | 14px-aligned frame capture, VAD, typing-noise holdoff & screen-lock mute |
| **Transport** | LiveKitWebRTC · URLSessionWebSocket | WebRTC Live, Realtime WebSocket, OpenAI Chat & Responses SSE |
| **Execution & Memory** | SharedKVMemory · ActionFeedback · DualBrain | Append-only KV prefix sharing, crosshair self-correction & on-demand reflection |
| **Safety Kernel** | Rust (`Core/src/lib.rs`, `libcptdive_core`) | `< 1 ms` action validation, drawing DSL parsing & two-tier risk gating |
| **Local Storage** | JSON (`0600`) · SQLite WAL · JSONL | Local profile & key isolation, redacted history & 2 GB rolling logs |

---

## Build from Source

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

---

## Acknowledgments

- Thanks to the **MiG Lab at Nanjing University ([MiG-NJU / MiniSkydive](https://github.com/MiG-NJU/MiniSkydive))** for open-sourcing [**Skydive-Arena**](https://github.com/MiG-NJU/MiniSkydive/blob/main/skydive-arena/README.md) and publishing their technical report, providing a rigorous quantitative benchmark for real-time desktop agents.

## License

Dual-licensed under **MIT** or **Apache License, Version 2.0** (`MIT OR Apache-2.0`):

- [MIT License](LICENSE-MIT)
- [Apache License, Version 2.0](LICENSE-APACHE)
