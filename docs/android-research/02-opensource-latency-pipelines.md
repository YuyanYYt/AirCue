# 开源语音操控手机 / Android GUI Agent 时间链路（Latency Pipeline）深度调研

> **调研范围**：`MiG-NJU/MiniSkydive`（Android APK 与 ADB 双模式源码深挖）+ 10 类代表性开源手机/GUI Agent 项目横向对比 + AirCue macOS 实测基线对标 + T0→T10 端到端阶段拆解 + ADB vs 纯端侧 APK 差距量化 + AirCue Android APK 目标延迟预算（P50/P90）与工程踩坑清单。
>
> **数据口径标签（严格区分，禁止混用或编造）**：
> - **`[论文/官方报告]`**：来自项目 arXiv 论文、官方 GitHub README 或 `docs/BENCHMARK.md` 的公开评测值；
> - **`[源码硬编码]`**：直接从项目 GitHub 仓库源码（或本仓库文档/源码）读取的超时、休眠、窗口与阈值常量；
> - **`[实测/估算区间]`**：来自社区公开实测基准或工程测算的参考区间，非本项目真机测量值。

---

## 一、核心结论速览

1. **端侧 APK 相比 ADB 外接方案的根本优势不在“模型更快”，而在“消除了每步 0.8–5.5 秒的无意义 I/O 与盲目 sleep”**：
   - `adb shell screencap` + `pull`（或 `exec-out` PNG）通常消耗 `600–2100 ms`（`[实测/估算区间]`），且多数 ADB 开源项目还叠加了 `0.5 s`–`5.0 s` 的盲目 `time.sleep`；而纯端侧 `MediaProjection`（`30–100 ms`）或 `AccessibilityService.takeScreenshot()`（AOSP 常量 `333 ms` 节流/~3Hz，部分旧/定制构建可达 `1000 ms`/1Hz；单帧典型 `50–250 ms` `[实测/估算区间]`）叠加 `dispatchGesture`（`5–40 ms` `[实测/估算区间]`）与事件驱动 `IdleWaiter`（参考 `OpenPhoneUse`），可将端侧感知+执行+等待压至 **`150–450 ms`**。
2. **在“全双工语音操控”赛道，开源项目已分化出两条截然不同的路线**：
   - **路线 A（端侧离线 VAD/ASR + 快慢双脑 HTTP VLM，代表：`MiG-NJU/MiniSkydive` APK）**：免配 ASR Key、内置 `Silero VAD + SenseVoice-Small int8`，但当前 Android APK 仍为“分段非流式 ASR + 固定 `delay()` Settle + 无 A11y 树纯视觉 + 每步重建 `takeScreenshot`”。
   - **路线 B（端侧 A11y 树 + 事件驱动 Settle + 按需视觉 + 可选 Live 音频，代表：`joungminsung/OpenPhoneUse`）**：工程完成度最高的纯端侧开源 Android Agent，内置 `StepTimings` 分段打点、`IdleWaiter` 事件驱动稳定等待、`MAX_NODES = 3000` 节点预算、`VOICE_COMMUNICATION` + `AcousticEchoCanceler` 的 `LiveAudio`。
   - **AirCue Android 版的差异化机会**：融合 AirCue macOS 版已在 Skydive-Arena 核心 4 题取得开源第一（均分 `818.5`，`B1 That = 853`，`C1 Stop = 747`）的核心机制——**流式 Partial Barge-In（`< 200 ms` 急停）+ `VoiceOnsetTimeline`（开口前后关键帧回溯）+ 共享不可变前缀 KV + 红十字落点标定 + L0 零延迟直达 + Rust 理念零依赖严格安全内核 + `IdleWaiter` 事件驱动 Settle**，目标将单步稳态 P50 控制在 **`~1.1–1.4 s`**。

---

## 二、`MiG-NJU/MiniSkydive` Android 侧深度拆解

仓库：`https://github.com/MiG-NJU/MiniSkydive` · 论文：[*MiniSkydive: Exploring Open-Source Full-Duplex Agents for Real-Time Computer Use and Interaction* (`arXiv:2612.35593`)](https://arxiv.org/pdf/2612.35593)

### 2.1 双模式架构：PC ADB 桥接 vs 独立 `MiniSkydive-Android.apk`

| 维度 | 方式一：独立 APK（`android/`，`v0.2.1`） | 方式二：PC ADB 桥接（`start_phone.sh` + `android_executor.py`） |
| :--- | :--- | :--- |
| **定位与依赖** | Android 11+ (`minSdk 30`, `compileSdk/targetSdk 34`, `arm64-v8a`)；**无需电脑、ADB、Root 或 GMS** | PC 跑 Python `skydive-agent serve --target android --live --port 8790` + USB/Wi-Fi `adb` |
| **通信机制** | **无 Companion 网关**；APK 内 `OkHttpClient` 直接以 SSE 流式请求 OpenAI 兼容 `/v1/chat/completions`；语音默认全端侧离线 | `start_phone.sh` 启本地 HTTP/WebUI 控制台（`http://127.0.0.1:8790/console`），PC 与手机间走 `subprocess` 调 `adb` 命令行（无常驻手机端 APK） |
| **音频/VAD/ASR** | APK 打包 `sherpa-onnx-static-link-onnxruntime-2.0.4.aar` + `silero_vad.onnx` + `sensevoice/model.int8.onnx`（`noCompress 'onnx'`）；可选切换 `remote` HTTP `/v1/audio/transcriptions` | PC 端 CPU 跑 `Silero ONNX` + 本地 `SenseVoice-Small int8`（`config.toml`）；支持 `openai_realtime` / `gemini_live` 双向 WS |
| **屏幕采集** | **`AccessibilityService.takeScreenshot(Display.DEFAULT_DISPLAY)`**（API 30+，**未使用 `MediaProjection`**），隐藏悬浮窗后 `delay(28L)` 再截图 | **`adb exec-out screencap -p`**（回退 `adb shell screencap -p` + CRLF 修复），`timeout=8.0s` |
| **UI 树感知** | **未提取 A11y 控件树用于决策**（纯视觉截图；仅 `injectText`/`enter` 时查 `rootInActiveWindow` 找可编辑节点） | **无 A11y 树**（纯视觉截图） |
| **动作执行** | `dispatchGesture`（点击/双击/长按/拖拽/滑动/画线）+ `performGlobalAction` + `ACTION_SET_TEXT`（回退剪贴板 `ACTION_PASTE`）+ `pm.getLaunchIntentForPackage` 直启 | `adb shell input tap/swipe/motionevent/keyevent/keycombination` + `monkey -p <pkg> -c LAUNCHER 1` + `ADBKeyboard` / `cmd clipboard set text && keyevent 279` |
| **悬浮与标注** | `FloatingCompanionService`（`foregroundServiceType="microphone"`）+ `SYSTEM_ALERT_WINDOW` + `InkOverlayView` 画笔标注（`pen/circle/ellipse/clear`） | PC 端 `/console` 投屏或桌面客户端 Live Phone Mirror；画笔渲染在 PC 端覆盖层 |
| **坐标映射** | `CoordinateMapper.toPhysical`：默认 `"pixel"` 按 `(x/frameW) * (physW-1)` 映射到物理像素，支持宽高比不一致时自动翻转横竖屏；滚动限制在安全内框 `12%–88% W` / `15%–85% H` 防触发边缘返回 | 同逻辑（`AndroidExecutor.map_coords`），同样支持 `pixel` 与 `0..1000` 并缓存 `_DEVICE_DIMENSIONS[serial]` 自动翻转 |

> **关键发现**：`MiniSkydive` 的 `start_phone.sh` **并不是**用来驱动 `MiniSkydive-Android.apk` 的伴生通信脚本——仓库里两条路线完全独立：APK 版为 100% 端侧自治（`SkydiveMobileBrain.kt`），`start_phone.sh` 则是桌面 Python Agent 的 ADB 手机控制目标（`SKYDIVE_TARGET="android"`）。

### 2.2 `MiniSkydive` Android APK 全链路源码硬编码时序拆解（`[源码硬编码]`）

| 模块/文件 | 关键参数 / 行为 | 数值 | 对时间链路的影响 |
| :--- | :--- | :---: | :--- |
| `VoiceInputController.kt` | `AudioRecord` 采样率 / 声源 | `16 kHz`, `VOICE_RECOGNITION` | **未用 `VOICE_COMMUNICATION` 且不切 `MODE_IN_COMMUNICATION`**，外放视频不变听筒；显式挂硬件 `AcousticEchoCanceler` + `NoiseSuppressor` |
| `VoiceInputController.kt` | 窗口大小 / 全零隐私静音重开阈值 | `512` 样本（`32 ms`） / 连续 `120` 窗（`~3.84 s`） | 解决 Android 10+ 通话/视频 App 抢占麦克风后的静默返零问题；读错 `12` 次触发退避重开（`350 ms → 2500 ms`） |
| `VoiceInputController.kt` | 媒体/TTS 播报期 Barge-in 门限 | 空闲 `-44 dBFS` / 媒体 `-30 dBFS` / TTS `-27 dBFS`；需连续 `7` 窗（**`~224 ms`**） | 防扬声器视频/TTS 回声自触发；满足 7 窗即调用 `onSpeechStart()` 立即取消在途任务 |
| `LocalSpeechEngine.kt` | Silero VAD 阈值 / 尾静音 / 最短语音 / 最长段 | `0.58` / **`400 ms`** / `180 ms` / `8.0 s` | **端到端语音停顿即付出 ≥400 ms 等待**，且 `SenseVoice` 为 **OfflineRecognizer（非流式）**，只有 VAD 切段完毕才整段解码 |
| `SkydiveMobileBrain.kt` | 提前启动（`earlyActionOnPartial`） | 仅针对 `打开/启动/返回/回桌面/往下滑` 等前缀，长度 `>= 4` | ⚠️ `LocalSpeechEngine` 实际无 partial 输出，该优化主要留给未来流式 ASR；打断调用 `transport.cancelActiveCall()` 声明目标 `<5 ms` |
| `MiniSkydiveAccessibilityService.kt` | 截屏前隐藏悬浮窗 + 截屏超时 | `delay(28L)` + `withTimeoutOrNull(2500L)` | 避免浮窗自入帧（替代 macOS `sharingType = .none`），每次截屏至少多出 `28 ms` + 1 次 `HardwareBuffer → ARGB_8888` 软件拷贝 |
| `MiniSkydiveAccessibilityService.kt` | 图像缩放与 JPEG 质量 | `maxEdge = 1280`, `jpegQuality = 62`（红十字回写 `65`） | `annotateCrosshairOnJpeg` 对 JPEG **二次解码+重编码**（增加额外 CPU/内存开销，理想做法是在缩放后缩放前软件 Bitmap 上直接叠绘） |
| `MiniSkydiveAccessibilityService.kt` | `dispatchGesture` 时长 / 超时 | 点击 `55 ms`、双击 `45+60+45 ms`（start `0/105`）、长按 `650 ms`、拖拽 `280 ms`、滚动 `280 ms`、手势超时 `2500 ms` | 全部经 `suspendCancellableCoroutine` 异步回调返回 |
| `SkydiveMobileBrain.kt` | 动作后固定盲目 `delay()` | 点击→输入 **`300 ms`** / 点击 **`320 ms`** / 输入→回车 **`160 ms`** / 输入 **`240 ms`** / 启动 App **`1300 ms`** / 拖拽·滚动·按键 **`420 ms`** | **固定硬编码 sleep**，不做 UI 稳定检测；连续相同动作 ≥2 次触发慢反思 |
| `SkydiveMobileBrain.kt` | 快慢脑突发步数上限 | `MAX_FAST_BURST = 6`（桌面 `config.toml` 为 `12`） | 快动作每 6 步或 `escalate` / `done` 触发一次 `SLOW_REFLECT`（再截 1 次屏 + 1 次 LLM 调用） |
| `OpenAICompatibleClient.kt` | OkHttp 超时 / `max_tokens` | `connect 12 s` / `read 65 s` / `write 25 s` / fast `512` tok | 无 WS Realtime 客户端、无显式 Prompt Cache 优化、默认 `temperature=0.1`、**未显式关闭模型 `thinking` 参数** |
| `ConversationMemory.kt` | 滚动上下文 / 保留图片数 | `maxTurnsBeforeCompaction = 28` / `keepRecentImages = 6` | 规则压缩去旧图（**零额外 LLM 摘要调用**），但会直接 `removeAt(0)`，容易破坏长前缀 KV 缓存命中 |

### 2.3 `MiniSkydive` 桌面端参数与论文延迟预算（对比 Android）

- **`config.toml`（桌面端 `[源码硬编码]`）**：
  - `vad`: `silero_threshold = 0.50`, `start_ms = 90`, `hangover_ms = 300`, `streaming_partial = true`, `partial_min_ms = 300`, `partial_interval_ms = 250`（**比 Android APK 的 `400 ms` 尾静音与无 partial 快一整拍**）；
  - `agent`: `post_action_settle_ms = 180`, `post_action_fresh_timeout_ms = 400`, `proactive_screen_watch = true`, `watch_min_interval_s = 0.6`, `active_stream_min_interval_s = 0.12`, `think_frame_interval_ms = 220`, `watch_max_edge = 1280`, `jpeg_quality = 60`, `fast_burst_max_steps = 12`；
  - `context`: `max_tokens = 131072`, `evict_high_ratio = 0.90`, `rollover_idle_ratio = 0.85`, `evict_target_ratio = 0.50`, `image_token_estimate = 900`（规则式去旧图压缩 + 异步 `post_action` 慢反思，**不阻塞实时语音交互**）。
- **论文与官方 README 公开指标（`[论文/官方报告]`）**：
  - `OmniInteract` 流式多模态交互平均响应延迟：**MiniSkydive `865 ms`** vs `MiniCPM-o 4.5` `897 ms` vs `Freefall` `977 ms` vs `Open-Skydive` `1,001 ms` vs `Baseline CUA` `1,786 ms` vs `Qwen3-Omni-30B` `1,875 ms`；
  - 端侧内置 `SenseVoice-Small int8` 流式识别 README 宣称约 `~20 ms`（注意：指解码/短切片局部响应，非完整语音停顿到文本总时延）；
  - 媒体报道的客户端宣传目标值 `~320 ms` `[论文/官方报告]` 取决于上游极速模型首字；
  - `Skydive-Arena` 总均分：`MiniSkydive = 453.0`（核心 4 题 B1/C1/C2/E2 均分 `705.8`），`Open-Skydive = 226.8`（核心 4 题 `453.0`），`Freefall = 200.4`（核心 4 题 `386.5`），`Baseline CUA = 342.8`（核心 4 题 `541.3`）。

---

## 三、10 个代表性开源项目时间链路横向拆解

### 3.1 架构与关键延迟特征总表

| 项目 | 端侧形态 | 语音输入 / 打断 | 屏幕感知 | UI/动作执行 | 源码硬编码 Settle / 超时 `[源码硬编码]` | 公开报告时延 `[论文/官方报告]` |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`AirCue` (macOS 参考)** | 原生 Swift5 + Rust App | 全双工 WebRTC / WS + 流式 ASR + Partial `<200ms` 急停 + `1.25s` 敲击门控 | `SCStream` 14px 对齐 + `AX` 并行 + `110/280/650ms` 自适应 5 帧回溯 | 优先 `AXPress` 降级 `CGEvent` + 微批 | 静音断句 `500–520ms`；旧版逐字符 `17ms`（优化目标 `2ms`）；Apple 伪 settle `900ms` | 安全 `<1ms`(最快 `0.1ms`)、预检 `12ms`、`SCStream 128ms`(最快 `32ms`)、WS `522ms`、WebRTC `672ms`、4 步 **`4.45s`**（单步 `0.85–1.34s`） |
| **`MiniSkydive` (APK)** | 纯端侧 APK (Kotlin) | 离线 `Silero + SenseVoice`（`VOICE_RECOGNITION`+AEC），`224ms` 语音打断 | `takeScreenshot()` (`maxEdge=1280`, `Q=62`)，无决策用 A11y 树 | `dispatchGesture` + `ACTION_SET_TEXT`/剪贴板 | VAD 静音 `400ms`；截屏前隐藏 `28ms`/超时 `2.5s`；click `320ms` / type `240ms` / app `1300ms` / scroll `420ms`；OkHttp read `65s` | 桌面 `OmniInteract` **`865 ms`**；APK 无公开分阶段实测 |
| **`MiniSkydive` (ADB)** | PC Python + `adb` | PC 端 `Silero + SenseVoice` / Realtime WS | `adb exec-out screencap -p` (`max_edge=1280`, `Q=60`) | `adb input` + `ADBKeyboard` / `cmd clipboard` | `app_open_wait_ms=350`；`screencap` 超时 `8.0s`；`adb_shell` 超时 `8.0s`；`post_action_settle_ms=180`（桌面配置） | 无单独 Android ADB 报告值 |
| **`OpenPhoneUse`** | **纯端侧 APK (Kotlin)** | `LiveAudio` (`VOICE_COMMUNICATION`+AEC, 16k 采集/`20ms` non-blocking, 24k 播放) + 语音提议确认 | A11y 树（`MAX_NODES=3000`, 深度 `60`）+ 按需截屏 + `LiveScreen` (`0..1000`) | `AccessibilityDeviceController` + `dispatchGesture` | **事件驱动 `IdleWaiter`**: `firstEvent=600ms`, `quiet=150ms`, `stableGap=120ms`, `animatedCap=700ms`, `cap=1500ms`, 轮询 `30ms`, `waitForIdle=3000ms` | 日常 52 题(模拟器, GPT-6.1 Terra) **P50 `7.19s` / P90 `13.79s`**；涉及控屏 34 题 **P50 `10.88s` / P90 `14.43s`**；跨 App 12 题 **P50 `16.08s`**；Full v2 31 题 **P50 `42s`** (11.7 轮) |
| **`Open-AutoGLM`** (`zai-org`) | PC Python + `adb` / `hdc` | 无实时全双工（CLI/文本驱动） | `adb shell screencap -p /sdcard/tmp.png` + `adb pull`（无 A11y 树；检测 `Status: -1` 敏感页） | `adb input` + `ADBKeyboard` (`ADB_INPUT_B64`) | **全部默认 `1.0s`** (`tap/double/long/swipe/back/home/launch/IME切/清空/输入/恢复` 均 `1.0s`!)；`double_tap_interval=0.1s`；截屏超时 `10s`+pull `5s` | 社区反馈单步典型 **`5–15 s`** `[实测/估算区间]`（含 9B 推理 + 每次 `screencap`+`pull`+多项 `1s` sleep） |
| **`Mobile-Agent-v2 / E / v3.5`** (`X-PLUG`) | PC Python + `adb` | 无原生全双工语音（文本指令） | `rm` + `screencap -p /sdcard/screenshot.png` + `pull` + OCR/图标检测(v2) | `adb input`（v2 逐字符循环调 `adb`！） | `get_screenshot` 内嵌 **`0.5s + 0.5s`** sleep（E 版 `save_screenshot_to_file` 高达 **`3×0.5s`**！）；v2 `run.py` 末尾 **`time.sleep(5)`**；E 版 `SLEEP_BETWEEN_STEPS = 5` | 多智能体串联（Plan/Decide/Reflect）单步普遍 **`>10–25 s`** `[实测/估算区间]` |
| **`AppAgent`** (`TencentQQGYLab`) | PC Python + `adb` | 无语音 | `screencap -p`+`pull` **+ `uiautomator dump`+`pull`**（XML 双拉取） | `adb input`（不支持中文直接注入） | `config.yaml`: **`REQUEST_INTERVAL = 10s`**（GPT-4V 限频保护），`MAX_TOKENS=300` | 官方未报低延迟；受双文件 pull + 10s 间隔主导，端到端极慢 |
| **`DroidRun / Mobilerun`** (`droidrun`) | PC/Cloud Runtime + **Companion Portal APK** | 无内置实时语音主链路 | Portal A11y 树 + `screenshot` + 可选 **WebRTC 投屏**（反向 WS） | Portal 本地 HTTP `8080` / WS `8081` JSON-RPC / ContentProvider + Mobilerun Keyboard | 无公开固定 sleep 表；依赖云端 MLLM ReAct 环 | 社区/官方分析多步任务 **`60–90 s`**，单步往返 **`200 ms–2000+ ms`**（受模型主宰）`[论文/官方报告]` |
| **`AndroidWorld` (`M3A`/`T3A`)** | Python + gRPC (`android_env`) + `adb` | 无语音 | gRPC `accessibility_tree` forest + 截屏（SoM 双图） | `adb_utils`（tap/swipe/type/keycombination） | `_DEFAULT_TIMEOUT_SECS=10`；`wait_after_action_seconds=2.0s`；`input_text` 聚焦后 **`1.0s`** + 清空后 **`1.0s`**；a11y 重试 **`5 × 1.0s`** | 离线基准重准确率不重延迟；单步含 `≥2–4s` 固定等待 + 摘要反思 LLM |
| **`UI-TARS` / `OmniParser v2` / `Agent-S`** | 端到端 VLM / 纯视觉解析器 / 层级跨端框架 | 无原生全双工语音 | 纯截图（`OmniParser v2` 另加检测+图标描述模型）；`UI-TARS` `MOBILE_USE` 提示词 | 需外接 ADB/环境执行 | `OmniParser` / `Agent-S` 视外接 runner 而定 | **`OmniParser v2`：`0.6–0.8 s/帧`**（较 v1 降 60%，A100/4090）`[论文/官方报告]`；`UI-TARS` AndroidWorld `64.2%` |
| **`Mobile-Use`** (`MadeAgents`) / **`GELab-Zero`** (`StepFun`) | PC Python + `adb` | 无原生全双工语音 | 截图（`Mobile-Use` 强调纯截图分层反思；`GELab-Zero` 4B 本地推理降 RTT） | `adb` | 多代理/反思串行 | 无统一公开单步 ms；`GELab-Zero` 主打本地 4B 规避云端 RTT |
| **`Open-Skydive-Mobile`** (`StarLight1212`) | **独立 APK**（端侧读屏/本地指令）+ 电脑网关（复杂任务） | 中文系统听写（日常指令直执，复杂进输入框审核）；读屏 TTS 避双播 | 无障碍服务（配对网关+模型） | 仅提议确认后点击/输入/返回 | 面向盲人/低视力无障碍场景，**优先可控确认而非极致速度** | 仓库含 `Research` timing 包，README 未公开统一数字 |
| **`Freefall` / `Open-Skydive` (桌面参考)** | 原生桌面（macOS/Win/Linux） | 流式语音+屏幕+提前动作（`Freefall` 快决策模型） | 持续屏幕流 | 系统键鼠 | 桌面端非 Android | `OmniInteract`: **`Freefall = 977 ms`**, **`Open-Skydive = 1,001 ms`** `[论文/官方报告]` |

### 3.2 `OpenPhoneUse` 的工程亮点（最值得 AirCue Android 借鉴）
从 `OpenPhoneUse` 源码中发现 **3 个极高价值的 Android 端侧时间链路设计**：
1. **`StepTimings.kt` 精细埋点契约**：直接拆出 `modelMs`、`firstByteMs` (TTFB)、`firstOutputMs`、`toolMs`、`settleMs`（并记录退出原因 `NO_CHANGE / QUIET / STABLE / ANIMATED / CAP`）、`readMs`（A11y 树读取与压缩）、`shotMs`（截屏与标定）、`restarts`（因屏幕中途变化取消重发的投机调用）。
2. **`IdleWaiter.kt` 替代盲目 `sleep`**：将 `TYPE_WINDOW_STATE_CHANGED / TYPE_WINDOW_CONTENT_CHANGED / TYPE_VIEW_SCROLLED / TYPE_WINDOWS_CHANGED` 折叠成 conflated `revision` 流，忽略自身浮窗（`OWN_CHANGE_MS = 150ms`）、状态栏/键盘噪音，识别持续动画（如地图/视频播放器，连续触发 `800ms` 间隔 `<=250ms` → 用较短的 `animatedCapMs = 700ms` 早退！），只要连续 `150ms` 无事件或两次哈希 `120ms` 间隔相同就立刻放行。
3. **`AccessibilityTreeReader.kt` 防 ANR/OOM 预算**：每次读取强制带 `ReadBudget(deadline, maxNodes = 3000)` 与 `MAX_SEARCH_DEPTH = 60`，超时立即返回 `truncated = true` 而非卡死。

> 另外 `OpenPhoneUse` `docs/BENCHMARK.md` 中的**真实教训（负结果）**：
> - 2026-12-17 的实验 `C5` 反而慢了 `34.36%`；2026-12-18 的“模型先写紧凑计划”将 10 题均值从 `60.48s` 降到 `29.17s`（`-51.77%`，模型轮次从 `17.5` 降到 `7.5`）；
> - 在 `2048` 纯截图实验中，广告页触发了扣费确认卡片（安全 gate 成功拦截），证明**A11y 文本 + 视觉混合**比纯截图更省步骤且更安全。

---

## 四、AirCue macOS 基线 vs 完整端到端时间链路拆解（T0 → T10）

### 4.1 AirCue macOS 版实测基线汇总（来自本仓库 `README.md` 与 `CptDive-Skydive完整架构与优化开发文档.md`）

| 测量项 | 实测值 / 中位数 | 来源与口径 |
| :--- | :---: | :--- |
| **百炼 ASR 建连 / 首字** | `fun-asr-realtime`: `162 ms / 404 ms`；`qwen-audio-3.1`: `190 ms / 425 ms` | `[源码/本机文档实测]`（`.build/*.jsonl`） |
| **防误触音频门控** | 键盘敲击 `1.25 s` 静音门控（仅空闲生效） | `[源码硬编码]`（`README.md`） |
| **流式静音断句窗口** | `500–520 ms`（`max_sentence_silence=500`, `end_window_size=520`）；Apple 伪 settle `900 ms` | `[源码硬编码]`（架构文档） |
| **自适应时间轴关键帧采样** | 活跃 `110 ms` → 过渡 `280 ms` → 静默 `650 ms`（28 槽去重缓存） | `[源码硬编码]`（`README.md` / `VoiceOnsetTimeline`） |
| **窗口画面采集 (`SCStream`)** | **`128 ms`**（最快 `32 ms`），14px 对齐 | `[实测]`（`README.md`） |
| **目标窗口预检 (`target.preflight`)** | **`12 ms`** | `[实测]`（`README.md`） |
| **主视觉模型单步推理** | `qwen4-35b-a3b`（JSON 关思考）: **`773–935 ms`**（Tool Call `1453 ms` 慢 `~600ms`）；`qwen4-max`: `1744 ms`；`doubao-seed-2.0-mini`: `1245–1498 ms`；`DeepSeek-V4.1-Flash`: **`0.85–1.34 s`** | `[本机文档实测]` / `README.md` |
| **通信握手** | Realtime WS: **`522 ms`**；WebRTC 建连: **`672 ms`** | `[实测]`（`README.md`） |
| **本地 Rust 安全策略审查** | **`< 1 ms`**（最快 `0.1 ms`） | `[实测]`（`README.md`） |
| **动作派发** | 按键 `44 ms` / 虚拟指针滑行 `101 ms`；旧逐字符 `17 ms/字`（100 字纯睡 `1.7s`，拟降至 `2 ms`） | `[实测]` / `[源码硬编码]` |
| **端到端 4 步模拟任务** | **`4.45 s`**（4 步 / 0 重试，`Responses` + `原图像素`） | `[实测]`（`README.md`） |

### 4.2 T0 → T10 全阶段横向对照表（macOS AirCue vs 典型 ADB 方案 vs MiniSkydive APK vs AirCue Android 推荐）

| 阶段 | 阶段含义 | AirCue macOS 实测/现状 | 典型 ADB 外接方案（AutoGLM/MobileAgent/M3A） | `MiniSkydive` Android APK 现状 | AirCue Android APK 推荐设计 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **T0** | 麦克风采集与分帧 | `AVAudioEngine` 16kHz PCM | 无（或 PC 麦克风） | `AudioRecord` 16kHz / `512` 样本（**`32 ms`/帧**） | `AudioRecord` `VOICE_COMMUNICATION` 16kHz / `20–32 ms` 帧 + `300–500 ms` Pre-roll |
| **T1** | AEC / 防误触门控 | 键盘敲击 `1.25 s` + 锁屏静音 | 无 | 挂硬件 AEC/NS + 能量阈值（媒体 `-30` / TTS `-27 dBFS`） | 硬件 AEC/NS 优雅降级 + TTS 播报状态 gate + 触摸/按键/锁屏门控 |
| **T2** | VAD / ASR Partial 首字 | 流式 ASR 首字 `404–425 ms`（建连 `162–190 ms`） | 无 | **离线整段 decode**（无真流式 partial），Silero `minSpeech 180 ms` | **双模**：默认流式 ASR WS（百炼/火山，`~350–450 ms` 首字）或可选端侧 `sherpa-onnx` |
| **T3** | 语义断句 / Barge-in 急停 | Partial 急停 `< 200 ms`；尾静音 `500–520 ms`；动态 `Esc` | 无 | `7×32ms ≈ 224 ms` 声学急停 + `400 ms` VAD 静音切段 | **Partial 急停 `< 200 ms`**（触发即 `commitLivePartial()`）+ 尾静音可配（`350–500 ms`）+ 悬浮急停键 |
| **T4** | 屏幕采集 + A11y 树提取 | `SCStream` `128 ms`(最快 `32 ms`) + `AX` 并行 | `screencap` `600–2100 ms` + `uiautomator dump` `500–2000 ms` `[实测/估算区间]` | `delay(28ms)` + `takeScreenshot()` (`~80–300 ms`, AOSP `333ms` 节流/部分构建 `1s`)，无决策 A11y 树 | **双路径并行**：`MediaProjection` 常驻帧槽（`30–100 ms`）+ `takeScreenshot` 兜底；**A11y 树带预算并发提取**（`≤80 ms`, `MAX_NODES≤1500–3000`） |
| **T5** | 图像缩放 / JPEG 编码 / 帧差分 | 14px 对齐 + `cpt_delta` + `Q=0.62–0.72` | `PIL` 解码 PNG + 缩放 + base64（`50–250 ms` `[估算]`） | `Bitmap.createScaledBitmap` + JPEG `Q=62` + 红十字**二次编解码** | 单次 `Bitmap` 14px 缩放 → 内存画红十字 → JPEG `Q=62`（**禁二次解码**）+ 帧亮度差分门控（`~15–45 ms`） |
| **T6** | 模型推理（首 Token / 全包） | `qwen4-35b-a3b` 关思考 `773–935 ms`；`DeepSeek-V4.1-Flash` `0.85–1.34 s` | 9B/72B VLM 或多代理串联 **`2–15 s`** `[估算]` | SSE 流式快脑（**未显式关 thinking**）+ 每 6 步慢反思 | **L0 直达 `0 ms`** + **L1 快脑关思考 JSON SSE**（目标 `650–1000 ms`）+ **L2 共享前缀按需反思**（仅停滞/歧义触发）+ 可选 Realtime WS/WebRTC |
| **T7** | 安全校验 / 坐标映射 | Rust `Core`: **`< 1 ms`**（最快 `0.1 ms`） | 弱/无（仅模型自报或 `is_sensitive` 黑屏） | 字符串 `ActionParser` + `CoordinateMapper`（**无强安全内核**） | 纯 Kotlin 零依赖严格 JSON Scanner + NFKC 防绕过两层风控 + `ScreenGeometry` 含Insets/旋转（目标 **`< 2 ms`**） |
| **T8** | 动作派发 | `AXPress` / `CGEvent` `44–101 ms` | `adb input tap` `40–80 ms` 裸命令（含进程/USB/ADB 链与切换 IME 常达 **`150–500 ms`** `[估算]`） | `dispatchGesture` (`55 ms` 触控时长) + `ACTION_SET_TEXT` | 优先 **`ACTION_CLICK`/`ACTION_SET_TEXT`**（`5–20 ms`），降级 `dispatchGesture`（`35–60 ms`）+ 微批连续动作 |
| **T9** | UI 稳定等待 (Settle) + 回读校验 | 轻量预检 `12 ms`（原重截屏 `100–250 ms`） | 盲目 `sleep` **`1.0–5.0 s`** | 盲目 `delay` **`240–1300 ms`** | **`IdleWaiter` 事件驱动**：`quiet=120–150 ms`, `stableGap=100–120 ms`, `animatedCap=600–700 ms`, `cap=1500 ms` + A11y 状态/文本回读 |
| **T10** | 语音 / HUD 反馈 | `DisplayLink` 60/120fps 虚拟指针 + 穿透标注 | 无或终端打印 | 悬浮气泡 + `TextToSpeech`（`QUEUE_FLUSH`） | 状态胶囊瞬态反馈 + 穿透标注层 + 可打断 `EchoAwareTtsManager` |

---

## 五、「ADB 外接方案」vs「纯端侧 APK」时间链路核心差距

| 环节 | ADB 外接方案（PC/Cloud + USB/Wi-Fi） | 纯端侧 APK（`AccessibilityService` + `MediaProjection`） | 差距倍数与根因 |
| :--- | :--- | :--- | :--- |
| **单帧截图** | `600–2,100 ms`（`exec-out screencap` 裸流 ~600–700ms；`-p` PNG 编码 1–2s；`screencap + pull` 含磁盘 IO 更慢）`[实测/估算区间]` | **`MediaProjection`**：`15–100 ms`（SurfaceFlinger 硬件直出，常驻帧槽 `<5 ms` 取最新帧）；**`takeScreenshot`**：`50–250 ms`（AOSP `333 ms` 限频/~3Hz，部分旧/严格 ROM 达 `1 s`）`[实测/估算区间]` | **快 6× – 40×**（消除 PNG 软编码、`/sdcard` 落盘与 USB/TCP 序列化） |
| **A11y 树获取** | `uiautomator dump` + `pull`：**`500–2,500 ms`**（且与自身/输入冲突易报 `could not get idle state`）`[估算]` | `rootInActiveWindow` / `windows` 内存 IPC：**`10–80 ms`**（带节点数/深度上限）`[估算]` | **快 15× – 50×**（无子进程拉起与 XML 磁盘导出） |
| **单次点击派发** | `adb shell input tap`：裸 IPC `40–80 ms`（`[实测]`）；加 `subprocess` / Wi-Fi ADB 抖动 / 连续命令典型 **`150–500 ms`** `[估算]` | **`ACTION_CLICK`**：`5–15 ms`；**`dispatchGesture`**：`5–15 ms` IPC 注入（含触控曲线总计 `35–65 ms`）`[实测/估算区间]` | **快 5× – 15×**（消除每次新建 shell 与 `InputManager` 冷启动） |
| **中文文本注入** | 需切 `ADBKeyboard` IME → 广播 B64 → 切回原输入法，**AutoGLM 硬编码 `3×1.0s = 3s+`**！ | `ACTION_SET_TEXT` **`5–25 ms`**（仅 WebView/Compose 失败时降级受控粘贴） | **快 50×+**（且不破坏用户默认输入法） |
| **网络往返（额外一跳）** | 若手机经 Wi-Fi 把画面发 PC/云再发模型，增加 **1 跳 LAN/WAN RTT（`15–150 ms`）+ 编解码** | 端侧直连模型 API（Keep-Alive HTTP/2 或 WS），**少 1 跳且无电脑依赖** | 省 `15–150 ms` 且大幅降低断连率 |
| **UI 稳定等待** | 无 A11y 事件推送，只能盲目 `sleep(1.0–5.0s)` | 实时接收 `AccessibilityEvent`，`IdleWaiter` 在界面安静 `150ms` 后立刻推进 | **每步净省 `0.7–4.5 s`** |
| **单步非模型耗时合计** | **`1,800 – 8,000 ms`** | **`180 – 550 ms`**（`MediaProjection` + `IdleWaiter`） | **端侧基础设施开销降低约 `10×`** |

---

## 六、AirCue Android APK 推荐目标延迟预算（P50 / P90）

> 假定条件：Wi-Fi/5G 稳定网络、使用已开通 HTTP/2 Keep-Alive 的极速多模态模型（如 `qwen4-35b-a3b` / `DeepSeek-V4.1-Flash` 关思考 JSON SSE，参考 AirCue macOS 实测），`MediaProjection` 常驻帧槽启用；`takeScreenshot` 兜底模式下 T4 增加 `+60–200 ms` 且受 `333–1000 ms` 系统节流（`ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT = 3`）。

| 场景 / 阶段 | 目标 **P50** | 目标 **P90** | 关键保障手段 |
| :--- | :---: | :---: | :--- |
| **T0–T1 采音 + 门控 + Pre-roll** | `25 ms` | `45 ms` | `20 ms` 帧长、`VOICE_COMMUNICATION`+硬件 AEC、`300 ms` 环形 Pre-roll |
| **T2–T3 流式 ASR 首字 / Partial 急停** | 首字 `380 ms` / 急停 **`< 150 ms`** | 首字 `650 ms` / 急停 **`< 220 ms`** | 流式 ASR WS 长连接复用；命中急停词立刻 `commitLivePartial()` + 取消 HTTP Call |
| **T4 采集（帧槽取帧 + A11y 预算遍历）** | **`35 ms`** | **`120 ms`** | `MediaProjection` 内存槽零等待（`<10 ms` 取帧）；A11y `maxNodes=2000`、`deadline=80ms`；兜底 `takeScreenshot` 单步 ≤`250 ms` |
| **T5 缩放 + 红十字叠绘 + JPEG Q=62 + 差分** | **`20 ms`** | **`45 ms`** | 单次 `Bitmap` 14px 对齐流水线，禁止 JPEG 二次编解码；复用 `ByteArrayOutputStream` |
| **T6 模型推理（L1 关思考 JSON SSE）** | **`800 ms`** | **`1,450 ms`** | 不可变前缀最大化 KV Cache 命中；显式关思考；长任务滚动去图不破坏前缀 |
| **T7 严格 Schema + 两层安全审查 + 坐标映射** | **`< 2 ms`** | **`< 5 ms`** | 纯 Kotlin 无正则手写 Scanner + NFKC 规范化；`ScreenGeometry` 缓存旋转/Insets |
| **T8 动作派发（`ACTION_CLICK`/`SET_TEXT` 或手势）** | **`25 ms`** | **`75 ms`** | 原生无障碍动作优先，降级 `dispatchGesture(35–55ms)`；支持同表单微批 |
| **T9 事件驱动 `IdleWaiter` Settle + 轻量回读** | **`180 ms`** | **`700 ms`**（动画 cap） | 忽略自身浮窗/系统栏；动画源早退 `700 ms`；硬上限 `1,500 ms` |
| **T10 HUD / 标注 / TTS 首音** | HUD `< 16 ms` / TTS `250 ms` | HUD `< 33 ms` / TTS `450 ms` | 穿透层局部重绘；`QUEUE_FLUSH` + 回声门控 |
| **汇总①：单步视觉闭环（不含语音停顿 T4→T9）** | **`~1,060 ms`** | **`~2,395 ms`** | 对比 `Open-AutoGLM`/`MobileAgent` (`5–15s`) **提速 `5×–10×`** |
| **汇总②：L0 本地直达（开 App/返回/滚动/急停/唯一按钮）** | **`< 60 ms`** | **`< 150 ms`** | 0 Token、不调模型、不等待截图重编码 |
| **汇总③：开口结束 → 首个可见反馈/动作（含 T3 断句）** | **`~1.45 s`** | **`~2.8 s`** | `tail silence 350–400 ms` + T4–T8 |
| **汇总④：典型 4 步任务端到端** | **`~4.5 s`** | **`~8.5 s`** | 对齐 AirCue macOS `v0.6.2` 实测 `4.45 s` 基线 |
| **汇总⑤：L2 慢脑按需反思单步（仅停滞/歧义触发）** | `1,800 ms` | `3,200 ms` | 复用同一 KV 前缀，不拖慢常规快路径 |

---

## 七、开源项目常见工程踩坑全景与避坑建议

| # | 工程踩坑 | 真实项目证据 | AirCue Android 强制避坑规范 |
| :-: | :--- | :--- | :--- |
| **1** | **Android 11+ `screencap` 卡顿、PNG 软编码慢、Windows CRLF 损坏与敏感黑屏** | `Open-AutoGLM` 用 `screencap -p /sdcard/tmp.png`+`pull`（超时设 `10s`+`5s`），并靠 `Status: -1` 检敏感页；`MiniSkydive` `android_executor.py` 专门写了 `_normalize_screencap_png` 修 CRLF；`MobileAgent` 甚至每帧插 `2–3` 次 `0.5s` sleep | 纯端侧 APK 彻底摒弃 `screencap`；`MediaProjection` 主路径 + `takeScreenshot` 兜底，显式处理 `ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT` 与 `FLAG_SECURE` 全黑/失败报错 |
| **2** | **`takeScreenshot` 返回 `HardwareBuffer` 泄漏 / 悬浮窗自入帧** | `MiniSkydive` 每次 `copy(ARGB_8888)` 后在 `finally` 里 `hwBuf.close()` 并隐藏浮窗 `delay(28L)`；Android 无 `sharingType = .none` 等价 API | 严格 `try/finally` 关闭 `HardwareBuffer` 并 `recycle()` 软件 `Bitmap`；单帧截屏前瞬时隐藏悬浮标注层并等 1 vsync（或采用离屏标注合成），绝不将自身浮窗喂给模型误点 |
| **3** | **Android 14/15 `MediaProjection` Token 单次有效与 `SecurityException`** | 开源老项目普遍停在 `targetSdk 34` 以下或未处理单次 token（`MiniSkydive` 干脆绕过只用 `takeScreenshot`） | `targetSdk 35` 必须先 `startForeground(FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)` 再调 `getMediaProjection()`；禁缓存复用旧 `Intent`；注册 `onStop()` 回调清理 `VirtualDisplay` 与 `ImageReader` |
| **4** | **`AccessibilityNodeInfo` 超大树导致 ANR / OOM** | 复杂 Compose/WebView/长列表生成数千节点，跨进程 Binder 阻塞；`OpenPhoneUse` 被迫引入 `MAX_NODES = 3000`、`MAX_SEARCH_DEPTH = 60`、`ReadBudget(deadline)` | A11y 遍历必须在后台线程运行、设置**硬节点上限 + 深度上限 + 墙钟 deadline**、复用/按需过滤不可见/装饰节点，遇到 Canvas/Flutter/游戏空树立即优雅回退纯视觉 |
| **5** | **中文输入法注入失效与剪贴板隐私泄露** | `AppAgent` `input text` 不支持中文；`MobileAgent-v2` 逐字符调 `adb`；`Open-AutoGLM` 强依赖 `ADBKeyboard` 且切换/恢复各睡 `1.0s`；`MiniSkydive` APK 回退直接覆盖系统剪贴板触发 Android 12+ Toast 且不还原 | 优先 `ACTION_SET_TEXT` + **读回校验**；仅在 WebView/Compose 失败且用户授权时才使用受控 `ACTION_PASTE`，**并在短延时后还原原剪贴板**（且严禁在密码框/凭据 App 内执行） |
| **6** | **盲目固定 `sleep` 拖垮体验，动画页面死等** | `Mobile-Agent-v2/E` 硬编码 `sleep(5)`；`AndroidWorld M3A` `2.0s`；`Open-AutoGLM` 全量 `1.0s`；`MiniSkydive` APK 硬编码 `240–1300ms` | 采用 `OpenPhoneUse` 的 **事件驱动 `IdleWaiter`**：区分 `NO_CHANGE / QUIET / STABLE / ANIMATED / CAP`，对地图/视频等持续动画源提前退出，严禁全链路盲目 `sleep` |
| **7** | **JPEG 二次编解码 & 前缀缓存被破坏** | `MiniSkydive` `annotateCrosshairOnJpeg` 解码 JPEG 画红十字后再重编 JPEG；`ConversationMemory` `removeAt(0)` 破坏 LLM 前缀 KV Cache | 红十字必须在缩放后的内存 `Bitmap` 上一次叠绘再编 JPEG；历史压缩采用**块级裁剪 + 不可变纯文本前缀**，最大化 Prompt Caching 命中率 |
| **8** | **TTS/媒体回声自触发与 `MODE_IN_COMMUNICATION` 副作用** | `MiniSkydive` 特意用 `VOICE_RECOGNITION` 不切通话模式保外放音量，提高 TTS 播报期 Barge-in 门限到 `-27 dBFS`；`OpenPhoneUse` `LiveAudio` 则用 `VOICE_COMMUNICATION` | 与 `voice-engineer` / `research-audio-duplex` 对齐：需权衡硬件 AEC 有效性 vs 外放变听筒副作用，提供 TTS 播放期动态抬高阈值/duck 与优雅降级 |
| **9** | **Android 10+ 后台麦克风被抢占后静音返零** | `MiniSkydive` `VoiceInputController` 实锤遇到：其他视频/通话 App 抢占麦克风后 `AudioRecord.read()` 不报错而持续吐全零；它靠连续 `120` 窗全零自动重开恢复 | 必须在采音循环加入“全零静音检测 + 退避重开”与 `isInteractive` 锁屏停采，避免用户无感“假监听” |
| **10** | **Android 13+ 受限制设置 & 国内 OEM 保活/边缘返回误触** | `MiniSkydive` 文档明确列出 Android 13+ 侧载无障碍开关置灰解锁路径 & 小米/澎湃 OS `USB 调试（安全设置）`；`CoordinateMapper` 将滑动限制在 `12–88% W / 15–85% H` 防误触系统返回手势 | UI 权限向导内置受限制设置引导与 OEM 贴士；`GestureExecutor` 强制按 `WindowInsets` 避开系统手势返回边缘 |

---

## 八、参考来源清单

- **本仓库基线**：`README.md`、`docs/CptDive-Skydive完整架构与优化开发文档.md`
- **`MiG-NJU/MiniSkydive`**：
  - 仓库与论文：https://github.com/MiG-NJU/MiniSkydive · https://arxiv.org/pdf/2612.35593
  - 源码核实：`docs/phone.zh-CN.md`、`start_phone.sh`、`config.toml`、`README.zh-CN.md`、`src/skydive_agent/actions/android_executor.py`、`android/app/build.gradle`、`android/app/src/main/AndroidManifest.xml`、`android/app/src/main/res/xml/accessibility_service_config.xml`、`SkydiveMobileBrain.kt`、`MiniSkydiveAccessibilityService.kt`、`VoiceInputController.kt`、`LocalSpeechEngine.kt`、`FloatingCompanionService.kt`、`OpenAICompatibleClient.kt`、`ConversationMemory.kt`、`CoordinateMapper.kt`
- **`joungminsung/OpenPhoneUse`**：https://github.com/joungminsung/OpenPhoneUse（`docs/BENCHMARK.md`、`StepTimings.kt`、`IdleWaiter.kt`、`AccessibilityTreeReader.kt`、`LiveAudio.kt`、`LiveScreen.kt`）
- **`zai-org/Open-AutoGLM`**：https://github.com/zai-org/Open-AutoGLM（`phone_agent/config/timing.py`、`adb/screenshot.py`、`adb/device.py`、`adb/input.py`、`agent.py`）
- **`X-PLUG/MobileAgent`**：https://github.com/X-PLUG/MobileAgent（`Mobile-Agent-v2/MobileAgent/controller.py`、`run.py`、`Mobile-Agent-E/MobileAgentE/controller.py`、`inference_agent_E.py`）
- **`TencentQQGYLab/AppAgent`**：https://github.com/TencentQQGYLab/AppAgent（`scripts/and_controller.py`、`config.yaml`）
- **`droidrun/droidrun` & `droidrun/mobilerun-portal`**：https://github.com/droidrun/droidrun · https://github.com/droidrun/mobilerun-portal（`README.md`、`docs/local-api.md`）
- **`google-research/android_world`**：https://github.com/google-research/android_world（`agents/m3a.py`、`env/actuation.py`、`env/android_world_controller.py`、`env/adb_utils.py`）
- **`bytedance/UI-TARS`**：https://github.com/bytedance/UI-TARS · **`simular-ai/Agent-S`**：https://github.com/simular-ai/Agent-S · **`microsoft/OmniParser`**：https://github.com/microsoft/OmniParser
- **`MadeAgents/mobile-use`**：https://github.com/MadeAgents/mobile-use · **`stepfun-ai/gelab-zero`**：https://github.com/stepfun-ai/gelab-zero
- **`StarLight1212/open-skydive-mobile`**：https://github.com/StarLight1212/open-skydive-mobile · **`walidboulanouar/freefall`**：https://github.com/walidboulanouar/freefall · **`Valen-Team/open-skydive`**：https://github.com/Valen-Team/open-skydive
- **Android 1080p 截屏与点击基准参考**：https://handsets.dev （社区公开实测，归类为 `[实测/估算区间]`）
