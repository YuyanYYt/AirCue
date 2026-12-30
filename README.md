<p align="center">
  <img src="docs/assets/aircue-logo.png" width="120" height="120" alt="AirCue Logo" />
</p>

<h1 align="center">AirCue</h1>

<p align="center">
  <strong>你开口说话，它看懂屏幕并替你操作</strong><br/>
  面向 <strong>macOS 14+</strong> 与 <strong>Android 11–16</strong> 的实时语音与视觉助手
</p>

<p align="center">
  <strong>简体中文</strong> | <a href="README.en.md">English</a>
</p>

<p align="center">
  <a href="https://github.com/YuyanYYt/AirCue/releases/latest">
    <img src="https://img.shields.io/badge/macOS-v0.7.1-007AFF?style=flat-square&logo=apple&logoColor=white" alt="macOS Release v0.7.1" />
  </a>
  <a href="#安卓版下载与配置">
    <img src="https://img.shields.io/badge/Android-v0.1.0-3DDC84?style=flat-square&logo=android&logoColor=white" alt="Android Release v0.1.0" />
  </a>
  <img src="https://img.shields.io/badge/Platforms-macOS%2014%2B%20%7C%20Android%2011--16-1D1D1F?style=flat-square" alt="macOS 14+ and Android 11-16" />
  <img src="https://img.shields.io/badge/Stack-Swift%2FRust%20%7C%20Kotlin%2FCompose-F05138?style=flat-square" alt="Swift/Rust and Kotlin/Compose" />
  <a href="#基准测试skydive-arena">
    <img src="https://img.shields.io/badge/Skydive--Arena%20Core%205-855.2-34C759?style=flat-square" alt="Skydive-Arena Core 5: 855.2" />
  </a>
  <a href="#开源协议">
    <img src="https://img.shields.io/badge/License-Apache--2.0-blue?style=flat-square" alt="License: Apache-2.0" />
  </a>
</p>

<p align="center">
  <a href="#支持平台与快速下载">支持平台</a> ·
  <a href="#核心特性">核心特性</a> ·
  <a href="#基准测试skydive-arena">基准测试</a> ·
  <a href="#macos-快速安装">macOS 安装</a> ·
  <a href="#安卓版下载与配置">Android 下载与配置</a> ·
  <a href="#架构概览">架构概览</a> ·
  <a href="#源码构建">源码构建</a> ·
  <a href="#开源协议">开源协议</a>
</p>

---

**AirCue** 是一款开放的多模态实时语音与屏幕操作助手，同时提供 **macOS 原生桌面端**（最新 `v0.7.1`）与 **Android 移动端**（最新预览版 `android-v0.1.1-preview.1` · 正式版 `android-v0.1.0`）。它通过语音与屏幕视觉理解当前界面，自主规划并执行点击、输入、滑动、移动目标持续追踪、多步任务编排或「既可点也可圈」的屏幕标注协作，并支持随时打断与人工接管。

两个客户端均采用开放的多模型接入架构，macOS 端支持 **官方 GPT 订阅直连** 与任意 OpenAI 兼容视觉模型，并可自由组合 WebRTC 音视频、Realtime WebSocket 或国内流式语音识别（豆包双向流式 / 百炼实时语音 / Apple Speech）；所有配置、订阅凭据与 API 密钥均仅保存在本机（macOS 本地 `0600` 隔离文件，Android 本地 `AES-256-GCM` 加密保存）。

## 支持平台与快速下载

| 平台 | 当前版本 | 系统要求 | 技术栈 | 下载与教程 |
| :--- | :--- | :--- | :--- | :--- |
| **macOS 桌面端**（正式版） | `v0.7.1`（`main`） | macOS 14+ · Apple Silicon | Swift 5 · AppKit · Rust | [GitHub Releases](https://github.com/YuyanYYt/AirCue/releases/latest) · [安装与配置](#macos-快速安装) |
| **Android 移动端**（最新预览） | `android-v0.1.1-preview.1`（正式版 `android-v0.1.0`） | Android 11–16（兼容 HarmonyOS 4.x / EMUI，不支持 NEXT 5.0+） | Kotlin · Jetpack Compose · 无障碍服务 | [直链下载最新 APK](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.1-preview.1/AirCue-Android-v0.1.1-preview.1.apk) · [下载与配置](#安卓版下载与配置) |

---

## 核心特性

### macOS 桌面端（`v0.7.1`）

#### 全双工实时协同与统一点击/圈选协作（`v0.7.1` 新增）
- **OpenAI `gpt-live-1.2` 全双工接入（零新增配置 UI）**：完整支持 `/v1/live/sessions` WebRTC JSON SDP 协商、按需 IDR 关键帧控制、0/2/10 Hz 隐私视频门禁 + 黑帧 NV12 IDR 隐私冲刷、WebRTC→24kHz WS PCM16LE 单飞降级、`"store": false` ZDR 与 `ResponsesWebSocketClient`，并统一多模态 Live 前端路由与 `<1ms` 本地急停/字幕预路由。
- **普通模式「既可点也可圈」与屏幕标注管理**：无需强制切入引导模式即可在普通模式下自由组合桌面操作与 `annotate` / `clear_annotations` 屏幕标注；内置 `AnnotationStore`（`6s/20s/60s` 视觉 TTL、单调 `m1..` 对话引用、零文本几何清单）与 80ms 脱离主线程单窗跟随。
- **气泡实时自适应黑白反差与自然语言字幕控制**：切换深浅背景窗口时气泡实时切换黑白高反差配色，支持自然语言调整字幕位置、字号、配色与持久偏好（`"以后都用自动配色"`），自动避让屏幕红圈，并保持 OBS `.readOnly` 录屏可见与零文本脱敏。
- **边说边做、复合任务与跨轮发送一致性**：保留 L1 边说边预启动与纯查找 0ms 快路径，修复复合语音被单步激活截断、应用前缀拼接污染搜索框、浏览器同站登录跳转误报错及跨轮重复发送被旧历史气泡误判「已发送」的问题，同时保留 Spotlight 与微信自绘输入框的流畅输入体验以及 `SC.underlay` 1:1 零偏移采帧。

#### 官方 GPT 订阅接入与国内流式语音解耦
- **原生 Sign-in-with-ChatGPT OAuth 2.0 引擎**：内置零外部依赖的 PKCE + 动态客户端注册 + 本地回环回调 + 原生 `Security.framework` RS256 JWKS 验签与跨进程 `flock` 单飞刷新，严格锁定官方 `https://auth.openai.com` / `https://api.openai.com/v1/responses` 通道与独立 `0600` 本地存储。
- **双云独立鉴权与 5 层周配额防火墙**：GPT 订阅视觉推理（及 WebRTC 独立 GPT 定位）可自由搭配豆包双向流式、百炼实时语音、自定义 WebSocket 或 Apple Speech；订阅模式下自动关闭后台蒸馏、推测性反思、远端仲裁与隐式付费兜底，保护周额度不白烧。

#### 实时语音、动态目标追踪与打断控制
- **全双工 Live 交互与 0ms 流式语义松手**：支持 WebRTC 音视频与 Realtime WebSocket 双向通道，也支持流式 ASR 边说边做、非 Live 提前分句与条件等待；检测到新语音或松手语义立即冻结待执行动作并释放键鼠；按下 `⌃⌥ 空格` 可中途文字纠偏，全局 `Esc` 随时急停。
- **通用移动目标持续追踪（`VisualTargetTracker`）**：面向持续运动目标的 20Hz 本地分层特征追踪，支持高遮挡鲁棒、不可变模板锁定、超时独立释放与零闲置开销，无需针对特定软件或场景做专项硬编码。
- **防误触音频门控**：内置物理键盘敲击 `1.25 s` 防误触静音门控（仅在空闲时过滤敲击声，不打断已开口语音，同时向识别流注入静音帧保护尾静音切句与长连接保活），系统锁屏时自动静音。

#### 高精度视觉执行、自绘兼容与状态一致性
- **14px 对齐采集、双坐标系与录屏纯净隔离**：桌面截图自动对齐至 14 像素倍数，兼容 `0..1000` 归一化与 `原图像素 W×H`（DeepSeek V4+ 自动原生像素）；录屏与共享屏幕可见 AirCue 浮层，同时 AI 自身截屏自动排除胶囊与提示层，实现零遮挡纯净采帧。
- **零 AX 自绘输入框视觉光标门控**：对微信等未暴露标准辅助功能控件的自绘界面，通过原生 1:1 局部光标/编辑态检测签发一次性输入许可，并坚持「输入草稿」与「点击发送」严格分步核验，防止盲输与重复发送。
- **开口瞬间时间轴关键帧回溯**：语音聆听期间在纯内存去重缓存近期变化场景，结合本地零 RTT 声学起音时间戳自动附带开口前后最多 5 帧历史对照画面（偏移 `-2` 至 `+2`），精准响应「刚才那个 / 上一个 / 下一个」等时序指代；锁屏或切入密码管理器时即时清空。
- **同音可见文本防盲搜与双轨防循环**：结合画面可见文本缓存与拼音/音近匹配避免同音联系人盲目重搜；分离「操作生效」与「任务实质进展」，彻底拦截准备动作交替空转（如反复切换画笔/颜色），并引入微批丢弃尾步 `[NOT_EXECUTED]` 精确回执、派发前 `[UNSETTLED]` 状态锁、流式 `peekEarlyClick` 虚拟指针预滑与非主线程 AX 预热。
- **逐拍红十字标定、共享 KV 按需反思与精准 SSE 用量统计**：常规顺畅路径低延迟直出，仅在点偏或停滞时复用同一 KV 前缀按需反思；统一解析 Chat（含 DeepSeek 缓存命中）与 Responses 流式 `TokenUsage`，并支持长期记忆 `remove_ids + add` 增量蒸馏与 CAS 校验。

#### 本地安全边界与屏幕引导
- **毫秒级 Rust 安全策略内核与双层脱敏防火墙**：`< 1 ms` 完成动作 Schema 校验与两层不可逆操作识别，自动拦截密码管理器、高危终端命令及支付/删除风险；Layer A 精确脱敏结构化凭据（JWT / GitHub / Slack / OAuth）且零误杀普通编号，Layer B 仅在日志与持久化层脱敏口述密码。
- **屏幕引导模式（只标不点）与浮动便签**：独立透明标注层支持矩形、圆、弧、箭头、折线与文本标注（主执行提示词与引导提示词彻底剥离），鼠标可穿透且不会进入下一帧截屏；内置自适应动态排版 HUD 与持久化磨砂玻璃便签浮窗。

### Android 移动端（最新预览 `android-v0.1.1-preview.1`）

- **GPT 订阅（SIWC）与主动应用路由**：接入 OpenAI OAuth 2.0 + PKCE + Keystore `AES-256-GCM` 订阅凭据加密，补齐 `reasoning: {"effort": "none"}`、`service_tier: "priority"`、`respond_json` 解包与多模型方案隔离保存；支持「导航到某地」等隐式意图主动启动对应应用。
- **10 板块对齐 macOS `v0.6.7` 修复**：覆盖 `Action.Done` 5 态校验、`planStep`/抓屏有限重试、`t4` 抓屏与无障碍性能及真耗时拆分、`t2.asr_partial` 锚点修复、`earlyClause` 不可逆/礼貌急停护栏、听写保护与 `ttsInterruptSeq`、动态音频路由监听、A16 投屏崩溃防护、A09 剪贴板哈希校验、悬浮窗避让软键盘与 `DEFAULT_MAX_STEPS = 50`。

- **低延迟无障碍操控与边界防死循环**：基于 `AccessibilityService` 实机优化（Redmi K60 Ultra / HyperOS OS3.0 实测 `t4.a11y_tree` `4.8~26ms`、`t5` 定位分发 `13.2~25.2ms`），支持列表底部边界诚实反馈与自动结束，避免空滑循环。
- **超紧凑悬浮胶囊与不杀进程收起**：单行可拖动布局仅保留状态圆点、单行气泡回复与单颗按钮（执行中显示红色 `终止` 急停，空闲显示 `收起` 隐藏浮窗，不强退应用、不断开无障碍）。
- **静音开关与灵活模型组合**：`控制台` 提供持久化 `静音`（仅关语音播报，保留气泡回复）、`引导标注（只标不点）` 与 `悬浮控制条` 开关；支持 `Omni / Realtime 共用`、`Realtime 语音 + 独立视觉`、`ASR + 兼容视觉模型` 三种模式及 `0..1000` / `原图像素 W×H` 双坐标系。
- **本地加密与敏感页保护**：API 密钥仅写入、永不回显，本机 `AES-256-GCM` 加密保存；进入银行、支付、密码管理器、锁屏或 `FLAG_SECURE` 页面自动硬静音、拦截操作并清空画面缓存，支持跨换行密钥泄漏拦截。

---

## 基准测试（Skydive-Arena）

> **评测范围说明**：以下 Skydive-Arena 基准测试针对 **macOS 桌面端架构（`v0.6.3`–`v0.7.1`）** 进行；Android 端真机延迟实测见 [安卓版下载与配置](#安卓版下载与配置)。

### 基准说明与出处

以下端到端评测采用 [**Skydive-Arena**](https://github.com/MiG-NJU/MiniSkydive/blob/main/skydive-arena/README.zh-CN.md) —— 由**南京大学 MiG 实验室（[MiG-NJU / MiniSkydive](https://github.com/MiG-NJU/MiniSkydive) 团队）**在论文 [*MiniSkydive: Exploring Open-Source Full-Duplex Agents for Real-Time Computer Use and Interaction* (arXiv:2612.35593)](https://arxiv.org/pdf/2612.35593) 中发布并开源的实时桌面交互基准（[Hugging Face 在线体验](https://huggingface.co/spaces/lxysl/skydive-arena)）。

与思考时冻结环境的离线桌面基准不同，Skydive-Arena 通过**非阻塞世界时钟**驱动连续动画与语音流，覆盖 **5 大维度、13 项任务**（A 动态视觉 / B 音视频协同 / C 实时协作 / D 长程记忆 / E 综合挑战），采用统一黑盒「画面 + 音频输入 / 键鼠输出」接口与**千分制客观程序化判分**。

> **评测口径说明**：
> 1. 官方榜单中的 MiniSkydive、Baseline CUA、Open-Skydive 与 Freefall 均统一使用 `DeepSeek-V4.1-Flash` 作为视觉基座；AirCue 在同一视觉模型下通过纯黑盒、零题面硬编码的 1:1 真实应用同构评测端复现架构策略，所有成绩直接由 Skydive-Arena 官方结算页导出。
> 2. 当前已覆盖 5 项核心任务——**`B1 That`（起音时序指示）**、**`C1 Stop`（实时语音叫停）**、**`C2 Studio`（语音+画布协作）**、**`E2 Desk`（长程电子表格）**与 **`E3 Mask`（动态目标追踪与直播隐私遮挡）**，其余任务待后续评测补充。

---

### 1. 与自身原版本的对比：得分跃升与 Token 减少率（核心 3 题回归，`DeepSeek-V4.1-Flash`）

在视觉基座完全相同的前提下，AirCue 在 **`C1 / C2 / E2` 核心 3 题回归集**上从初版单通道（`v0.5`）演进至 `v0.6.3` 与 `v0.7.1`（14px 原图像素坐标 + 逐拍红十字 + 共享 KV 按需反思 + 键盘优先微批 + 通用移动追踪 + 统一实时协同与精细化执行内核），实现了**得分超 3 倍增长与 Token、耗时同步大幅下降**：

- **核心 3 题均分**：`293.7` → `807.0`（`v0.6.3`）→ **`887.3`**（`v0.7.1`，提升 **`3.02×`**）
- **视觉主模型 Token 减少率**：`505.5 万` → **`185.1 万`**（**减少 `63.4%`**，共享 KV 前缀缓存命中率达 `49.3%`）
- **总 Token 减少率（含实时语音通道）**：`505.5 万` → **`272.2 万`**（**净减少 `46.2%`**，较 `v0.6.1` 双通道再减少 `16.6%`）
- **单分 Token 成本**：`17.2k / 分` → **`3.4k / 分`**（**下降 `80.4%`**）；3 题总耗时从 `1007.7 s` 缩短至 **`628.0 s`（缩短 `37.7%`）**

<p align="center">
  <img src="docs/assets/benchmark-evolution.png" width="100%" alt="AirCue 版本演进与 Token 减少率对比图" />
</p>

| AirCue 版本 | C1 Stop | C2 Studio | E2 Desk | **3 题均分 ↑** | 视觉 Token（减少率） | **总 Token（减少率）↓** | 3 题耗时（变化） |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| AirCue v0.5（原版基线 · ASR） | 541 | 201 | 139 | 293.7 | `505.5 万`（基线） | `505.5 万`（基线） | `1007.7 s`（基线） |
| AirCue v0.6.1（单通道 ASR · KV 增量） | 295 | 41 | 128 | 154.7 | `239.4 万`（**-52.6%**） | `239.4 万`（**-52.6%**） | `1076.0 s`（+6.8%） |
| AirCue v0.6.1（双通道 Omni） | 549 | 288 | 358 | 398.3 | `251.9 万`（**-50.2%**） | `326.5 万`（**-35.4%**） | `890.2 s`（-11.7%） |
| AirCue v0.6.3 | 747 | 802 | 872 | 807.0（2.75×） | `185.1 万`（-63.4%） | `272.2 万`（-46.2%） | `676.7 s`（-32.8%） |
| AirCue v0.6.7 | 747 | 852 | 893 | 830.7（2.83×） | 同构共享 KV 增量 | 同构双通道 | `628.0 s`（-37.7%） |
| **AirCue v0.7.1（当前版本）** | **837** | **864** | **961** | **887.3**（**3.02×**） | 同构共享 KV 增量 | 同构双通道 | 同构低延迟实测 |

> **`B1 That` 与 `E3 Mask` 实测亮点（同基座 `DeepSeek-V4.1-Flash` + `qwen3.8-omni-flash-realtime`）**：
> - **`B1 That`**：引入时间轴起音回溯后，1:1 同构实测达到 **`987`**（L1 `991` / L2 `992` / L3 `990` / L4 `977` / L5 `987`，5/5 满关通过，较无回溯基线 `132` 提升 **`7.48×`**）。
> - **`E3 Mask`（动态目标遮挡追踪）**：依托通用 20Hz `VisualTargetTracker` 与 0ms 流式语义松手（零题面硬编码），1:1 纯黑盒同构实测取得 **`627`**，达 **MiniSkydive (`277`) 的 `2.26×`**、闭源参考 `Skydive` (`799`) 的 **`78.5%`**。

---

### 2. 与主流 Skydive 及开源桌面智能体项目对比（核心 5 题，含 `E3 Mask`）

在相同的 `DeepSeek-V4.1-Flash` 视觉基座下，**AirCue v0.7.1** 在 5 项核心任务（`B1 / C1 / C2 / E2 / E3`）上均分达到 **`855.2`**，在开源桌面 Agent 项目中稳居第一——领先 **MiniSkydive（`620.0`，`+235.2` 分）**、**Baseline CUA（`474.8`）**、**Open-Skydive（`400.2`）** 与 **Freefall（`354.4`）**；其中 **`B1 That`（`987`）**、**`C1 Stop`（`837`）**、**`E2 Desk`（`961`）** 与 **`E3 Mask`（`627`）** 四项均位列开源项目第一。

| 项目 | 类别 | 视觉基座 | B1 That | C1 Stop | C2 Studio | E2 Desk | E3 Mask | **5 题均分 ↑** |
| :--- | :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| *Skydive* | *闭源专有系统（参考）* | *闭源专有* | *994* | *972* | *938* | *989* | *799* | *938.4* |
| **AirCue v0.7.1 (Ours)** | **开源原生 macOS 桌面助手** | `DeepSeek-V4.1-Flash` | **987** | **837** | 864 | **961** | **627** | **855.2** |
| **MiniSkydive** | 开源全双工桌面 Agent（南京大学 MiG-NJU） | `DeepSeek-V4.1-Flash` | 330 | 680 | **889** | 924 | 277 | **620.0** |
| Baseline CUA | 标准慢思考 CUA 架构 | `DeepSeek-V4.1-Flash` | 130 | 347 | 841 | 847 | 209 | 474.8 |
| Open-Skydive | 开源实时桌面 Agent | `DeepSeek-V4.1-Flash` | 128 | 742 | 306 | 636 | 189 | 400.2 |
| Freefall | 开源实时桌面 Agent | `DeepSeek-V4.1-Flash` | 0 | 450 | 627 | 469 | 226 | 354.4 |
| GUI-Owl-1.5 | 开源 GUI Agent 项目 | `GUI-Owl-1.5-32B` | 184 | 43 | 14 | 192 | 0 | 86.6 |
| OpenCUA | 开源 GUI Agent 项目 | `OpenCUA-72B` | 127 | 58 | 10 | 70 | 3 | 53.6 |

> 长程记忆任务已同步完成评测：**`D1 Courier` 达 `528`**（较 `v0.5` `163` 提升 `3.24×`，领先 Open-Skydive `307` / Freefall `285`），**`D2 Festival` 达 `345`**（较 `v0.5` `35` 提升 `9.86×`，领先 Open-Skydive `40` / Freefall `132`）；7 项已测均分达 **`735.6`**，其余 6 项将在评测完成后陆续公布。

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

## macOS 快速安装

### 方式一：下载官方安装包

前往 [GitHub Releases](https://github.com/YuyanYYt/AirCue/releases/latest) 下载最新版（需要 **macOS 14.0 Sonoma 及以上**、**Apple Silicon**）：

- **磁盘镜像（推荐）**：下载 `AirCue-v0.7.1-macos-arm64.dmg`，双击后将 `AirCue.app` 拖入 `Applications`。
- **压缩包**：下载 `AirCue-v0.7.1-macos-arm64.zip`，解压后移入 `/Applications`。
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

## macOS 模型配置

点击菜单栏 **AirCue 图标 → 模型方案**，点击 **空白导入** 新建方案（或 **复制** 派生方案），填写服务地址、模型 ID 与 API 密钥后点击 **保存并启用**。支持保存多套方案并通过菜单栏一键热切换。

### 三种组合模式

| 模式 | 语音通道 | 视觉与定位 | 适用场景 |
| :--- | :--- | :--- | :--- |
| **WebRTC · 共用实时模型** | WebRTC 实时音视频 | 同一实时模型看屏执行，可选配高清独立定位模型兜底 | **延迟最低**，推荐日常全双工交互 |
| **WebRTC · 独立视觉模型** | WebRTC 实时语音 | 独立 Chat / Responses / WebSocket 视觉模型 | 实时语音打断 + 高精度视觉定位 |
| **ASR + 视觉模型** | 系统听写 / HTTP / WebSocket 流式识别 | 任意 OpenAI 兼容 Chat / Responses / WebSocket 视觉模型 | **自由度最高**，可接入任意大模型 API |

### 关键配置项说明

- **认证方式（视觉模型 / 独立定位）**：支持切换 **`API 接口`** 与 **`GPT 订阅`**（官方浏览器授权登录，可自由组合豆包双向流式、百炼实时语音/WebRTC 或 Apple Speech）。
- **坐标系（视觉模型 / 独立定位）**：
  - `0..1000 归一化`：适用于豆包、千问、OpenAI 等输出千分比坐标的模型。
  - `原图像素 W×H`：适用于 DeepSeek V4+、GLM 等更擅长直接输出图像像素坐标的模型，可显著减少宽屏坐标偏移。
- **高级设置**：支持切换工具调用 / JSON 输出格式、思考等级与思考参数风格、启用快慢双脑并行规划，以及按需长期偏好记忆（随时可清空）。
- **状态诊断与订阅 CLI**：可执行 `/Applications/AirCue.app/Contents/MacOS/AirCue --status` 查看模型配置与权限，或使用 `--chatgpt-login` / `--chatgpt-status` / `--chatgpt-logout` 管理官方 GPT 订阅会话。

### 常用快捷键

| 快捷键 | 功能 |
| :--- | :--- |
| `⌥ 空格` | 短按切换持续聆听；ASR 模式下按住超过 `0.5 s` 松开即对讲 |
| `⌃⌥ 空格` | 呼出顶部悬浮指令条（支持任务中途文字插话纠偏） |
| `Esc` | 全局急停，立即中止当前任务并释放键鼠状态 |

---

## 安卓版下载与配置

> **版本说明**：最新预览版 **`android-v0.1.1-preview.1`** 已发布，源码位于 [`feat/android-aircue`](https://github.com/YuyanYYt/AirCue/tree/feat/android-aircue) 分支（commit `18bb30f`，30 套 314 项单测通过，Debug 签名预览包）；正式版 `android-v0.1.0`（commit `93cb507`，`debuggable=false`）继续保留作为稳定回退。macOS 正式版 `v0.7.1` 保持 GitHub `Latest`。

### 1. 下载链接与文件校验

| 项目 | 最新预览版 `android-v0.1.1-preview.1` | 正式版 `android-v0.1.0` |
| :--- | :--- | :--- |
| **发布页面** | [AirCue Android v0.1.1-preview.1](https://github.com/YuyanYYt/AirCue/releases/tag/android-v0.1.1-preview.1) | [AirCue Android v0.1.0](https://github.com/YuyanYYt/AirCue/releases/tag/android-v0.1.0) |
| **APK 直链下载** | [AirCue-Android-v0.1.1-preview.1.apk](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.1-preview.1/AirCue-Android-v0.1.1-preview.1.apk)（`30,882,587` 字节，约 `29.5 MB`） | [AirCue-Android-v0.1.0.apk](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.0/AirCue-Android-v0.1.0.apk)（`21,298,182` 字节，约 `20.3 MB`） |
| **SHA-256 校验文件** | [AirCue-Android-v0.1.1-preview.1.apk.sha256](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.1-preview.1/AirCue-Android-v0.1.1-preview.1.apk.sha256) | [AirCue-Android-v0.1.0.apk.sha256](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.0/AirCue-Android-v0.1.0.apk.sha256) |
| **APK SHA-256** | `e00db5bb300afaac29cc921cecf310b12a03268da0e81a4f3fd3e0f3a17c762e` | `5211dc4ff1a64b6518d08d729992c478ee191f59577f48162d2c70105f21668d` |
| **包信息** | `com.aircue.android` `0.1.0`（`versionCode=2`，Debug 预览包） | `com.aircue.android` `0.1.0`（`versionCode=2`，`debuggable=false`） |
| **系统要求** | **Android 11–16**（`minSdk=30`，`targetSdk=35`）；兼容 HarmonyOS 4.x / EMUI，**不支持** HarmonyOS NEXT 5.0+ | 同左 |

> `android-v0.1.1-preview.1` 主要更新：接入 GPT 订阅（SIWC OAuth 2.0 + PKCE + Keystore AES-256-GCM）与 `reasoning: {"effort": "none"}` / `service_tier: "priority"` / `respond_json` 解包；支持隐式意图主动应用路由（如导航到某地优先调起高德地图等）；修复切换模型互相覆盖与配置草稿清空；完成 10 板块对齐 macOS `v0.6.7` 核心修复（`Action.Done` 5 态、`planStep`/抓屏有限重试、`t4` 性能与真耗时拆分、`t2.asr_partial` 锚点、`earlyClause` 急停护栏、听写保护与 `ttsInterruptSeq`、动态音频路由、A16 崩溃防护、A09 剪贴板保护、悬浮窗避让软键盘、`DEFAULT_MAX_STEPS = 50`）。

### 2. 下载与安装方式

#### 方式一：手机浏览器直接下载安装
1. 在手机浏览器点击上方 **[最新预览版 APK 直链下载](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.1-preview.1/AirCue-Android-v0.1.1-preview.1.apk)**（如访问慢，可先打开 [发布页面](https://github.com/YuyanYYt/AirCue/releases/tag/android-v0.1.1-preview.1) 下载；如需稳定 Release 包请下载表格右侧 `android-v0.1.0`）。
2. 下载完成后点击 APK 安装；若系统提示「未知来源应用」，请允许当前浏览器或文件管理器安装未知应用。
3. **Android 13+ 侧载无障碍灰置解锁（「受限制的设置」）**：
   1. 先前往「系统设置 → 无障碍 → 已下载的应用 → AirCue」，点一次灰色开关触发系统提示后点确定。
   2. 打开「应用信息 → AirCue」→ 右上角「⋮」→ **允许受限制的设置**，按提示通过指纹 / PIN 验证。
   3. 返回无障碍页面即可开启 AirCue 开关（部分国产 ROM 会弹出 10 秒风险确认倒计时，勾选后等待倒计时结束确认即可）。

#### 方式二：电脑通过 `adb` 校验并安装
适合已开启「开发者选项 → USB 调试」的手机（覆盖安装会保留原有本地模型配置，但需按第 3 节重新开启一次无障碍）：

```bash
# 1. 下载后校验 SHA-256（需与上方哈希完全一致）
shasum -a 256 -c AirCue-Android-v0.1.1-preview.1.apk.sha256
# 预期输出：AirCue-Android-v0.1.1-preview.1.apk: OK

# 2. 确认设备已连接
adb devices

# 3. 覆盖安装并启动（小米 / 红米若拦截安装，请同时开启「USB 安装」）
adb install -r AirCue-Android-v0.1.1-preview.1.apk
adb shell am start -n com.aircue.android/.MainActivity
```

> **升级提示**：覆盖安装后，部分系统（如 HyperOS）会清空无障碍授权，请在系统设置中重新开启一次 AirCue 无障碍服务。若从不同签名证书的安装包切换，Android 会提示签名冲突，请先导出/记录配置后卸载旧包再安装。

### 3. 权限配置与防掉线（保活）指南

打开 AirCue 后，底部标签栏包含 **`控制台` / `模型方案` / `权限` / `诊断`** 四个页面。先进入 **`权限`** 页按顺序开启以下 6 项：

| 序号 | 权限项 | 作用 | 是否必需 |
| :---: | :--- | :--- | :---: |
| 1 | **通知权限（Android 13+）** | 常驻显示语音 / 投屏运行状态，并提供「一键急停」入口 | 推荐 |
| 2 | **麦克风权限** | 启动会话时采集语音指令；锁屏或敏感页面自动硬静音 | 必需 |
| 3 | **悬浮窗权限** | 绘制不挡点击的引导标注与紧凑悬浮胶囊（未开启时自动走无障碍浮窗兜底） | 推荐 |
| 4 | **无障碍服务（核心）** | 读取界面控件树并执行点击、滑动、返回与文本输入 | **必需** |
| 5 | **电池优化白名单** | 将 AirCue 设为「无限制 / 不优化」，减少后台被系统省电策略杀死 | 强烈推荐 |
| 6 | **屏幕共享（MediaProjection · 单次）** | Android 14+ 要求每次会话按需授权；未授权时自动使用低频无障碍截屏兜底（`≥380ms/帧`） | 按需 |

> 若权限页显示无障碍「**假死需重开**」（开关为开但服务未连接），请先关闭再重新开启一次无障碍开关。

#### 防止无障碍服务每隔一段时间自动断开（重点）

实机排查表明（Redmi K60 Ultra / HyperOS OS3.0），无障碍自动断开通常**不是应用崩溃**，而是国产 ROM 的后台清理策略强行停止了进程（`SwipeUpClean` / `LockScreenClean`），或覆盖安装 APK 重置了无障碍授权。请务必核对以下设置：

- **小米 / Redmi / HyperOS**：
  1. 在多任务（最近任务）界面下拉或长按 AirCue 卡片，点击 **加锁**（防止上划清理强杀）。
  2. 「应用信息 → 自启动」设为 **开启**；「省电策略」设为 **无限制**。
  3. 「应用信息 → 权限管理」同时开启 **显示悬浮窗** 与 **后台弹出界面**（否则高风险确认窗会被静默拦截）。
  4. 在「手机管家 → 加速/内存清理」的 **锁屏清理** 中将 AirCue 设为白名单 / 不清理。
  5. 每次通过 APK 覆盖安装升级后，系统会自动重置一次无障碍开关，需要手动重开。
- **OPPO / 一加 / Realme / ColorOS**：应用信息 → 耗电管理 → 开启「允许后台活动」与「允许自启动」，关闭睡眠待机优化，并在最近任务加锁。
- **vivo / iQOO / OriginOS**：i管家 → 应用管理 → 权限管理 → 开启「自启动」与「后台弹出界面」；电池设为「允许后台高耗电」，并锁定最近任务卡片。
- **华为 / HarmonyOS 4.x / EMUI**：设置 → 电池 → 应用启动管理 → 关闭自动管理，手动开启「允许自启动」「允许关联启动」「允许后台活动」。
- **三星 / One UI**：设置 → 电池 → 后台使用限制 → 将 AirCue 加入「从不休眠的应用」，电池改为「无限制」。

### 4. 模型方案与坐标系配置

进入 **`模型方案`** 页配置接口，填写后点击 **保存并启用**。所有 API 密钥**仅写入、永不回显**，使用设备本地 **AES-256-GCM** 加密保存（不会上传第三方或写入日志）。

#### 三种组合模式

| 模式 | 语音通道 | 视觉与定位 | 适用场景 |
| :--- | :--- | :--- | :--- |
| **`Omni / Realtime 共用`** | Realtime WS / WebRTC | 同一实时模型看屏执行 | 延迟最低，适合全双工语音操控 |
| **`Realtime 语音 + 独立视觉`** | Realtime WS / WebRTC 实时语音 | 独立 Chat / Responses / WS 视觉模型 | 实时打断体验 + 独立高清视觉模型 |
| **`ASR + 兼容视觉模型`** | 系统听写或自定义 ASR（HTTP / WS / WebRTC） | 任意 OpenAI 兼容视觉模型 | 兼容性最好，推荐初次配置先用此模式 |

#### 内置预设与坐标系对照

在 **`模型方案`** 页可直接点选内置预设填入服务地址、协议与默认坐标系（只需填入你的 API 密钥，服务地址要求 HTTPS；本机调试允许 `http://127.0.0.1`）：

| 预设 | 协议 | 服务地址 | 示例模型 ID | 坐标系 |
| :--- | :--- | :--- | :--- | :--- |
| **DeepSeek V4 视觉** | `Responses` | `https://api.deepseek.com/v1` | `deepseek-v4-flash` | `原图像素 W×H` |
| **百炼 Qwen-VL** | `Chat` | `https://dashscope.aliyuncs.com/compatible-mode/v1` | `qwen3-vl-plus` | `0..1000 归一化` |
| **火山 Doubao** | `Chat` | `https://ark.cn-beijing.volces.com/api/v3` | `doubao-seed-1-6-vision` | `0..1000 归一化` |
| **智谱 GLM** | `Chat` | `https://open.bigmodel.cn/api/paas/v4` | `glm-4.5v` | `原图像素 W×H` |
| **OpenAI** | `Responses` | `https://api.openai.com/v1` | `gpt-4.1-mini` | `原图像素 W×H` |
| **本机 Ollama** | `Chat` | `http://127.0.0.1:11434/v1` | `qwen2.5vl:7b` | `0..1000 归一化` |

> **点击偏移排查**：若标注框或点击位置整体偏左/偏右/偏上/偏下，请先在当前方案中切换坐标系（`0..1000 归一化` ↔ `原图像素 W×H`）后重试；同时可打开 **`诊断`** 页查看 KV 缓存命中率、Token 统计与帧差分周期。

### 5. 日常使用与悬浮胶囊说明

- **`控制台` 快捷开关**：
  - **`引导标注：只标不点 / 关`**：仅在屏幕叠加透明提示标注，不代点。
  - **`悬浮控制条：开 / 关`**：手动显示或隐藏桌面悬浮胶囊。
  - **`静音：开 / 关`**：一键关闭/恢复语音播报（持久化保存），静音后仍正常执行任务并在悬浮胶囊显示文字回复。
  - **`清标注`**：当屏幕存在引导标注时一键清除。
- **超紧凑悬浮胶囊**（默认停靠右上角顶部留白区域，可自由拖动调整位置）：
  - 单行布局：`8dp` 状态圆点 + 单行气泡回复 + 单颗操作按钮。
  - 任务执行中按钮显示红色 **`终止`**（随时急停）；空闲时按钮显示 **`收起`**（仅隐藏悬浮窗，**不杀进程、不断开无障碍服务**）。需要时回 `控制台` 重新打开 `悬浮控制条` 即可。

### 6. 已知限制与安全边界

- **系统级隐藏悬浮窗**：Android 12+ 在部分敏感系统页面（如「设置」子页面）会由系统强制隐藏非系统悬浮窗（`mForceHideNonSystemOverlayWindow`），退出该子页后自动恢复显示。
- **隐私与敏感页面保护**：进入银行、支付、密码管理器、锁屏或 `FLAG_SECURE` 页面时默认自动硬静音、拦截操作并清空画面缓存；跨换行或常见格式的 API 密钥在动作与文本校验层会被拦截。
- **非 Root 限制**：无法像 macOS 一样强制停止（`force-stop`）其他第三方应用；`close` 仅支持返回桌面/关闭当前界面层。
- **开源个人分发签名**：`v0.1.0` 沿用与 `preview.2` 相同的个人分发签名证书（非商业应用商店证书），可无缝覆盖 `preview.2` 升级；未来若切换为商业商店发布证书，需卸载旧包重装。

---

## 架构概览

### macOS 桌面端（`main` 分支）

| 模块 | 实现 | 职责 |
| :--- | :--- | :--- |
| **原生交互层** | Swift 5 · SwiftUI · AppKit · QuartzCore | 纯菜单栏常驻、60/120fps 虚拟指针、穿透标注层与浮动便签 |
| **屏幕与音频采集** | ScreenCaptureKit · AVAudioEngine · Vision | 14px 对齐高清采帧、VAD 分句、敲击防误触门控与锁屏静音 |
| **双通道通信层** | LiveKitWebRTC · URLSessionWebSocket | WebRTC 音视频 Live、Realtime WebSocket、HTTP Chat / Responses SSE |
| **执行与记忆引擎** | SharedKVMemory · ActionFeedback · DualBrain | 共享前缀增量 KV、逐拍红十字标定、按需低思考反思与三层记忆 |
| **本地安全内核** | Rust (`Core/src/lib.rs`, `libcptdive_core`) | `< 1 ms` 动作 Schema 校验、绘图 DSL 解析与两层不可逆风险门控 |
| **本地存储** | JSON (`0600`) · SQLite WAL · JSONL | 配置与密钥本地隔离存放、脱敏任务历史、2 GB 自动轮转诊断日志 |

### Android 移动端（`feat/android-aircue` 分支）

| 模块 | 实现 | 职责 |
| :--- | :--- | :--- |
| **原生界面与浮窗** | Kotlin · Jetpack Compose · `OverlayManager` | 四页控制台（`控制台`/`模型方案`/`权限`/`诊断`）、穿透标注与超紧凑悬浮胶囊 |
| **无障碍与截屏采集** | `AccessibilityService` · `MediaProjection` | 控件树读取、手势点击/滑动/输入执行、按需屏幕共享与低频无障碍截屏兜底 |
| **语音与多模型层** | `EchoAwareTtsManager` · WS / HTTP SSE | 持久化静音门控、三种模型组合、6 个内置预设与双坐标系转换 |
| **安全与本地加密** | `ActionValidator` · `TextSecurity` · `AES-256-GCM` | 敏感页硬静音拦截、跨换行密钥检测与仅写入式本机密钥加密槽 |

---

## 源码构建

### macOS 桌面端（`main` 分支）

环境要求：**macOS 14+（Apple Silicon）**、Xcode Command Line Tools（Swift 5）、Rust `>= 1.85`（或运行 `python3 Scripts/bootstrap-rust.py` 自动准备）。

```bash
# 运行核心单元测试（Rust 安全内核 + Swift 核心与全套回归测试）
Scripts/test-core.sh

# 运行专项离线测试
Scripts/test-core.sh --live
Scripts/test-core.sh --wave8
Scripts/test-core.sh --model-config
Scripts/test-core.sh --app-routing
Scripts/test-core.sh --click-alignment

# 首次构建初始化本地签名身份（已有本地签名可跳过）
python3 Scripts/sign-local.py init

# 编译、打包并校验 dist/AirCue.app
./build.sh
codesign --verify --strict --verbose=2 dist/AirCue.app
```

### Android 移动端（`feat/android-aircue` 分支）

环境要求：**JDK 21**、**Android SDK（`compileSdk=35` / `build-tools 35.0.0`）**、Gradle 8.9（或内置 `./gradlew`）。

```bash
git checkout feat/android-aircue
cd android

# 自动运行单元测试、Kotlin 编译、lintDebug、assembleDebug 与 APK 签名校验
./verify.sh
```

---

## 致谢

- 感谢 **南京大学 MiG 实验室（[MiG-NJU / MiniSkydive](https://github.com/MiG-NJU/MiniSkydive)）** 开源 [**Skydive-Arena**](https://github.com/MiG-NJU/MiniSkydive/blob/main/skydive-arena/README.zh-CN.md) 实时交互基准与技术报告，为桌面智能体架构演进提供了客观的定量评测标尺。

## 开源协议

AirCue 采用 [Apache License 2.0](LICENSE)。第三方组件遵循各自的许可证。
