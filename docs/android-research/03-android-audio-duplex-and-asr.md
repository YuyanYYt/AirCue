# 03 · Android 端全双工语音、AEC/VAD/Barge-in 与端侧/云端 ASR 选型调研

> **产出角色**：`research-audio-duplex`（调研员 #3）  
> **目标项目**：AirCue Android APK（分支 `feat/android-aircue`）  
> **数据口径标注约定**：  
> - `[官方论文/文档]`：来自厂商官方文档、学术论文或开源仓官方基准，附来源链接。  
> - `[AirCue 源码/实测]`：直接读取自本仓库 `Sources/` 与 `docs/`，标注具体文件与行号。  
> - `[社区基准/实测]`：来自开发者实测、Issue 或技术博客（跨机型差异大，需真机复核）。  
> - `[工程设计目标]`：面向 AirCue Android 的推荐工程参数与回退阈值，并非实测基准。

---

## 核心结论速览（TL;DR）

1. **硬件 AEC 不可盲信，`MODE_IN_COMMUNICATION` 有强副作用**：`AcousticEchoCanceler` 在 OEM HAL 上碎片化严重（Samsung/Xiaomi/Huawei 部分机型返回 `null`、静默失效或双讲吞音），且强制 `MODE_IN_COMMUNICATION` 会将音量曲线切为 `STREAM_VOICE_CALL`、默认路由切回听筒，并把蓝牙 A2DP 立体声强行降级为 SCO/HFP 通话音质。**默认推荐「被动采集（`VOICE_RECOGNITION`）+ 半双工 EchoGate（220–260ms 尾音冷却）+ 耳机直通」作为安全基线；仅在免提外放全双工模式且探测通过白名单时启用硬件 AEC 或软件 WebRTC AEC3。**
2. **TTS 播报防自触发分层策略**：零外接依赖 MVP 阶段优先使用 **EchoGate（TTS 播报门控 + 尾音冷却）** 或 **蓝牙耳机/A2DP 直通**（AirCue macOS `DuplexOmniWSTransport` 更是采用文本-only 免自回声通道）；若产品强制要求外放状态边播边喊「停」，则应集成独立裁剪版 **WebRTC AEC3 `.so`（arm64 约 1.0–2.5 MB 未压缩，编译须满足 Android 15 16KB 页对齐）**，并同步喂入 `AudioTrack` / `AudioPlaybackCapture` 参考信号，同时**显式关闭平台硬件 AEC 防双重处理**。
3. **ASR 选型首选「云端流式双栈」，端侧 `SenseVoice-Small int8` 作按需下载扩展包**：
   - 云端解耦栈（百炼 `qwen-audio-3.1-asr-flash-streaming` / `fun-asr-realtime`、火山 `volc.seedasr.sauc.duration`）首字延迟 ~400–600 ms、0 MB 本地模型体积、支持真流式 Partial 供 `<200ms` 急停，且 AirCue 实测解耦 ASR+极速视觉模型显著快于端到端 Omni（`qwen3.8-omni-flash`）。
   - 端侧 `sherpa-onnx` + `SenseVoice-Small int8` 模型 ~228–244 MB（运行时 RAM ~500–730 MB），非自回归编码器在中/粤/日/韩/英上速度与精度远超 Whisper Tiny/Base，但**本质是非流式引擎，依赖 VAD 分段模拟流式**，不利于句中 Partial 急停；严禁直接塞进基础 APK，建议做成可选离线模型包（要求设备 RAM ≥ 6 GB）。
   - Android 原生 `SpeechRecognizer` 存在**不可控 Beep 提示音、非连续监听重启 `ERROR_RECOGNIZER_BUSY`、离线语言包依赖与伪 settle 风险**，仅可作无密钥应急兜底。
4. **VAD 与断句组合拳**：端侧优先采用 **Silero VAD v5 ONNX（~2.2–2.3 MB，16kHz 下 512 采样/32ms + 64 采样上下文，单线程 <1ms）** 或零依赖 **自适应能量/频带门控（移植 AirCue `LocalAcousticVAD`）** + **384–480ms 环形 Pre-roll 缓冲（~12–15 KB）** 防吞首字；**切勿仅靠拉长静音窗口防误切**，应维持短断句窗口（320ms）配合 AirCue 现有 `SpeechCommands` 未完结从句挂起与 Partial 急停（或进阶引入 8 MB `Smart Turn v3`）。
5. **Android 14/15 后台录音硬红线**：必须在 Manifest 声明 `RECORD_AUDIO`、`FOREGROUND_SERVICE` 与 `FOREGROUND_SERVICE_MICROPHONE` 并在 `startForeground()` 动态传入类型；**`AccessibilityService` 不享有无限豁免**，且 Android 15 要求依靠 `SYSTEM_ALERT_WINDOW` 豁免后台启动 FGS 时**必须存在当前可见的 `TYPE_APPLICATION_OVERLAY` 窗口**。建议由用户从可见 Activity 或可见悬浮控制条启动录音 FGS。

---

## 1. Android 全双工音频采集与回声消除（AEC / NS / AGC）

### 1.1 `VOICE_COMMUNICATION` + `AcousticEchoCanceler` / `NS` / `AGC` 真实硬件兼容性

Android 提供 `android.media.audiofx` 下的 `AcousticEchoCanceler`（AEC）、`NoiseSuppressor`（NS）和 `AutomaticGainControl`（AGC），它们本质是对 OEM **Audio HAL（硬件抽象层）预处理模块** 的薄封装，**并非跨设备一致的 AOSP 软件算法**。

要使平台硬件 AEC 尝试生效，通常需同时满足 3 个苛刻前提 `[官方论文/文档]`：
1. `AudioManager.mode = AudioManager.MODE_IN_COMMUNICATION`；
2. `AudioRecord` 的 `audioSource = MediaRecorder.AudioSource.VOICE_COMMUNICATION`；
3. 采样率匹配 HAL 期望（多数驱动绑定 `16000 Hz` 或 `48000 Hz`）。

#### 主流厂商兼容性现状

| 厂商 / 平台 | 硬件 `AcousticEchoCanceler` / NS / AGC 常见表现 | 典型故障模式 | 证据级别 |
| :--- | :--- | :--- | :--- |
| **Google Pixel** | 最贴近 AOSP，`create()` 通常非空，基本可用 | Pixel 7/8 等机型在路由切换或采样率不匹配时出现高幅瞬态漏回声或反馈环 | `[社区基准/实测]` |
| **Samsung (Galaxy S / Tab)** | 音频路由与 HAL 定制较重 | 外放/听筒切换路径不一致；部分机型（历史 S 系列及入门 Tab A）返回失败或在**双讲（double-talk）**时过度钳制近端人声 | `[社区基准/实测]` |
| **Xiaomi / Redmi (MIUI / HyperOS)** | 系统级音效增强（Mi Sound 等）与标准效果器冲突 | **静默失效重灾区**：`create()` 返回非空且 `enabled = true`，但底层 HAL 旁路直通，扬声器声音完整漏回麦克风 | `[社区基准/实测]` |
| **Huawei / Honor (EMUI / HarmonyOS 兼容层)** | 音频子系统高度魔改 | 部分构建中预处理效果器初始化报错或无法绑定标准 `audioSessionId` | `[社区基准/实测]` |

> **行业实证**：WebRTC 等主流通信框架在 Android 端维护着庞大的内部机型黑名单，即便系统声明支持硬件 AEC，在大量设备上仍会强制回退至软件处理，以避免金属音、爆音或完全削波 `[社区基准/实测]`。**AirCue 不应假设 `AcousticEchoCanceler.isAvailable() == true` 就代表回声真的被消除了。**

### 1.2 `AudioManager.MODE_IN_COMMUNICATION` 的副作用与坑

将全局音频模式切为 `MODE_IN_COMMUNICATION` 会改变整个设备的音频策略管理器（AudioPolicyManager）行为，对语音操控助手类 App（非纯电话应用）副作用尤为明显：

1. **音量曲线突变为通话音量（`STREAM_VOICE_CALL`）**：
   - 用户按实体音量键调整的不再是媒体音量，而是 `STREAM_VOICE_CALL`；
   - 不同厂商的 `STREAM_VOICE_CALL` 音量曲线极度非线性（如 1–5 格几乎无声、13–15 格骤升导致扬声器总谐波失真 THD 爆表，进而击穿 AEC 线性减法模型）`[社区基准/实测]`。
   - 若播放端（如 TTS）仍走 `USAGE_MEDIA`（`STREAM_MUSIC`）而录音走 `VOICE_COMMUNICATION`，**硬件 AEC 会因无法映射参考信号而彻底失效** `[官方论文/文档]`。
2. **外放自动变听筒（Earpiece Default）**：
   - 切入 `MODE_IN_COMMUNICATION` 后，系统默认通信设备是听筒而非扬声器；必须显式路由到外放。
   - API 31（Android 12）起，`setSpeakerphoneOn()` 和 `startBluetoothSco()` 均已**废弃**，必须改用 `AudioManager.setCommunicationDevice(AudioDeviceInfo)`，退出时必须调用 `clearCommunicationDevice()` 并恢复 `MODE_NORMAL` `[官方论文/文档]`：
     - 遗漏恢复会导致用户退出 AirCue 后刷视频/听歌一直卡在听筒或通话音质。
     - 需声明 `<uses-permission android:name="android.permission.MODIFY_AUDIO_SETTINGS" />`。
3. **非预期路由重建与音频断流**：
   - 切换听筒/外放/蓝牙触发 AudioFocus 或路由重建，部分机型产生 1–2 秒音频丢帧甚至预处理会话崩溃 `[社区基准/实测]`，需预留 **100–300 ms** 路由稳定窗口。

### 1.3 TTS 播报期间防自触发回声方案对比

| 方案 | 原理 | 外放时能否边播边喊「停」 | APK 体积增量 (arm64) | CPU / 延迟开销 | OEM 一致性 | 推荐定位 |
| :--- | :--- | :---: | :---: | :---: | :---: | :--- |
| **A. 平台硬件 AEC** (`VOICE_COMMUNICATION` + `AcousticEchoCanceler`) | 依赖 OEM HAL 减回声 | 视机型而定（不可靠） | 0 KB | 极低（DSP 卸载） | **差**（静默失效/双讲吞音） | 仅白名单设备辅助 |
| **B. 半双工 Duck / Gate**（播放期静音上行 + 尾音冷却） | 参考 AirCue macOS `EchoGate`（播报期丢弃麦克风入流 + **220ms** 尾音冷却）`[AirCue 源码/实测: Sources/Voice.swift:435]` | **否**（外放需等说完或点悬浮急停按钮；**耳机/仅文字模式无影响**） | 0 KB | 零 | **100% 一致** | **MVP 默认基线**（配合极短 TTS + 悬浮急停 + 耳机直通） |
| **C. 参考信号软件 AEC：WebRTC AEC3** | 自适应多延迟块频域滤波（PBFDAF）+ 非线性抑制（NLS）+ 内置 Delay Agnostic 自动对齐 | **是**（ERLE 高、双讲鲁棒） | **~1.0–2.5 MB** 未压缩 `.so`（AAB 压缩 ~400–900 KB；若误引全量 `libjingle_peerconnection_so.so` 会暴涨至 **15–25 MB**）`[社区基准/实测]` | 较高（FFT + 子带处理，现代中高端机轻松承受） | **极佳**（全机型算法一致） | **V2 外放全双工首选** |
| **D. 参考信号软件 AEC：SpeexDSP** | 简版 NLMS 自适应滤波，固定 `filter_length`（常见 100–250ms） | 勉强（高音量/强混响/延时漂移易崩溃） | 极小（数十 KB `.so`） | 极低 | 中（需手工对齐系统延时） | 仅极低端设备/严控包体积备选 |

> **关键工程坑提示**：
> 1. **禁止双重 AEC**：若启用 WebRTC AEC3 等软件 AEC，**必须显式关闭平台 `AcousticEchoCanceler`**，否则双重非线性抑制会严重毁损人声 `[社区基准/实测]`。
> 2. **软件 AEC 的参考信号获取（Android `AudioTrack` / `AudioPlaybackCapture`）**：
>    - 若播放的是 AirCue 自己的 TTS（自渲染 PCM 写入 `AudioTrack`），直接旁路拷贝写给 `AudioTrack` 的 PCM 块送入 `aec3->AnalyzeRender()` 最稳（仍需注意 `AudioTrack` 到物理扬声器存在 **40–200ms+** 的设备差异缓冲延时，AEC3 的 Delay Agnostic 可自动估计，SpeexDSP 难以应对）。
>    - 若要同时消除手机系统/第三方 App 播放声（如用户正在刷视频时操控手机），Android 10+ 可依托已获得的 `MediaProjection` 会话使用 **`AudioPlaybackCapture`** 捕获 `USAGE_MEDIA` / `USAGE_ASSISTANCE_ACCESSIBILITY` 播放流作为远端参考信号 `[官方论文/文档]`（注意部分 App 可通过 `allowAudioPlaybackCapture=false` 拒绝被捕获）。
> 3. **Android 15 16KB 页对齐要求**：自行编译的 `arm64-v8a` WebRTC AEC3 `.so` 必须使用 `-Wl,-z,max-page-size=16384`（16 KB ELF 对齐），否则 Android 15+/Google Play 会拒绝或加载失败 `[官方论文/文档]`。
> 4. **AirCue 现有架构启发**：macOS 版 `DuplexOmniWSTransport.swift:9,350` 将 Channel 1 配置为 `modalities: ["text"]` 文本-only 响应，天然 **0 自回声** 且不破坏蓝牙 A2DP 音质！Android 端默认保持「短 HUD/文字反馈 + 耳机/按需极短 TTS」能极大降低回声风险。

### 1.4 蓝牙耳机路由切换延迟与 16kHz 采样坑

| 蓝牙协议 | 典型编码 / 采样率 | 单向/往返音频特征 | 双向全双工 | 切换代价与坑 |
| :--- | :--- | :--- | :---: | :--- |
| **A2DP** | AAC / aptX / LDAC（44.1 / 48 kHz 高码率） | 高延迟 **150–250 ms+** `[社区基准/实测]` | **不支持**（纯下行） | 音质最好，但无法走蓝牙麦克风；AirCue macOS 刻意不启用 `setVoiceProcessingEnabled(true)` 就是为了避免破坏 AirPods A2DP 立体声 `[AirCue 源码/实测: Sources/Voice.swift:812]` |
| **Classic SCO / HFP** | CVSD (8kHz) / mSBC (**16kHz** 宽带语音) | 空口延迟 ~30–50 ms（叠加 OS 缓冲更高）`[社区基准/实测]` | 支持（单声道通话音质） | 进入 `MODE_IN_COMMUNICATION` 并切到 SCO 时，蓝牙协议栈需重建链路，产生 **500 ms 至 >2 s 切换延迟**（OEM 差异极大）`[社区基准/实测]`；期间麦克风可能返回全零或旧数据；且若管线按 48kHz 运行会触发 AudioFlinger 强制重采样 |
| **LE Audio** | **LC3**（LE-ISO 等时通道，常见 16/24/32/48 kHz） | 较低延迟 ~**20–40 ms** `[社区基准/实测]` | 支持（高质量同步上行+下行，不塌缩至传统电话音质） | 必须用 API 31+ `setCommunicationDevice()` 选择 `AudioDeviceInfo.TYPE_BLE_HEADSET`；旧 API `startBluetoothSco()` 无法路由至 LE Audio（Android 14+ 已将 LE Audio 与助听器完整纳入 `availableCommunicationDevices`）`[官方论文/文档]` |

**实操避坑**：
- **不要在每次短语音或 idle 时频繁切换 `MODE_IN_COMMUNICATION` / SCO**：切换一次 0.5–2s 的黑洞直接吞掉首句！
- 若检测到 `TYPE_BLUETOOTH_A2DP` 且用户未选择通话麦模式，可保留 A2DP 播放 + 使用**手机机身麦克风采集**（零切换延迟、保住音乐立体声，需明确 UI 提示麦克风来源）；仅在用户持续会话且明确需要蓝牙耳机麦时，一次性切至 `TYPE_BLE_HEADSET`（优先）或 `TYPE_BLUETOOTH_SCO`，并等待 `AudioManager.OnCommunicationDeviceChangedListener` 回调后再放行首帧。

### 1.5 分级 AEC 自动探测与优雅回退状态机

```text
检测输出设备 (AudioManager.getDevices(GET_DEVICES_OUTPUTS))
 ├─ 有线耳机 / USB 耳机 / LE Audio(TYPE_BLE_HEADSET) / 纯文本静音反馈模式
 │    └─► 模式 P0：直通采集 (VOICE_RECOGNITION, MODE_NORMAL) + 禁用 EchoGate 静音
 │         (零路由切换延迟、保留立体声、可随时外放声学 Barge-in)
 │
 ├─ 蓝牙 A2DP (无 LE Audio / 未强制切 SCO)
 │    └─► 模式 P1：A2DP 输出 + 机身麦采集 (VOICE_RECOGNITION, MODE_NORMAL) + EchoGate (TTS期静音 + 240ms尾音)
 │         (规避 500ms-2s SCO 切换黑洞；UI 提示「当前使用手机麦克风」)
 │
 └─ 手机外放扬声器 (Speaker) 且启用 TTS 播报
      ├─ 默认 MVP ──► 模式 P2：EchoGate 半双工 (播报期静音上行，240ms 尾音冷却；悬浮急停按钮常驻)
      ├─ [V2 可选] 集成 WebRTC AEC3 ──► 模式 P3：关闭硬件 AEC，软件 AEC3 + AudioTrack 参考信号
      └─ [实验开关] 仅白名单设备 ──► 模式 P4：MODE_IN_COMMUNICATION + VOICE_COMMUNICATION
                                        + 显式 setCommunicationDevice(BUILTIN_SPEAKER)
                                        + 自检回声能量比 (TTS 期间若麦 RMS 连续超阈值则自动降级回 P2!)
```

---

## 2. 端侧离线 ASR vs 云端流式 ASR 选型对比

### 2.1 端侧离线 ASR 深度剖析

#### A. `sherpa-onnx` + `SenseVoice-Small int8`（MiniSkydive 默认方案）
- **定位**：阿里巴巴 FunAudioLLM 开源的多语言（中/粤/英/日/韩）语音理解模型，MiniSkydive 端侧默认配置；通过 `k2-fsa/sherpa-onnx` 在 Android `arm64-v8a` 纯本地运行。
- **体积与内存** `[官方论文/文档]` `[社区基准/实测]`：
  - `model.int8.onnx`：约 **228–244 MB**（切勿使用 FP32 版 >500 MB）；
  - `tokens.txt`：约 **300 KB**；
  - Native 运行库（`arm64-v8a`）：`libonnxruntime.so` 约 **5.5–6.5 MB** + `libsherpa-onnx-jni.so` 约 **1.0–1.5 MB**（合计 **~7–8 MB**）；
  - 推理期运行内存（RAM）：约 **500–730 MB**（含 ONNX Runtime 内存池开销，**4 GB RAM 低端机存在 LMK 杀进程风险**，建议门槛 ≥ 6 GB RAM）。
- **架构与延迟本质（关键！）**：
  - SenseVoice-Small 是**非自回归（Non-Autoregressive）Encoder-Only** 架构（无 Whisper 的逐步 token 解码开销）。
  - FunAudioLLM 官方报告：10s 音频推理仅 **~70 ms**（服务端 GPU 基准，比 Whisper-Small 快 ~5×、比 Whisper-Large-v3 快 ~15×）`[官方论文/文档: arXiv:2407.04051]`。
  - `sherpa-onnx` 官方 **RK3588 Cortex-A76**（ARM64，类比中高端安卓大核）CPU INT8 基准 `[官方论文/文档]`：
    - 1 线程：**RTF ≈ 0.099**
    - 2 线程：**RTF ≈ 0.065**
    - 3–4 线程：**RTF ≈ 0.049**
    *(换算：2s 指令音频在 3–4 线程 A76 约需 ~100ms 计算时间；低端小核/热降频会显著升高，需真机实测。)*
  - **流式 vs 非流式陷阱**：SenseVoice-Small **本质是非流式（Offline）模型**。在 `sherpa-onnx` 中必须配合 **Silero VAD** 把连续语音切成整段后再送入推理（Simulated Streaming）`[官方论文/文档]`：
    - 若等句末 VAD 触发（300–500ms 静音）再整段推理（~100–250ms），**终句延迟约 400–750ms**；
    - 若每隔 200–400ms 滑动重算当前窗口模拟 Partial，会显著抬高 CPU 占用与发热，难以达到云端真流式或 MiniSkydive 宣传的极低 Partial 延迟（注：公开报道提及 MiniSkydive 宣传端侧局部 ~20ms/系统 ~320ms，但需区分具体硬件与模型测试口径，不可直接等同于普通安卓中端机全量 SenseVoice 实测）。
- **识别率（中英文与中文基准）** `[官方论文/文档: arXiv:2407.04051]`：
  - AISHELL-1 (test) CER：**2.96%**（Whisper-Small: `10.04%`，Whisper-Large-v3: `5.14%`）；
  - AISHELL-2 (test iOS) CER：**3.80%**（Whisper-Small: `8.78%`，Whisper-Large-v3: `4.96%`）；
  - WenetSpeech (Meeting) CER：**7.44%**（Whisper-Small: `25.62%`，Whisper-Large-v3: `18.87%`）；
  - WenetSpeech (Net) CER：**7.84%**（Whisper-Small: `16.66%`，Whisper-Large-v3: `10.48%`）；
  - 内置 ITN（数字格式化）、语种识别、情感与声学事件标签。

#### B. `whisper.cpp`（Tiny / Base INT8/GGML）
- **参数与资源** `[官方论文/文档]` `[社区基准/实测]`：
  - **Whisper Tiny**：~39M 参数，量化磁盘 **~75 MB**，运行 RAM **~273 MB**，移动端 ARM64 RTF 约 **0.1–0.3**；
  - **Whisper Base**：~74M 参数，量化磁盘 **~142 MB**，运行 RAM **~388 MB**，移动端 ARM64 RTF 约 **0.25–0.5**。
- **致命短板**：自回归 Encoder-Decoder + 30s 窗口特性导致首段出字偏滞后；**Tiny/Base 在中文与中英混合命令上准确率显著落后于 SenseVoice-Small，且在噪声/静音下极易产生重复幻觉**。仅适合极低 RAM（≤4 GB）且要求 90+ 小语种支持的场景，**不推荐作为 AirCue 中文手机操控默认引擎**。

#### C. Android 原生 `SpeechRecognizer`
`SpeechRecognizer` 设计初衷是短时搜索查询，并非全双工连续控屏，实操踩坑极大 `[官方论文/文档]` `[社区基准/实测]`：
1. **提示音 Beep（Earcon）无官方关闭 API**：每次 `startListening()` 都会播放系统提示音；连续重启循环会疯狂滴声。民间 `AudioManager.setStreamMute` hack 会误静音其他 App 且在高版本 Android 权限与时序下不可靠。
2. **非连续监听与重启限制**：静默数秒或触发 `ERROR_NO_MATCH` / `ERROR_SPEECH_TIMEOUT` 即停止；高频重连极易报 `ERROR_RECOGNIZER_BUSY`，必须在 `cancel()` 后增加 **~300ms** 缓冲延迟（settle debounce）再重启。
3. **离线模式依赖系统语言包**：`EXTRA_PREFER_OFFLINE = true` 依赖用户在系统设置中提前下载离线包（且国内去 GMS 手机常由各家 OEM 定制语音引擎，API 行为极不一致），否则直接报 `ERROR_LANGUAGE_UNAVAILABLE` / `ERROR_NETWORK`。
4. **“900ms 伪 settle” 坑**：对照 AirCue macOS `Sources/Voice.swift:923`（`appleSettle` 900ms 静音计时器），早期实现曾把未结束的中间态伪造为 `last: true` 送入游标，导致真正的 `isFinal` 或续说修正到达时重放或丢尾 `[AirCue 源码/实测: docs/CptDive-Skydive完整架构与优化开发文档.md:59]`。在 Android `SpeechRecognizer` 上同理，**绝不可把超时 settle 伪造为 `last = true`**，必须传递 `settled = true, last = false`。
5. **线程与清单约束**：`startListening` / `stopListening` / `destroy` 必须在 **Main/UI 线程**调用；Android 11+ (API 30+) 必须在 Manifest 声明 `<queries>` 查询 `RecognitionService`。

### 2.2 云端流式 ASR 与原生端到端 Speech-to-Speech 对比

| 方案 | 协议与音频要求 | 延迟特征 | 关键配置 / 协议特点 | 中英混合 / 口语特性 | 计费与运维特点 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **百炼 `qwen-audio-3.1-asr-flash-streaming`** | WSS `/api-ws/v1/inference`；16kHz 16-bit Mono PCM `[官方论文/文档]` | **`[AirCue 实测]` 建连 190ms，首字 425ms** `[docs/CptDive-Skydive完整架构与优化开发文档.md:247]` | `max_sentence_silence`: 200–6000ms（AirCue 设为 **320ms** `[BailianSpeech.swift:149]`），`vad_model: "near_meeting_16k"`，支持 `language_hints` 与热词 | **强**（中英混杂 App 名/技术词稳，支持多方言） | 共用百炼 Key，**按 Token 计费**（官方：北京输入 ~$0.848/M、输出 ~$0.636/M；新加坡 $0.93/$0.70/M `[官方论文/文档]`）；静默保活 **20 分钟** |
| **百炼 `fun-asr-realtime`** | 同上（WSS 双向流）`[官方论文/文档]` | **`[AirCue 实测]` 建连 162ms，首字 404ms** `[docs/CptDive-Skydive完整架构与优化开发文档.md:247]` | `max_sentence_silence`: 200–6000ms（默认 1300ms `[官方论文/文档]`） | 偏极简高速普通话指令 | 共用百炼 Key，静默保活 **20 分钟** |
| **火山 `volc.seedasr.sauc.duration`**（Seed-ASR 2.0） | WSS `/api/v3/sauc/{mode}`（AirCue 套餐端点 `/api/v3/plan/sauc/bigmodel_async`）；二进制帧 + 可选 gzip；16kHz 16-bit Mono PCM `[官方论文/文档]` | 官方文档称双向流首字约 **~600 ms** `[官方论文/文档: BytePlus]`；推荐分包 100–200ms，AirCue 实测用 **40ms/1280B** 压低上行等待 `[Voice.swift:847]` | `bigmodel_async` 双遍精修（`enable_nonstream: true`）+ `definite` 时间戳，`end_window_size: 320` `[ArkSpeech.swift:100]` | **自然中文口语极强**（顺滑、去语气词、中途改口稳） | 独立火山套餐 Key；**约 130s** 静音轮换 `[docs/CptDive-Skydive完整架构与优化开发文档.md:249]` |
| **OpenAI Realtime / Gemini Live / Qwen-Omni**（原生 S2S） | 支持 **WebRTC**（UDP/Opus）与 **WebSocket**（TCP/PCM） | **WebRTC** 优网络下 **TTFA 约 150–250ms**，比 WS 避免队头阻塞（省数十~数百 ms）`[社区基准/实测]`；**但 AirCue 实测端到端控屏**：`qwen3.8-omni-flash` 耗时 **6.97–10.69s**（TTFT 1.1–2.9s），显著慢于解耦 `qwen4-35b-a3b`（3.94–5.09s，TTFT 773–935ms）`[AirCue 源码/实测: docs/CptDive-Skydive完整架构与优化开发文档.md:235]` | 内置 Server VAD / Semantic VAD、打断 `response.cancel`；OpenAI/Gemini 需考虑网络可达性与 TURN | 端到端情绪/韵律自然，但**工具调用与精确 GUI 坐标控制不如专用视觉 VLM 稳** | 计费高于纯 ASR+轻量 VLM；WebRTC 全量 SDK 会增加 **15–25 MB** APK 体积 (arm64) |

### 2.3 面向 AirCue Android APK 的 ASR 选型建议

| 层级 / 模式 | 选型 | 适用场景 | 理由 |
| :--- | :--- | :--- | :--- |
| **主力默认（在线解耦）** | **百炼 `qwen-audio-3.1-asr-flash-streaming`** / **火山 `volc.seedasr.sauc.duration`** | 95% 日常手机操控 | 零 APK 膨胀、真流式 Partial 支撑 `<200ms` 急停、中英混杂与口语改口精度最佳、与 AirCue 现有协议 100% 对齐 |
| **极速普通话备选** | **百炼 `fun-asr-realtime`** | 纯中文快指令 | 本机实测首字 404ms，同百炼 Key |
| **端侧离线扩展（可选下载）** | **`sherpa-onnx` + `SenseVoice-Small int8` + Silero VAD v5** | 地铁/无网/隐私敏感且 RAM ≥ 6GB | 中文 CER 2.96%、RK3588 3 核 RTF ~0.049；**切勿预装进基础 APK**，通过应用内按需下载（~240 MB）并支持 16KB 页对齐 `.so` |
| **零配置兜底** | **Android 原生 `SpeechRecognizer`**（`EXTRA_PREFER_OFFLINE` 可选） | 无 API Key 初次体验 / 断网且未下 SenseVoice | 零额外体积，但必须在 UI 明确告知「可能伴随提示音与短暂停顿限制」 |
| **全双工实验通道** | **Realtime WebSocket（文本-only 模式）** | 对接 OpenAI / Qwen-Omni / Gemini Live | 避开全量 WebRTC `.so` 15–25MB 膨胀与蓝牙 SCO 降质，复用 `DuplexOmniWSTransport` 的零自回声模式 |

---

## 3. VAD 与语义断句（Turn Detection / Endpointing）

### 3.1 VAD 引擎横向对比

| 维度 | **Silero VAD v5 (ONNX)** | **WebRTC VAD (GMM)** | **自适应能量+频带包络（AirCue `LocalAcousticVAD`）** |
| :--- | :--- | :--- | :--- |
| **模型/库体积** | 模型 **~2.2–2.3 MB**（v4 约 1 MB）+ ONNX Runtime Mobile（约 4–8 MB，若已带 `sherpa-onnx` 则共享）`[官方论文/文档]` | **< 50 KB**（纯 C DSP 代码）`[社区基准/实测]` | **0 KB**（数十行纯 Kotlin）`[AirCue 源码/实测: Sources/UniversalLiveBridge.swift:10]` |
| **采样率** | 严格 **8 kHz 或 16 kHz** `[官方论文/文档]` | 8 / 16 / 32 / 48 kHz `[官方论文/文档]` | 任意（推荐 16 kHz） |
| **帧长 / 窗口** | 16 kHz 下固定 **512 采样（32 ms）** + **64 采样滚动上下文**（总输入张量 576 采样）`[官方论文/文档]` | 10 / 20 / 30 ms `[官方论文/文档]` | 灵活（AirCue 21.3ms，Android 建议 20–32ms） |
| **Android 单核延迟** | **< 1 ms**（典型 0.2–0.5 ms）`[社区基准/实测]` | **<< 0.1 ms** `[社区基准/实测]` | **<< 0.05 ms**（O(n) 纯算术） |
| **输出粒度** | 连续概率 `0.0 – 1.0`（易做双阈值滞回）`[官方论文/文档]` | 布尔值（4 档激进度 0–3）`[官方论文/文档]` | 能量/SNR/频带比 + 自适应底噪 EMA |
| **抗噪能力** | **高**（抗背景音乐、TV 人声、键盘、风噪明显优于传统算法）`[官方论文/文档]` | **低–中**（易被键盘、杯碟撞击、电视噪声误触发）`[社区基准/实测]` | **中**（4 帧连续确认 ~85ms 可过滤单击，难抗背景播客/人声） |

> **选型建议**：基础轻量 APK 可先用 **纯 Kotlin `LocalAcousticVAD`**（0 依赖、纯 JVM 可测，用于起音时间戳捕获与静音预取）；一旦接入 ONNX Runtime（或独立轻量包仅打包 Silero），**优先升级至 Silero VAD v5** 显著降低地铁/办公室场景误唤醒与误打断。

### 3.2 起音（Voice Onset）抖动与 Pre-roll 防吞首字

- **为什么会吞首字**：VAD 无法在 1 个采样点上确认人声（需 2–4 帧连续确认，约 64–128ms，外加噪声滞回）。若确认后才开始向 ASR/WS 推流，用户开口的清辅音（如「打开」的 `d`、「停」的 `t`）已被裁掉。
- **Pre-roll 环形缓冲方案**：
  - 持续运行 `AudioRecord` 写入固定容量环形缓冲区（无 GC 抖动，复用 `ShortArray` / `ByteArray`）；
  - 16 kHz / 16-bit / Mono = **32,000 bytes/s**；
  - **300–500 ms** Pre-roll 仅占 **9,600 – 16,000 bytes**（< 16 KB RAM，成本可忽略）`[工程计算]`；
  - 推荐取 **400 ms（12,800 bytes，对齐 40ms × 10 帧或 32ms × 12 帧 = 384ms）**。
- **与 AirCue `VoiceOnsetSceneTimeline` 零 RTT 对齐**：
  - 记录**首帧候选起音**的 `SystemClock.elapsedRealtimeNanos()`（非确认帧时间！对齐 `Sources/VoiceOnsetTimeline.swift:62`），从而保证「刚才那个 / 上一个」的 `-2..+2` 关键帧回溯误差控制在 `±32–50ms` 内。

### 3.3 语义完句检测（Smart Turn）vs 静态静音窗口权衡

| 断句策略 | 触发延迟 | 误切风险（停顿想词被腰斩） | 额外开销 | 适用场景 |
| :--- | :---: | :---: | :---: | :--- |
| **350 ms 静态静音**（接近 AirCue 当前 320ms 配置 `[BailianSpeech.swift:149]`） | **极快** | **高**（如「帮我把……[停顿 0.4s]……那个文件删了」） | 0 | **必须搭配未完结从句挂起**（`SpeechCommands`）与 **Partial 急停** |
| **520 ms 静态静音** | 中 | 中（早期 AirCue 基线值，用户喊停需干等半秒导致误点发出 `[docs/CptDive-Skydive完整架构与优化开发文档.md:63]`） | 0 | 普通对话 |
| **800 ms 静态静音** | **偏慢**（体感迟钝） | 低 | 0 | 长口述/填表听写模式 |
| **Smart Turn v3（Pipecat 开源语义断句）** | **动态（VAD `stop_secs=200ms` + 12–60ms 推理）** `[官方论文/文档]` | **极低**（识别语气/语调/「那个/嗯」未完结特征抑制误切） | **8 MB (int8 ONNX)**，现代 CPU ~12ms / 低端 ~60ms `[官方论文/文档: Daily/Pipecat]` | **V2 进阶最优解**（注意中文语料覆盖率需实测校验） |

**面向 AirCue Android 的最优折中（MVP 零额外模型）**：
- 云端 ASR 静音切句保持 **`320 ms`**（百炼 `max_sentence_silence=320` / 火山 `end_window_size=320`），Realtime WS `server_vad` 保持 `prefix_padding_ms=140, silence_duration_ms=240` `[AirCue 源码/实测: SkydiveRealtimeSession.swift:94]`；
- **不靠调大静音窗解决误切，而是复用 AirCue 三层机制**：
  1. **Partial 级急停（`<200 ms` 响应）**：命中独立停止词（`停下/别点/stop` 等，排除引号与听写正文）立刻中止执行并调用 `commitLivePartial()` 推进游标防封句二次触发；
  2. **本地 `LocalAcousticVAD` 160ms 静默预取（`silencePrefetch`）**：在封句前 160ms 提前预热截图/窗口状态；
  3. **`SpeechCommands` 未完结从句挂起**：对 `把/将` 处置式悬空、裸动词、`打开我的`、未闭合引号等保持挂起等待下一句拼接，不提前派发。
- V2 若引入 **Smart Turn v3 (8 MB)**：可复用已引入的 ONNX Runtime，仅在 Silero VAD 从有声转静音瞬间触发一次推理，注意**必须专项测试中文短指令（如「返回」「点第一个」「别动」）的误判率**。

### 3.4 Android 14/15 `FOREGROUND_SERVICE_TYPE_MICROPHONE` 与后台录音限制

1. **Manifest 强制声明**（`targetSdk 35`）`[官方论文/文档]`：
   ```xml
   <uses-permission android:name="android.permission.RECORD_AUDIO" />
   <uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
   <uses-permission android:name="android.permission.FOREGROUND_SERVICE_MICROPHONE" />
   <uses-permission android:name="android.permission.MODIFY_AUDIO_SETTINGS" />

   <service
       android:name=".service.AirCueForegroundService"
       android:foregroundServiceType="microphone|mediaProjection"
       android:exported="false" />
   ```
   - 调用 `startForeground(id, notification, activeTypes)` 时，**必须按当前已获授权的能力动态拼装位掩码**；若未拿到 `RECORD_AUDIO` 就传 `FOREGROUND_SERVICE_TYPE_MICROPHONE`，Android 14+ 直接抛 `SecurityException` `[官方论文/文档]`。
2. **While-in-Use 权限与后台启动禁令** `[官方论文/文档]`：
   - `RECORD_AUDIO` 属 while-in-use 权限。App 处于纯后台时禁止冷启动麦克风 FGS，否则抛 `ForegroundServiceStartNotAllowedException` 或报 `"Foreground service started from background can not have location/camera/microphone access"`。
   - **`AccessibilityService` 不具备绕过 while-in-use 麦克风限制的万能豁免**。
   - **Android 15 收紧 `SYSTEM_ALERT_WINDOW` 豁免**：仅当 App **当前屏幕上有可见的 `TYPE_APPLICATION_OVERLAY` 窗口** 时，才允许从后台拉起 FGS；悬浮窗被隐藏/折叠/透明不可见时触发必崩 `[官方论文/文档]`。
3. **生命周期与隐私联动**：
   - 通知栏常驻「正在聆听 / 停止」操作；监听用户上划/点击停止（Android 13/14+ Task Manager Stop）；
   - 对接 `AudioInputGuard` 语义：**锁屏（`ACTION_SCREEN_OFF` / `isKeyguardLocked`）、切入密码管理器或 `FLAG_SECURE` 界面时，立即将上行切换为静音/暂停并清空 `VoiceOnsetTimeline` 缓存**。

---

## 4. 面向 AirCue Android APK 的具体音频链路参数建议

> 以下为 `[工程设计目标]`（对齐 AirCue `Sources/` 实测参数并适配 Android `AudioRecord` / 蓝牙 / FGS 约束），供 `voice-engineer`、`arch-lead`、`android-sys` 直接写入 RFC 与常量配置。

| 参数项 | 推荐默认值 | 允许范围 / 备选 | 工程说明与对齐依据 |
| :--- | :--- | :--- | :--- |
| **采集采样率 / 位深 / 声道** | `16000 Hz` / `PCM 16-bit` / `MONO` | 如部分老旧 HAL 拒绝 16kHz，回退 `48000 Hz` 后本地整数 3:1 降采样 | 对齐百炼/火山/Silero/SenseVoice 原生输入，避免反复重采样 |
| **默认 AudioSource / Mode** | `VOICE_RECOGNITION` + `MODE_NORMAL` | 仅白名单外放全双工试验切 `VOICE_COMMUNICATION` + `MODE_IN_COMMUNICATION` | 避免破坏蓝牙 A2DP 与音量曲线变成 `STREAM_VOICE_CALL` |
| **AudioRecord 底层缓冲** | `max(minBufferSize * 2, 6400 bytes)`（≥ 200ms 硬件缓冲） | 2×–4× `minBufferSize` | 防止 GC 或低端机调度抖动引发 overrun 丢帧 |
| **内部读取帧长** | **`32 ms`（512 samples / 1024 bytes）**（Silero v5 原生）或 **`20 ms`（320 samples / 640 bytes）**（能量 VAD/WebRTC） | 20–32 ms | 与 Silero VAD v5（512+64 采样上下文）零额外切包完美对齐 |
| **WS 上行发送分块** | **`40 ms`（640 samples / 1280 bytes）** | 火山若遇服务端限流/弱网抖动可合包至 `100 ms`（3200 B） | 对齐 AirCue `Sources/Voice.swift:847` & `DuplexOmniWSTransport.swift:22` |
| **Pre-roll 环形缓冲** | **`384 ms`（12 帧 × 32ms = 12,288 bytes）** | 320–512 ms（10–16 KB） | 纯静态 `ByteArray` 环形数组零分配，防吞首字辅音 |
| **本地能量 VAD（无 ONNX 兜底）** | `onsetConsecutiveFrames = 3`（~96ms @ 32ms）、`snrLinear = 2.82`（+9dB）、`minVoiceRMS = 0.012`、`minVoiceBandRatio = 0.35`、`silencePrefetch = 160ms`、`offsetSilence = 300ms` | 可调灵敏度档位 | 对齐 AirCue `LocalAcousticVAD` `[UniversalLiveBridge.swift:18-27]`，按帧长换算帧数 |
| **Silero VAD v5（启用 ONNX 时）** | 起音阈值 `0.50`、结束滞回 `0.35`、`minSilenceMs = 300`、`minSpeechMs = 120` | 噪声环境上调起音至 `0.60–0.65` | 双阈值滞回防抖动；64 采样上下文严禁跨静音 reset 丢失 |
| **AEC 回退策略** | **P0 耳机直通 → P1 A2DP+机身麦+EchoGate → P2 外放 EchoGate（默认） → P3 WebRTC AEC3（V2） → P4 白名单硬件 AEC** | 自检回声超标自动降级至 P2 | 绝不叠加硬件 AEC 与软件 AEC；退出会话必须复原 `clearCommunicationDevice()` 与 `MODE_NORMAL` |
| **TTS EchoGate 尾音冷却** | **`240 ms`**（区间 220–300ms） | 强混响/外放较大声时放宽至 `320 ms` | 对齐 AirCue `EchoGate` `220ms` `[Voice.swift:435]` 并略留 Android 音频输出缓冲余量 |
| **云端 ASR 静音切句** | 百炼 `max_sentence_silence = 320 ms`；火山 `end_window_size = 320 ms`；Realtime `server_vad: prefix=140ms / silence=240ms` | 填表/听写模式可临时放宽至 `800 ms` | 对齐 `BailianSpeech.swift:149`、`ArkSpeech.swift:100`、`SkydiveRealtimeSession.swift:94` |
| **Partial / Final 急停阈值** | **Partial 即时急停词**（排除引号/听写正文）命中即 `<200 ms` 停动作并立刻 `commitLivePartial()`；**Final 专用单字/短词**（`停/取消/等等/先别`）仅整句终态触发 | 目标延迟：Partial 端到端急停 `<200 ms`（声学至取消派发） | 对齐 `Sources/SpeechCommands.swift:6-17` 防误杀与防二次触发 |
| **`TranscriptCursor` 容错** | `begin_time` 抖动容忍 **`±350 ms`**；迟到重复终句丢弃窗口 **`250 ms`**；二遍精修锚点回搜（settled 放宽 +10 字符）；**`settled` 绝不伪造 `last=true`** | 代理对/CodePoint 安全切片 | 完整修复 `docs/CptDive-Skydive完整架构与优化开发文档.md:57-59` 缺陷 |
| **音频背压与连接保活** | 发送队列上限 **`64` 块 × 40ms（= 2.56 s）**；物理输入/锁屏时注入全零静音帧保持心跳；百炼 **20 min** / 火山 **130 s** 空闲轮换；重试退避 `[400, 900, 1800] ms`（最多 3 次） | 队列满时明确告警而非静默丢命令 | 对齐 `DuplexOmniWSTransport.swift:24` 与 `Voice.swift:897` |
| **Native 库打包规范** | 基础 APK **仅包含 `arm64-v8a`** 轻量层（0 模型）；如引入 Silero/AEC3/SenseVoice `.so`，全部强制 **16 KB ELF 页对齐** | `SenseVoice-Small int8` (~240 MB) 走独立按需下载 | 兼容 Android 15+ 并控基础安装包体积 |

---

## 5. 风险清单与待真机实测验证项

由于当前研发环境无真机/模拟器连接，以下事项**必须列入真机测试矩阵**（建议覆盖：Pixel、Samsung OneUI、Xiaomi HyperOS、ColorOS/OriginOS、HarmonyOS 各 1 台）：

1. **硬件 AEC 静默失效检测**：在小米/三星外放 TTS 播报最大音量 70% 时测试 P4 是否回声自触发，验证自检降级至 P2 是否及时（<500ms）。
2. **`AudioManager` 路由与音量曲线恢复**：验证进入/退出会话及进程被强杀场景下，`MODE_NORMAL` 与蓝牙 A2DP 立体声是否正常恢复。
3. **蓝牙耳机三形态切换延迟**：实测 A2DP 切 SCO 与 LE Audio（LC3）在 `setCommunicationDevice()` 后的首帧就绪耗时及是否吞首句。
4. **Silero VAD v5 / Smart Turn v3 中文误切率**：采集办公嘈杂/地铁/短视频外放背景下的 50 条中文控屏短指令（「停一下」「返回」「选第三个」「打开微信并搜索……」）评测起音吞字率与句中误切率。
5. **`sherpa-onnx` SenseVoice-Small int8 Android 实测**：记录骁龙 8 系 / 7 系 / 中端芯片 2–4 线程 RTF、峰值 PSS 内存、10 分钟连续运行温升/降频与 VAD 分段体感延迟。
6. **Android 14/15 前台服务合规压力测试**：从隐藏浮窗 / 熄屏 / `AccessibilityService` 回调冷启动录音 FGS，验证无 `ForegroundServiceStartNotAllowedException` / `SecurityException`。
7. **原生 `SpeechRecognizer` 兜底提示音与连续重启**：验证不同 OEM（小米/华为/OPPO/Google）在 `ERROR_NO_MATCH` 后 300ms settle 重启是否稳定、是否爆 `ERROR_RECOGNIZER_BUSY`。

---

## 6. 参考资料与来源索引

### 仓库内部源码与实测基准
- `Sources/Voice.swift`（`TranscriptCursor`、`EchoGate` `220ms`、`sendFrames` `1280B/40ms`、`appleSettle` `900ms`、重连退避 `[400, 900, 1800]ms`）
- `Sources/BailianSpeech.swift`（`qwen-audio-3.1-asr-flash-streaming` / `fun-asr-realtime`、`max_sentence_silence: 320`、`vad_model: near_meeting_16k`）
- `Sources/ArkSpeech.swift`（`volc.seedasr.sauc.duration`、`end_window_size: 320`、`enable_nonstream: true`）
- `Sources/SpeechCommands.swift`（`SpeechBargeIn` Partial/Final 急停词表与 `SpeechCommands` 未完结从句挂起）
- `Sources/UniversalLiveBridge.swift`（`LocalAcousticVAD` 默认参数）
- `Sources/DuplexOmniWSTransport.swift`（`modalities: ["text"]` 零自回声、40ms/1280B、64 块背压队列）
- `Sources/SkydiveRealtimeSession.swift`（`prefix_padding_ms: 140`、`silence_duration_ms: 240`）
- `Sources/VoiceOnsetTimeline.swift`（声学起音时间戳对齐、`±80ms` 匹配、`maxScenes = 28`）
- `Sources/AudioInputGuard.swift`（锁屏静音与 1.25s 物理键盘敲击防误触）
- `docs/CptDive-Skydive完整架构与优化开发文档.md`（游标 4 大缺陷、本机 ASR/VLM/Omni 实测时延表）

### 外部官方文档、论文与开源基准
1. **FunAudioLLM / SenseVoice 论文（arXiv:2407.04051）**：[https://arxiv.org/abs/2407.04051](https://arxiv.org/abs/2407.04051)（SenseVoice-Small 架构、10s/70ms、AISHELL-1/2、WenetSpeech CER 基准）
2. **FunAudioLLM/SenseVoice 开源仓**：[https://github.com/FunAudioLLM/SenseVoice](https://github.com/FunAudioLLM/SenseVoice)
3. **k2-fsa/sherpa-onnx 官方文档 & RK3588 SenseVoice 基准**：[https://k2-fsa.github.io/sherpa/onnx/sense-voice/index.html](https://k2-fsa.github.io/sherpa/onnx/sense-voice/index.html) / [https://github.com/k2-fsa/sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx)
4. **snakers4/silero-vad (Silero VAD v5)**：[https://github.com/snakers4/silero-vad](https://github.com/snakers4/silero-vad)（~2.2–2.3 MB ONNX、16kHz 512+64 采样窗口）
5. **Pipecat / Smart Turn v3**：[https://github.com/pipecat-ai/smart-turn](https://github.com/pipecat-ai/smart-turn) 与 [Daily Smart Turn v3 发布说明](https://www.daily.co/blog/announcing-smart-turn-v3-with-cpu-inference-in-just-12ms/)（8 MB int8、12–60ms CPU 推理）
6. **whisper.cpp**：[https://github.com/ggml-org/whisper.cpp](https://github.com/ggml-org/whisper.cpp)（Tiny/Base 模型体积与 RAM 占用）
7. **阿里云百炼 / DashScope 实时 ASR & `max_sentence_silence` (200–6000ms)**：[阿里云文档](https://help.aliyun.com/zh/model-studio/) / [Alibaba Cloud Model Studio](https://www.alibabacloud.com/help/en/model-studio/)
8. **火山引擎 / BytePlus Seed-ASR 2.0 (`volc.seedasr.sauc.duration`)**：[BytePlus Speech Streaming ASR Docs](https://docs.byteplus.com/en/docs/byteplus-voice/docs-streaming-asr)
9. **Android 官方音频路由与 `setCommunicationDevice()` / LE Audio**：[Android Developers — AudioManager](https://developer.android.com/reference/android/media/AudioManager) 与 [LE Audio](https://developer.android.com/develop/connectivity/bluetooth/ble-audio/overview)
10. **Android `AudioPlaybackCapture` (Android 10+)**：[Android Developers — AudioPlaybackCapture](https://developer.android.com/media/platform/av-capture)
11. **Android 14/15 前台服务类型与后台限制**：[Android Developers — Foreground service types](https://developer.android.com/develop/background-work/services/fgs/service-types) 与 [Android 15 behavior changes](https://developer.android.com/about/versions/15/behavior-changes-15)
12. **Android 15 16 KB Page Size 对齐**：[Android Developers — Support 16 KB page sizes](https://developer.android.com/guide/practices/page-sizes)
13. **WebRTC AEC3 源码**：[WebRTC Audio Processing / AEC3](https://webrtc.googlesource.com/src/+/refs/heads/main/modules/audio_processing/aec3/)
14. **MiniSkydive (MiG-NJU)**：[https://github.com/MiG-NJU/MiniSkydive](https://github.com/MiG-NJU/MiniSkydive)
