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
    <img src="https://img.shields.io/badge/macOS-v0.7.1-007AFF?style=flat-square&logo=apple&logoColor=white" alt="macOS Release v0.7.1" />
  </a>
  <a href="#android-preview">
    <img src="https://img.shields.io/badge/Android-v0.1.0-3DDC84?style=flat-square&logo=android&logoColor=white" alt="Android Release v0.1.0" />
  </a>
  <img src="https://img.shields.io/badge/Platforms-macOS%2014%2B%20%7C%20Android%2011--16-1D1D1F?style=flat-square" alt="macOS 14+ and Android 11-16" />
  <img src="https://img.shields.io/badge/Stack-Swift%2FRust%20%7C%20Kotlin%2FCompose-F05138?style=flat-square" alt="Swift/Rust and Kotlin/Compose" />
  <a href="#benchmarks-skydive-arena">
    <img src="https://img.shields.io/badge/Skydive--Arena%20Core%205-855.2-34C759?style=flat-square" alt="Skydive-Arena Core 5: 855.2" />
  </a>
  <a href="#license">
    <img src="https://img.shields.io/badge/License-Apache--2.0-blue?style=flat-square" alt="License: Apache-2.0" />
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

**AirCue** is an open multimodal voice and screen-control agent available on both **macOS** (`v0.7.1`) and **Android** (latest preview `android-v0.1.1-preview.1` · stable `android-v0.1.0`). Speak naturally and AirCue observes your screen, plans actions, and performs taps/clicks, typing, scrolling, continuous moving-target tracking, multi-step workflows, or unified click-and-annotate visual collaboration—while staying interruptible at any moment.

Both clients share an open, pluggable model design. On macOS, AirCue supports **official ChatGPT Subscription OAuth** alongside OpenAI-compatible vision APIs, freely paired with WebRTC audio/video, Realtime WebSockets, or domestic/system streaming ASR (Doubao Ark, Bailian Realtime, Apple Speech). All profiles, subscription credentials, and API keys remain strictly local (`0600` files on macOS, `AES-256-GCM` encryption on Android).

## Supported Platforms

| Platform | Version | Requirements | Stack | Download & Guide |
| :--- | :--- | :--- | :--- | :--- |
| **macOS Desktop** | `v0.7.1` (`main`) | macOS 14+ · Apple Silicon | Swift 5 · AppKit · Rust | [GitHub Releases](https://github.com/YuyanYYt/AirCue/releases/latest) · [Setup](#macos-installation) |
| **Android Mobile** (Latest Preview) | `android-v0.1.1-preview.1` (Stable `android-v0.1.0`) | Android 11–16 (HarmonyOS 4.x / EMUI; no NEXT 5.0+) | Kotlin · Jetpack Compose · AccessibilityService | [Direct APK](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.1-preview.1/AirCue-Android-v0.1.1-preview.1.apk) · [Setup](#android-preview) |

---

## Features

### macOS Desktop (`v0.7.1`)

#### Full-Duplex Multimodal Live & Unified Click-and-Annotate Collaboration (New in `v0.7.1`)
- **OpenAI `gpt-live-1.2` WebRTC + 24kHz WS Support (Zero New Config UI)**: Native `/v1/live/sessions` JSON SDP negotiation, on-demand IDR keyframe policy, 0/2/10 Hz privacy video gate with NV12 black-frame IDR flush, single-flight WebRTC→24kHz WS PCM16LE fallback, `"store": false` ZDR, `ResponsesWebSocketClient`, and unified `<1ms` local stop/subtitle pre-routing.
- **Normal-Mode Unified Click-and-Circle Annotations**: Freely combine desktop actions and `annotate` / `clear_annotations` visual overlays in normal mode without switching into read-only guide mode; backed by `AnnotationStore` (`6s/20s/60s` visual TTL, monotonic `m1..` dialog references, zero-text geometric manifests) and off-main-thread 80ms single-window tracking.
- **Real-Time Adaptive Bubble Contrast & Natural-Language Subtitle Control**: Live dark/light backdrop sampling automatically adapts bubble contrast as windows change behind it; move, resize, or recolor subtitles naturally (including persistent preferences such as `"以后都用自动配色"`), with `+12pt` circle avoidance and OBS `.readOnly` recording visibility.
- **Speak-While-Acting, Compound Delegation & Cross-Turn Send Integrity**: Preserves L1 early app pre-launch and 0ms entity `nativeSearch`, prevents compound utterances from being truncated by single-shot `activate` or polluted by concatenated queries, handles same-site browser login redirects and Spotlight/WeChat typing smoothly, separates same-turn anti-double-send from fresh cross-turn repeat sends, and fixes isolated-window `SC.underlay` capture for 1:1 zero-offset coordinates.

#### Official GPT Subscription Auth & Decoupled Streaming ASR
- **Native Sign-in-with-ChatGPT OAuth 2.0 Engine**: Zero-dependency PKCE + dynamic client registration + loopback callback server + native `Security.framework` RS256 JWKS verification + cross-process `flock` single-flight refresh, hard-pinned to `https://auth.openai.com` and `https://api.openai.com/v1/responses` with isolated `0600` local storage.
- **Dual-Cloud Pairing & 5-Layer Weekly Quota Firewall**: Pair GPT Subscription vision (or WebRTC + GPT Subscription grounding) with independent Doubao Ark ASR, Bailian Realtime, custom WebSockets, or Apple Speech; subscription mode automatically suppresses background distillation, speculative reflection, remote parked arbitration, and silent paid API-key failover.

#### Real-Time Voice, Continuous Tracking & Interruption Control
- **Full-Duplex Live Interaction & 0ms Streaming Semantic Release**: Supports WebRTC audio/video, Realtime WebSocket streams, and non-Live early-split streaming ASR with conditional waits; new speech or release intents immediately freeze undispatched actions and release held inputs (`⌃⌥ Space` for mid-run text steering, `Esc` for global kill switch).
- **Generalized Continuous Visual Tracking (`VisualTargetTracker`)**: 20Hz local multi-scale tracking for moving targets with high-occlusion tolerance, immutable templates, independent hold-release watchdogs, and zero task-specific hardcoding.
- **Typing-Noise & Screen-Lock Audio Guard**: Suppresses idle mechanical keyboard noise (`1.25 s` holdoff) without cutting off active speech—injecting zeroed silence frames so ASR trailing-silence clocks and WebSocket keepalives stay healthy—and auto-mutes on macOS screen lock.

#### Precision Visual Grounding, Opaque-AX Support & State Integrity
- **14px-Aligned Capture, Dual Coordinate Spaces & Recording-Visible Pure Capture**: Aligns captures to 14-pixel multiples, supports `0..1000` normalized and native `W×H` pixel coordinates (auto-selected for DeepSeek V4+), and keeps overlays visible in screen recordings/sharing while excluding them cleanly from AirCue's own vision captures.
- **Opaque Zero-AX Visual Caret Gate**: Uses native 1:1 ROI caret/edit-state verification with one-shot input licenses and strict draft-vs-send separation for custom-drawn apps (such as WeChat) that expose zero Accessibility content controls.
- **Voice-Onset Temporal Keyframe Recall**: Buffers scene-deduplicated keyframes in pure RAM while listening and aligns up to 5 relative frames (`-2` to `+2`) to the zero-RTT acoustic voice-onset timestamp—purging immediately on screen lock or password-vault focus.
- **Homophone Contact Guard & Precision Execution Kernel**: Combines visible-text caching with phonetic matching to prevent redundant searches for visible homophone contacts; decouples action effects from task progress, emits `[NOT_EXECUTED]` micro-batch tail drop receipts, arms pre-dispatch `[UNSETTLED]` state locks, pre-glides the virtual cursor (`peekEarlyClick`) with off-main AX pre-warming, and tracks unified Chat/DeepSeek/Responses SSE `TokenUsage`.

#### Local Safety Kernel & Screen Guide
- **Sub-Millisecond Rust Policy Engine & Two-Layer Redaction Firewall**: Validates action schemas and enforces two-tier irreversible risk gating (`< 1 ms`) against password managers, destructive shell commands, payments, and deletions; Layer A redacts structured secrets (JWT / GitHub / Slack / OAuth) without false positives on ordinary IDs, while Layer B redacts spoken credentials in logs/persistence only.
- **Read-Only Screen Guide & Floating Notes**: Click-through transparent overlay with a cleanly separated guide prompt (keeping the execution prompt byte-identical), dynamically measured HUD typography, and persistent frosted-glass notes.

### Android Mobile (Latest Preview `android-v0.1.1-preview.1`)

- **ChatGPT Subscription (SIWC) & Proactive App Routing**: Native OAuth 2.0 + PKCE + Keystore `AES-256-GCM` credential storage, `reasoning: {"effort": "none"}`, `service_tier: "priority"`, `respond_json` unwrapping, non-overwriting saved provider slots, and implicit-intent app selection (e.g. picking a maps app for navigation goals).
- **10-Sector macOS `v0.6.7` Parity Fixes**: 5-state `Action.Done` validation, bounded `planStep`/capture retries, `t4` capture/A11y latency optimizations & split timing, `t2.asr_partial` onset fix, `earlyClause` irreversible/polite stop guards, dictation protection + `ttsInterruptSeq`, dynamic audio route monitoring, A16 projection crash fixes, A09 clipboard hash guards, IME-aware floating pill, and `DEFAULT_MAX_STEPS = 50`.

- **Fast Accessibility Execution**: Measured on Redmi K60 Ultra (HyperOS OS3.0): `t4.a11y_tree` `4.8–26 ms` and `t5` dispatch `13.2–25.2 ms`, with honest end-of-list detection to prevent rubber-band scroll loops.
- **Compact Draggable Floating Pill**: Single-row status dot, one-line reply bubble, and a single button (**Stop** while running / **Hide** when idle without killing the app or unbinding Accessibility).
- **Persistent Mute & Flexible Model Combos**: Toggle TTS mute, read-only annotations, and floating pill visibility from `控制台`; supports Shared Realtime, Realtime Voice + Separate Vision, and ASR + Vision with `0..1000` or native `W×H` pixel coordinates.
- **Local Key Encryption & Privacy Guards**: Write-only API keys encrypted locally with `AES-256-GCM`; automatic hard-mute and cache purge on banking, payment, password-manager, lock-screen, and `FLAG_SECURE` screens, plus cross-newline secret detection.

---

## Benchmarks (Skydive-Arena)

> **Scope note**: The Skydive-Arena benchmark results below evaluate the **macOS desktop architecture (`v0.6.3`–`v0.7.1`)**. See [Android Release](#android-preview) for on-device Android details.

### Benchmark Attribution

Evaluations use [**Skydive-Arena**](https://github.com/MiG-NJU/MiniSkydive/blob/main/skydive-arena/README.md), an open real-time human-agent desktop collaboration benchmark created by the **MiG Lab at Nanjing University ([MiG-NJU / MiniSkydive](https://github.com/MiG-NJU/MiniSkydive))** in [*MiniSkydive: Exploring Open-Source Full-Duplex Agents for Real-Time Computer Use and Interaction* (arXiv:2612.35593)](https://arxiv.org/pdf/2612.35593) ([try online on Hugging Face Spaces](https://huggingface.co/spaces/lxysl/skydive-arena)).

Unlike offline desktop benchmarks that pause the world during inference, Skydive-Arena drives continuous animations and audio streams on a **non-blocking world clock** across **5 capability dimensions and 13 interactive tasks**, using a unified black-box screen+audio / mouse+keyboard interface with programmatic 1,000-point scoring.

> **Methodology Notes**:
> 1. Published leaderboard baselines for MiniSkydive, Baseline CUA, Open-Skydive, and Freefall all share `DeepSeek-V4.1-Flash` as the vision backbone. AirCue was evaluated on the same vision backbone through a strict black-box, zero-task-hardcoding 1:1 parity runner mirroring AirCue's real-app architecture, with all scores exported directly from Skydive-Arena's official report screen.
> 2. Evaluations cover 5 core tasks—**`B1 That`**, **`C1 Stop`**, **`C2 Studio`**, **`E2 Desk`**, and **`E3 Mask` (continuous moving-target tracking & privacy guard)**.

---

### 1. AirCue Version Evolution: Score Gains & Token Reduction (3-Task Regression, `DeepSeek-V4.1-Flash`)

Holding the vision model fixed (`DeepSeek-V4.1-Flash`), evolving AirCue on the **`C1 / C2 / E2` 3-task regression suite** from `v0.5` through `v0.6.3` to `v0.7.1` simultaneously multiplies task accuracy while cutting token usage and wall-clock time:

- **3-Task Average Score**: `293.7` → `807.0` (`v0.6.3`) → **`887.3`** (`v0.7.1`, **`3.02×`** vs baseline)
- **Vision Model Token Reduction**: `5.06M` → **`1.85M`** (**`-63.4%`**, with `49.3%` Shared-KV prefix cache hit rate)
- **Total Token Reduction (incl. Realtime Voice Channel)**: `5.06M` → **`2.72M`** (**`-46.2%`** net vs `v0.5`, `-16.6%` vs `v0.6.1` Omni)
- **Tokens per Score Point**: `17.2k` → **`3.4k`** (**`-80.4%`**); total wall-clock time cut from `1007.7 s` to **`628.0 s` (`-37.7%`)**

<p align="center">
  <img src="docs/assets/benchmark-evolution.png" width="100%" alt="AirCue Version Evolution and Token Reduction on Skydive-Arena" />
</p>

| AirCue Version | C1 Stop | C2 Studio | E2 Desk | **3-Task Avg ↑** | Vision Tokens (Reduction) | **Total Tokens (Reduction) ↓** | Total Wall Time |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| AirCue v0.5 (Initial Baseline · ASR) | 541 | 201 | 139 | 293.7 | `5.06M` (baseline) | `5.06M` (baseline) | `1007.7 s` (baseline) |
| AirCue v0.6.1 (Single-Channel ASR · KV Delta) | 295 | 41 | 128 | 154.7 | `2.39M` (**-52.6%**) | `2.39M` (**-52.6%**) | `1076.0 s` (+6.8%) |
| AirCue v0.6.1 (Dual-Channel Omni) | 549 | 288 | 358 | 398.3 | `2.52M` (**-50.2%**) | `3.27M` (**-35.4%**) | `890.2 s` (-11.7%) |
| AirCue v0.6.3 | 747 | 802 | 872 | 807.0 (2.75×) | `1.85M` (-63.4%) | `2.72M` (-46.2%) | `676.7 s` (-32.8%) |
| AirCue v0.6.7 | 747 | 852 | 893 | 830.7 (2.83×) | Shared-KV delta | Dual-channel parity | `628.0 s` (-37.7%) |
| **AirCue v0.7.1 (Current)** | **837** | **864** | **961** | **887.3** (**3.02×**) | Shared-KV delta | Dual-channel parity | Low-latency parity |

> **`B1 That` & `E3 Mask` highlights (`DeepSeek-V4.1-Flash` + `qwen3.8-omni-flash-realtime`)**:
> - **`B1 That`**: Voice-onset temporal recall reached **`987`** on 1:1 parity (`7.48×` over `132` without temporal recall; 5/5 levels passed: L1 `991` / L2 `992` / L3 `990` / L4 `977` / L5 `987`).
> - **`E3 Mask`**: Using AirCue's general-purpose 20Hz `VisualTargetTracker` and 0ms streaming semantic release (zero task-specific hardcoding), 1:1 parity reached **`627`** (`2.26×` MiniSkydive's `277` and **`78.5%`** of proprietary Skydive's `799`).

---

### 2. Comparison Against Skydive & Open-Source Desktop Agent Projects (Core 5 Tasks incl. `E3 Mask`)

On the shared `DeepSeek-V4.1-Flash` backbone, **AirCue v0.7.1** reaches **`855.2`** across the five core tasks (`B1 / C1 / C2 / E2 / E3`)—ranking **#1 among listed open-source desktop agents**, ahead of **MiniSkydive (`620.0`, `+235.2`)**, **Baseline CUA (`474.8`)**, **Open-Skydive (`400.2`)**, and **Freefall (`354.4`)**. AirCue leads open-source methods on **4 of 5 core tasks**: **`B1 That` (`987`)**, **`C1 Stop` (`837`)**, **`E2 Desk` (`961`)**, and **`E3 Mask` (`627`)**.

| Project | Category | Vision Backbone | B1 That | C1 Stop | C2 Studio | E2 Desk | E3 Mask | **5-Task Avg ↑** |
| :--- | :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| *Skydive* | *Proprietary Reference* | *Closed* | *994* | *972* | *938* | *989* | *799* | *938.4* |
| **AirCue v0.7.1 (Ours)** | **Open Native macOS Agent** | `DeepSeek-V4.1-Flash` | **987** | **837** | 864 | **961** | **627** | **855.2** |
| **MiniSkydive** | Open Full-Duplex Agent (MiG-NJU) | `DeepSeek-V4.1-Flash` | 330 | 680 | **889** | 924 | 277 | **620.0** |
| Baseline CUA | Slow-Thinking CUA | `DeepSeek-V4.1-Flash` | 130 | 347 | 841 | 847 | 209 | 474.8 |
| Open-Skydive | Open Real-Time Agent | `DeepSeek-V4.1-Flash` | 128 | 742 | 306 | 636 | 189 | 400.2 |
| Freefall | Open Real-Time Agent | `DeepSeek-V4.1-Flash` | 0 | 450 | 627 | 469 | 226 | 354.4 |
| GUI-Owl-1.5 | Open GUI Agent | `GUI-Owl-1.5-32B` | 184 | 43 | 14 | 192 | 0 | 86.6 |
| OpenCUA | Open GUI Agent | `OpenCUA-72B` | 127 | 58 | 10 | 70 | 3 | 53.6 |

> Long-horizon memory tasks have also been evaluated: **`D1 Courier` reached `528`** (`3.24×` over `v0.5`'s `163`, ahead of Open-Skydive `307` and Freefall `285`) and **`D2 Festival` reached `345`** (`9.86×` over `v0.5`'s `35`, ahead of Open-Skydive `40` and Freefall `132`), bringing the 7-task evaluated average to **`735.6`**. The remaining 6 tasks will be published once evaluated.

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

- **Disk Image (Recommended)**: Download `AirCue-v0.7.1-macos-arm64.dmg` and drag `AirCue.app` into `Applications`.
- **Archive**: Download `AirCue-v0.7.1-macos-arm64.zip`, unzip, and move `AirCue.app` to `/Applications`.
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

- **Auth Mode (Vision / Dedicated Grounding)**: Switch cleanly between **`API`** and **`GPT Subscription`** (official browser OAuth), freely paired with Doubao Ark ASR, Bailian Realtime/WebRTC, custom WebSockets, or Apple Speech.
- **Coordinate Space**: Choose `0..1000` normalized coordinates (e.g., Doubao / Qwen / OpenAI) or native `W×H` image pixels (e.g., DeepSeek V4+ / GLM) per visual provider.
- **Shortcuts**: `⌥ Space` toggles continuous listening (hold `> 0.5 s` in ASR mode for push-to-talk); `⌃⌥ Space` opens the mid-run text steering bar; `Esc` stops execution immediately.
- **Status & Subscription CLI**: Run `/Applications/AirCue.app/Contents/MacOS/AirCue --status` to inspect active configuration and permissions, or use `--chatgpt-login` / `--chatgpt-status` / `--chatgpt-logout` to manage official GPT subscription auth.

---

<a id="android-preview"></a>

## Android Release

> **Release notice**: Latest preview **`android-v0.1.1-preview.1`** (Debug-signed preview APK, `versionCode=2`, `30` suites / `314` tests passing) is published from [`feat/android-aircue`](https://github.com/YuyanYYt/AirCue/tree/feat/android-aircue) (commit `18bb30f`). Stable `android-v0.1.0` (commit `93cb507`, `debuggable=false`) remains available below, while macOS `v0.7.1` stays GitHub `Latest`.

- **Latest preview release (`android-v0.1.1-preview.1`)**:
  - Release page: [AirCue Android v0.1.1-preview.1](https://github.com/YuyanYYt/AirCue/releases/tag/android-v0.1.1-preview.1)
  - Direct APK download: [AirCue-Android-v0.1.1-preview.1.apk](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.1-preview.1/AirCue-Android-v0.1.1-preview.1.apk) (`30,882,587` bytes, ~`29.5 MB`)
  - Checksum file: [AirCue-Android-v0.1.1-preview.1.apk.sha256](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.1-preview.1/AirCue-Android-v0.1.1-preview.1.apk.sha256)
  - SHA-256: `e00db5bb300afaac29cc921cecf310b12a03268da0e81a4f3fd3e0f3a17c762e`
- **Stable release (`android-v0.1.0`)**:
  - Release page: [AirCue Android v0.1.0](https://github.com/YuyanYYt/AirCue/releases/tag/android-v0.1.0)
  - Direct APK download: [AirCue-Android-v0.1.0.apk](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.0/AirCue-Android-v0.1.0.apk) (`21,298,182` bytes, ~`20.3 MB`)
  - Checksum file: [AirCue-Android-v0.1.0.apk.sha256](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.0/AirCue-Android-v0.1.0.apk.sha256)
  - SHA-256: `5211dc4ff1a64b6518d08d729992c478ee191f59577f48162d2c70105f21668d`
- **Requirements**: **Android 11–16** (`minSdk=30`, `targetSdk=35`). HarmonyOS 4.x / EMUI supported; **HarmonyOS NEXT 5.0+ is not supported**.
- **Install**: Download directly on-device (on Android 13+, unlock sideloaded Accessibility via **App info → ⋮ → Allow restricted settings**), or verify and install via ADB:

```bash
shasum -a 256 -c AirCue-Android-v0.1.1-preview.1.apk.sha256
adb install -r AirCue-Android-v0.1.1-preview.1.apk
```

- **Permissions (`权限` tab)**: Enable **Notifications**, **Microphone**, **Display over other apps**, **Accessibility Service (required)**, and set **Battery** to Unrestricted (**MediaProjection** is single-use per session). On Xiaomi/HyperOS, OPPO, vivo, Huawei, and Samsung, lock AirCue in Recents and enable Autostart / Lock-screen whitelist to prevent Accessibility from being force-stopped by OEM cleaners. Reinstalling an APK resets Accessibility once.
- **Model Setup (`模型方案` tab)**: Supports `Omni / Realtime 共用`, `Realtime 语音 + 独立视觉`, and `ASR + 兼容视觉模型`, with built-in presets for DeepSeek V4, Bailian Qwen-VL, Volcengine Doubao, Zhipu GLM, OpenAI, and local Ollama (`http://127.0.0.1:11434/v1`). Match coordinates (`0..1000` vs native `W×H` pixels) if taps are offset. API keys are write-only and encrypted locally with AES-256-GCM.
- **Controls & Floating Pill**: Toggle **Guide Annotations**, **Floating Control Bar**, and persistent **Mute** (TTS off while keeping bubble replies active) from `控制台`. The draggable single-row pill shows a status dot, one-line reply bubble, and a single button (**Stop** while active / **Hide** when idle without killing the app or unbinding Accessibility). See [Android guide](docs/ANDROID.md) for the full Chinese walkthrough.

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
Scripts/test-core.sh --wave8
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

AirCue is licensed under the [Apache License, Version 2.0](LICENSE). Third-party components remain under their respective licenses.
