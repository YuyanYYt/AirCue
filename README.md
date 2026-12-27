<p align="center">
  <img src="docs/assets/aircue-logo.png" width="120" height="120" alt="AirCue Logo" />
</p>

<h1 align="center">AirCue</h1>

<p align="center">
  <strong>你开口说话，它看懂屏幕并替你操作</strong><br/>
  面向 macOS 14+ 的原生菜单栏实时语音与视觉桌面助手
</p>

<p align="center">
  <strong>简体中文</strong> | <a href="README.en.md">English</a>
</p>

<p align="center">
  <a href="https://github.com/YuyanYYt/AirCue/releases/latest">
    <img src="https://img.shields.io/badge/Release-v0.6.2-007AFF?style=flat-square" alt="Release v0.6.2" />
  </a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-1D1D1F?style=flat-square&logo=apple" alt="macOS 14+ Apple Silicon" />
  <img src="https://img.shields.io/badge/Stack-Swift%205%20%2B%20Rust-F05138?style=flat-square" alt="Swift 5 + Rust" />
  <a href="#基准测试skydive-arena">
    <img src="https://img.shields.io/badge/Skydive--Arena%20Core%203-807.0-34C759?style=flat-square" alt="Skydive-Arena Core 3: 807.0" />
  </a>
  <a href="#开源协议">
    <img src="https://img.shields.io/badge/License-MIT%20OR%20Apache--2.0-blue?style=flat-square" alt="License: MIT OR Apache-2.0" />
  </a>
</p>

<p align="center">
  <a href="#核心特性">核心特性</a> ·
  <a href="#基准测试skydive-arena">基准测试</a> ·
  <a href="#快速安装">快速安装</a> ·
  <a href="#模型配置">模型配置</a> ·
  <a href="#架构概览">架构概览</a> ·
  <a href="#源码构建">源码构建</a> ·
  <a href="#开源协议">开源协议</a>
</p>

---

**AirCue** 是一款轻量级、常驻菜单栏的 macOS 原生多模态桌面助手，基于 **Swift 5 / AppKit** 与 **Rust 安全内核**构建。它通过实时语音与屏幕视觉理解当前工作界面，自主规划并执行点击、输入、搜索、滚屏、多步任务编排或「只标不点」的屏幕标注教学，且在任意时刻支持语音打断与人工接管。

AirCue 采用开放的多模型接入架构，可自由组合 WebRTC 实时音视频模型、Realtime WebSocket、流式语音识别与任意 OpenAI 兼容视觉大模型，所有配置与运行数据均在本地保存。

---

## 核心特性

### 实时语音与打断控制
- **全双工 Live 交互**：支持 WebRTC 音视频与 Realtime WebSocket 双向通道，也支持流式 ASR 搭配任意视觉模型，边说边看边做。
- **即时打断与中途纠偏**：检测到新语音立即冻结待执行动作并释放键鼠；按下 `⌃⌥ 空格` 可在任务执行中途输入文字补充要求，全局 `Esc` 随时急停。
- **防误触音频门控**：内置物理键盘敲击 `1.25 s` 防误触静音门控（仅在空闲时过滤敲击声，不打断已开口语音，同时向识别流注入静音帧保护尾静音切句与长连接保活），系统锁屏时自动静音。

### 高精度视觉执行与反思纠偏
- **14px 对齐采集与双坐标系支持**：桌面截图自动对齐至 14 像素倍数，兼容 `0..1000` 归一化坐标与 `原图像素 W×H` 两种输出体系，消除宽屏缩放带来的纵横比偏移。
- **逐拍红十字标定 + 共享 KV 按需反思**：每次指针动作后在离屏画面叠加窗口绑定的红十字落点标记；常规顺畅路径由快脑低延迟直出，仅在连续点偏或停滞时复用同一 KV 前缀按需触发低思考复核，精准破局而不拖慢简单任务。
- **键盘优先与表单微批**：优先走原生快捷键，并在多栏表单输入场景支持 `click → text → TAB → text` 微批执行，同时禁止无核验的连续盲点提交；支持 15 秒同窗内「再滚一下 / 再翻一页」自然续滚。
- **地址栏防误跳与落点校准**：通过 macOS Accessibility 严格回读地址栏文本，自动剥离浏览器行内补全后缀后再回车，结合本地 Vision OCR 复核点击目标。

### 本地安全边界与屏幕引导
- **毫秒级 Rust 安全策略内核**：`< 1 ms` 完成动作 Schema 校验与两层不可逆操作识别，自动拦截密码管理器操作、高危终端命令及支付/删除类风险动作（防字符插入与变体选择符绕过），并提供低/中/高三级确认卡片。
- **屏幕引导模式（只标不点）与浮动便签**：独立透明标注层支持矩形、圆、弧、箭头、折线与文本标注，鼠标可穿透且不会进入下一帧截屏；内置持久化磨砂玻璃便签浮窗。

---

## 基准测试（Skydive-Arena）

### 基准说明与出处

以下端到端评测采用 [**Skydive-Arena**](https://github.com/MiG-NJU/MiniSkydive/blob/main/skydive-arena/README.zh-CN.md) —— 由**南京大学 MiG 实验室（[MiG-NJU / MiniSkydive](https://github.com/MiG-NJU/MiniSkydive) 团队）**在论文 [*MiniSkydive: Exploring Open-Source Full-Duplex Agents for Real-Time Computer Use and Interaction* (arXiv:2612.35593)](https://arxiv.org/pdf/2612.35593) 中发布并开源的实时桌面交互基准（[Hugging Face 在线体验](https://huggingface.co/spaces/lxysl/skydive-arena)）。

与思考时冻结环境的离线桌面基准不同，Skydive-Arena 通过**非阻塞世界时钟**驱动连续动画与语音流，覆盖 **5 大维度、13 项任务**（A 动态视觉 / B 音视频协同 / C 实时协作 / D 长程记忆 / E 综合挑战），采用统一黑盒「画面 + 音频输入 / 键鼠输出」接口与**千分制客观程序化判分**。

> **评测口径说明**：
> 1. 官方榜单中的 MiniSkydive、Baseline CUA、Open-Skydive 与 Freefall 均统一使用 `DeepSeek-V4.1-Flash` 作为视觉基座；AirCue 在同一视觉模型下通过黑盒评测端复现架构策略，所有成绩直接由 Skydive-Arena 官方结算页导出。
> 2. 为公平对比项目架构能力，下方所有分数均取**相同模型下的各题历次最佳成绩**；主对比聚焦最具代表性的核心 3 题——**`C1 Stop`（实时语音叫停）**、**`C2 Studio`（语音+画布协作）**与 **`E2 Desk`（长程电子表格）**，文末折叠表附全量 13 题明细。

---

### 1. 与自身原版本的对比：得分跃升与 Token 减少率（同基座 `DeepSeek-V4.1-Flash`）

在视觉基座完全相同的前提下，AirCue 从初版单通道（`v0.5`）演进至双通道实时版（`v0.6.1`）与当前版本（`v0.6.2`：14px 原图像素坐标 + 逐拍红十字 + 共享 KV 按需反思 + 键盘优先微批），实现了**得分翻倍增长与 Token、耗时同步大幅下降**：

- **核心 3 题均分**：`293.7` → **`807.0`**（提升 **`2.75×`**，较 `v0.6.1` 再提升 `2.03×`）
- **视觉主模型 Token 减少率**：`505.5 万` → **`185.1 万`**（**减少 `63.4%`**，共享 KV 前缀缓存命中率达 `49.3%`）
- **总 Token 减少率（含实时语音通道）**：`505.5 万` → **`272.2 万`**（**净减少 `46.2%`**，较 `v0.6.1` 双通道再减少 `16.6%`）
- **单分 Token 成本**：`17.2k / 分` → **`3.4k / 分`**（**下降 `80.4%`**）；3 题总耗时从 `1007.7 s` 缩短至 **`676.7 s`（缩短 `32.8%`）**

<p align="center">
  <img src="docs/assets/benchmark-evolution.png" width="100%" alt="AirCue 版本演进与 Token 减少率对比图" />
</p>

| AirCue 版本 | C1 Stop | C2 Studio | E2 Desk | **3 题均分 ↑** | 视觉 Token（减少率） | **总 Token（减少率）↓** | 3 题耗时（变化） |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| AirCue v0.5（原版基线 · ASR） | 541 | 201 | 139 | 293.7 | `505.5 万`（基线） | `505.5 万`（基线） | `1007.7 s`（基线） |
| AirCue v0.6.1（单通道 ASR · KV 增量） | 295 | 41 | 128 | 154.7 | `239.4 万`（**-52.6%**） | `239.4 万`（**-52.6%**） | `1076.0 s`（+6.8%） |
| AirCue v0.6.1（双通道 Omni） | 549 | 288 | 358 | 398.3 | `251.9 万`（**-50.2%**） | `326.5 万`（**-35.4%**） | `890.2 s`（-11.7%） |
| **AirCue v0.6.2（当前版本）** | **747** | **802** | **872** | **807.0**（**2.75×**） | **`185.1 万`（-63.4%）** | **`272.2 万`（-46.2%）** | **`676.7 s`（-32.8%）** |

---

### 2. 与主流 Skydive 及开源桌面智能体项目对比

在相同的 `DeepSeek-V4.1-Flash` 视觉基座下，**AirCue v0.6.2** 核心 3 题均分达到 **`807.0`**，大幅领先 **Baseline CUA（`678.3`）**、**Open-Skydive（`561.3`）**、**Freefall（`515.3`）** 等开源方案，达到 **MiniSkydive（`831.0`）** 的 **`97.1%`**；其中 **`C1 Stop` 取得 `747` 分**，在开源桌面 Agent 项目中排名第一。

<p align="center">
  <img src="docs/assets/benchmark-comparison.png" width="100%" alt="主流 Skydive 与开源桌面智能体项目横向对比图" />
</p>

| 项目 | 类别 | 视觉基座 | C1 Stop | C2 Studio | E2 Desk | **3 题均分 ↑** |
| :--- | :--- | :--- | :---: | :---: | :---: | :---: |
| *Skydive* | *闭源专有系统（参考）* | *闭源专有* | *972* | *938* | *989* | *966.3* |
| **MiniSkydive** | 开源全双工桌面 Agent（南京大学 MiG-NJU） | `DeepSeek-V4.1-Flash` | 680 | **889** | **924** | **831.0** |
| **AirCue v0.6.2 (Ours)** | **开源原生 macOS 桌面助手** | `DeepSeek-V4.1-Flash` | **747** | 802 | 872 | **807.0** |
| Baseline CUA | 标准慢思考 CUA 架构 | `DeepSeek-V4.1-Flash` | 347 | 841 | 847 | 678.3 |
| Open-Skydive | 开源实时桌面 Agent | `DeepSeek-V4.1-Flash` | 742 | 306 | 636 | 561.3 |
| Freefall | 开源实时桌面 Agent | `DeepSeek-V4.1-Flash` | 450 | 627 | 469 | 515.3 |
| AirCue v0.5（原版基线） | 初始单通道版本 | `DeepSeek-V4.1-Flash` | 541 | 201 | 139 | 293.7 |
| GUI-Owl-1.5 | 开源 GUI Agent 项目 | `GUI-Owl-1.5-32B` | 43 | 14 | 192 | 83.0 |
| OpenCUA | 开源 GUI Agent 项目 | `OpenCUA-72B` | 58 | 10 | 70 | 46.0 |

<details>
<summary><strong>展开查看：Skydive-Arena 全量 13 题主流开源项目得分对照表</strong></summary>

<br/>

以下对照 Skydive-Arena 全量 13 题官方项目榜单。其中 **AirCue（`DeepSeek-V4.1-Flash` 最佳）** 合并了 `v0.6.2` 在 C1/C2/E2 的最佳成绩与其余 10 题的初版基线成绩（其余 10 题尚未在 `v0.6.2` 架构下复跑）；同时附 AirCue 初版全量 13 题（`GLM-5.4`）参考成绩（全量均分 `316.6`，其中 `B1 That` 达到 **`579`**，领先 MiniSkydive `+249` 分）。

| 项目 | A1 Cups | A2 Peng. | B1 That | B2 Chor. | B3 Foley | C1 Stop | C2 Stud. | D1 Cour. | D2 Fest. | E1 Duet | E2 Desk | E3 Mask | E4 Robot | **13 题均分 ↑** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| *Skydive（闭源参考）* | *768* | *716* | *994* | *430* | *938* | *972* | *938* | *1000* | *982* | *754* | *989* | *799* | *311* | *814.7* |
| **MiniSkydive** | **355** | 316 | 330 | 93 | 52 | 680 | **889** | **934** | **546** | **37** | **924** | **277** | **456** | **453.0** |
| Baseline CUA | 227 | **406** | 130 | 0 | 13 | 347 | 841 | 753 | 426 | 11 | 847 | 209 | 246 | 342.8 |
| **AirCue（初版全量 · `GLM-5.4`）** | 174 | 268 | **579** | 0 | 0 | 378 | 758 | 764 | 198 | 31 | 894 | 72 | 0 | 316.6 |
| **AirCue（`DeepSeek-V4.1-Flash` · 含 v0.6.2 C1/C2/E2）** | 260 | 55 | 132 | 4 | 0 | **747** | 802 | 163 | 35 | 21 | 872 | 2 | 0 | 237.9 |
| Open-Skydive | 171 | 257 | 128 | **96** | **62** | 742 | 306 | 307 | 40 | 14 | 636 | 189 | 0 | 226.8 |
| Freefall | 163 | 241 | 0 | 10 | 0 | 450 | 627 | 285 | 132 | 2 | 469 | 226 | 0 | 200.4 |
| GUI-Owl-1.5 | 156 | 39 | 184 | 0 | 0 | 43 | 14 | 170 | 0 | 7 | 192 | 0 | 0 | 61.9 |
| OpenCUA | 45 | 86 | 127 | 0 | 0 | 58 | 10 | 32 | 0 | 0 | 70 | 3 | 0 | 33.2 |

</details>

---

### 3. macOS 原生端运行时延实测

除 Skydive-Arena 外，以下为 Apple Silicon（macOS 14+）原生客户端的本地执行与通信埋点实测：

| 测量项 | 中位数 / 实测值 | 说明 |
| :--- | :---: | :--- |
| 本地 Rust 安全策略审查（`safety.finished`） | **`< 1 ms`**（最快 `0.1 ms`） | JSON Schema 校验 + 两层高危操作拦截 |
| 目标窗口预检（`target.preflight`） | **`12 ms`** | 焦点与控件状态核对，避免重复截屏 |
| 单步按键派发 / 独立虚拟指针滑行 | **`44 ms` / `101 ms`** | 60/120fps `DisplayLink` 丝滑过渡，空闲零 CPU |
| 窗口画面采集（`SCStream` `capture`） | **`128 ms`**（最快 `32 ms`） | 14px 对齐高清采集 |
| Realtime WebSocket 握手确认 | **`522 ms`** | 含会话初始化与工具声明确认 |
| WebRTC 音视频建连（`webrtc.connected`） | **`672 ms`** | 含 SDP 协商与媒体轨就绪 |
| `v0.6.2` 端到端模拟任务（`Responses` + `原图像素`） | **`4.45 s`**（4 步 / 0 重试） | `DeepSeek-V4.1-Flash` 单步约 `0.85–1.34 s` |

---

## 快速安装

### 方式一：下载官方安装包

前往 [GitHub Releases](https://github.com/YuyanYYt/AirCue/releases/latest) 下载最新版（需要 **macOS 14.0 Sonoma 及以上**、**Apple Silicon**）：

- **磁盘镜像（推荐）**：下载 `AirCue-v0.6.2-macos-arm64.dmg`，双击后将 `AirCue.app` 拖入 `Applications`。
- **压缩包**：下载 `AirCue-v0.6.2-macos-arm64.zip`，解压后移入 `/Applications`。
- 同页附有 `SHA256SUMS.txt` 可用于核验安装包完整性。

> **首次打开提示**：当前发布包使用本地签名，未经 Apple 公证。如系统拦截，请先核对校验值，再参考 [Apple 支持文档](https://support.apple.com/zh-cn/102445) 在「系统设置 → 隐私与安全性」中选择「仍要打开」。

### 方式二：让 AI 助手帮你安装配置

把下方文字发给本机 AI 助手即可引导完成安装、权限检查与模型配置（密钥请始终只在 AirCue 设置界面内输入）：

```text
请在这台 Mac 上帮我安装 AirCue，配好语音和视觉 API，并带我试用一次。
请先阅读安装指南
https://raw.githubusercontent.com/YuyanYYt/AirCue/main/docs/INSTALL_AGENT.md
检查兼容性和已有安装，保留原有配置。需要下载时，请校验官方最新版安装包。
问我用哪家模型服务、说什么语言。没有 API 时，带我了解开通方式和费用。
帮我选模型、填写服务地址和模型 ID，并按所选模型自动配好对应的坐标系（0..1000 或原图像素）；试用标注如有偏移请帮我切换校准。
由我在本机授权和输入密钥，不要索取密钥。
联网测试前，说明会发送什么并征得我同意。
最后分别告诉我安装、权限、API 调用、坐标系校准和语音看屏测试的结果。
```

### 系统权限

启动后点击顶部菜单栏 AirCue 图标 → **系统权限**，或在 **系统设置 → 隐私与安全性** 中开启：

1. **辅助功能（Accessibility）**：读取窗口控件结构并派发键鼠动作（必需）。
2. **屏幕与系统音频录制（Screen Recording）**：在执行任务或 Live 看屏时采集窗口画面（必需）。
3. **麦克风（Microphone）**：语音输入与实时打断（必需）。
4. **语音识别（Speech Recognition）**：仅在使用 macOS 系统听写时需要。

---

## 模型配置

点击菜单栏 **AirCue 图标 → 模型方案**，点击 **空白导入** 新建方案（或 **复制** 派生方案），填写服务地址、模型 ID 与 API 密钥后点击 **保存并启用**。支持保存多套方案并通过菜单栏一键热切换。

### 三种组合模式

| 模式 | 语音通道 | 视觉与定位 | 适用场景 |
| :--- | :--- | :--- | :--- |
| **WebRTC · 共用实时模型** | WebRTC 实时音视频 | 同一实时模型看屏执行，可选配高清独立定位模型兜底 | **延迟最低**，推荐日常全双工交互 |
| **WebRTC · 独立视觉模型** | WebRTC 实时语音 | 独立 Chat / Responses / WebSocket 视觉模型 | 实时语音打断 + 高精度视觉定位 |
| **ASR + 视觉模型** | 系统听写 / HTTP / WebSocket 流式识别 | 任意 OpenAI 兼容 Chat / Responses / WebSocket 视觉模型 | **自由度最高**，可接入任意大模型 API |

### 关键配置项说明

- **坐标系（视觉模型 / 独立定位）**：
  - `0..1000 归一化`：适用于豆包、千问等输出千分比坐标的模型。
  - `原图像素 W×H`：适用于 DeepSeek、GLM、OpenAI 等更擅长直接输出图像像素坐标的模型，可显著减少宽屏坐标偏移。
- **高级设置**：支持切换工具调用 / JSON 输出格式、思考等级与思考参数风格、启用快慢双脑并行规划，以及按需长期偏好记忆（随时可清空）。
- **状态诊断**：可执行 `/Applications/AirCue.app/Contents/MacOS/AirCue --status` 查看当前模型配置与权限状态。

### 常用快捷键

| 快捷键 | 功能 |
| :--- | :--- |
| `⌥ 空格` | 短按切换持续聆听；ASR 模式下按住超过 `0.5 s` 松开即对讲 |
| `⌃⌥ 空格` | 呼出顶部悬浮指令条（支持任务中途文字插话纠偏） |
| `Esc` | 全局急停，立即中止当前任务并释放键鼠状态 |

---

## 架构概览

| 模块 | 实现 | 职责 |
| :--- | :--- | :--- |
| **原生交互层** | Swift 5 · SwiftUI · AppKit · QuartzCore | 纯菜单栏常驻、60/120fps 虚拟指针、穿透标注层与浮动便签 |
| **屏幕与音频采集** | ScreenCaptureKit · AVAudioEngine · Vision | 14px 对齐高清采帧、VAD 分句、敲击防误触门控与锁屏静音 |
| **双通道通信层** | LiveKitWebRTC · URLSessionWebSocket | WebRTC 音视频 Live、Realtime WebSocket、HTTP Chat / Responses SSE |
| **执行与记忆引擎** | SharedKVMemory · ActionFeedback · DualBrain | 共享前缀增量 KV、逐拍红十字标定、按需低思考反思与三层记忆 |
| **本地安全内核** | Rust (`Core/src/lib.rs`, `libcptdive_core`) | `< 1 ms` 动作 Schema 校验、绘图 DSL 解析与两层不可逆风险门控 |
| **本地存储** | JSON (`0600`) · SQLite WAL · JSONL | 配置与密钥本地隔离存放、脱敏任务历史、2 GB 自动轮转诊断日志 |

---

## 源码构建

环境要求：**macOS 14+（Apple Silicon）**、Xcode Command Line Tools（Swift 5）、Rust `>= 1.85`（或运行 `python3 Scripts/bootstrap-rust.py` 自动准备）。

```bash
# 运行核心单元测试（Rust 安全内核 + Swift 核心与全套回归测试）
Scripts/test-core.sh

# 运行专项离线测试
Scripts/test-core.sh --live
Scripts/test-core.sh --model-config
Scripts/test-core.sh --app-routing
Scripts/test-core.sh --click-alignment

# 首次构建初始化本地签名身份（已有本地签名可跳过）
python3 Scripts/sign-local.py init

# 编译、打包并校验 dist/AirCue.app
./build.sh
codesign --verify --strict --verbose=2 dist/AirCue.app
```

---

## 致谢

- 感谢 **南京大学 MiG 实验室（[MiG-NJU / MiniSkydive](https://github.com/MiG-NJU/MiniSkydive)）** 开源 [**Skydive-Arena**](https://github.com/MiG-NJU/MiniSkydive/blob/main/skydive-arena/README.zh-CN.md) 实时交互基准与技术报告，为桌面智能体架构演进提供了客观的定量评测标尺。

## 开源协议

本项目基于 **MIT** 与 **Apache License 2.0** 双重开源协议（`MIT OR Apache-2.0`）发布：

- [MIT License](LICENSE-MIT)
- [Apache License, Version 2.0](LICENSE-APACHE)
