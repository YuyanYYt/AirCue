<p align="center">
  <img src="docs/assets/aircue-logo.png" width="128" height="128" alt="AirCue Logo" />
</p>

<h1 align="center">AirCue</h1>

<p align="center">
  <strong>面向 macOS 14+ 的纯原生菜单栏实时语音 + 视觉自主桌面助手</strong><br/>
  Swift 5 + AppKit + Rust 安全内核 + WebRTC 全双工 Live · 快慢双脑协同 · 开源可插拔多模型
</p>

<p align="center">
  <strong>简体中文</strong> | <a href="README.en.md">English</a>
</p>

<p align="center">
  <a href="https://github.com/YuyanYYt/AirCue/releases/latest">
    <img src="https://img.shields.io/badge/Release-v0.3.0-007AFF?style=flat-square" alt="Release v0.3.0" />
  </a>
  <img src="https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-1D1D1F?style=flat-square&logo=apple" alt="macOS 14+ Apple Silicon" />
  <img src="https://img.shields.io/badge/Skydive%20Parity-~85%25-34C759?style=flat-square" alt="Skydive Parity ~85%" />
  <a href="#开源协议">
    <img src="https://img.shields.io/badge/License-MIT%20OR%20Apache--2.0-blue?style=flat-square" alt="License: MIT OR Apache-2.0" />
  </a>
</p>

<p align="center">
  <a href="#让-ai-帮你安装">AI 辅助安装</a> ·
  <a href="#功能完成度达到-skydive-85-水平">能力定位</a> ·
  <a href="#实测性能数据">实测数据</a> ·
  <a href="#快速安装与权限配置">快速安装</a> ·
  <a href="#模型配置方式说明">配置方式</a> ·
  <a href="#核心架构与安全边界">架构与安全</a> ·
  <a href="#从源码构建与测试">源码构建</a> ·
  <a href="#开源协议">开源协议</a>
</p>

---

## 让 AI 帮你安装

适用于搭载 **Apple 芯片**、运行 **macOS 14 或更高版本**的 Mac。复制下面整段话，发给能操作你电脑的 AI 助手。没有 API Key 也可以先安装。**密钥只在 AirCue 里输入，不要发到聊天中。**

```text
请在这台 Mac 上帮我安装 AirCue，配好语音和视觉 API，并带我试用一次。
请先阅读安装指南
https://raw.githubusercontent.com/YuyanYYt/AirCue/main/docs/INSTALL_AGENT.md
检查兼容性和已有安装，保留原有配置。需要下载时，请校验官方最新版安装包。
问我用哪家模型服务、说什么语言。没有 API 时，带我了解开通方式和费用。
帮我选模型、填写服务地址和模型 ID。由我在本机授权和输入密钥，不要索取密钥。
联网测试前，说明会发送什么并征得我同意。
最后分别告诉我安装、权限、API 调用和语音看屏测试的结果。
```

[查看 AI 安装指南](docs/INSTALL_AGENT.md) · [自己下载安装包](https://github.com/YuyanYYt/AirCue/releases/latest) · [手动配置模型](#模型配置方式说明)

## 简介

**AirCue**（`com.aircue.mac`）是一款纯菜单栏常驻（`LSUIElement` / `.accessory`）的 macOS 原生多模态桌面操作与引导助手。你只需说出目标或愿望，AirCue 就能通过实时音视频与屏幕视觉理解当前环境，自主选择本机应用与操作路径，并以可随时打断的方式完成点击、输入、搜索、滚屏、多步任务编排或「只标不点」的屏幕教学标注。

与闭源绑定的桌面 Agent 不同，AirCue **完全开放模型接入层**：支持 WebRTC 全双工实时音视频模型、独立高清视觉模型、流式 ASR + 任意 OpenAI 兼容 HTTP 视觉模型自由组合；所有 API Key 均由用户自行配置并严格保存在本机，**开源仓库与公开安装包不包含任何预置密钥**。

---

## 功能完成度：达到 Skydive ~85% 水平

截至 **`v0.3.0`**，AirCue 在桌面实时语音交互、自主决策、快慢双脑协同与本地安全执行层面的综合能力，已达到 **Skydive 约 85% 的功能完成度**，且全程坚持**零单应用硬编码**（不写死特定软件坐标或站点规则，靠系统元数据与多模态模型自主思考）。

| 能力维度 | 当前状态 | 说明 |
| --- | :---: | --- |
| **WebRTC 全双工实时语音 + 按需看屏 Live** | 已实现 | 自动 SDP 协商、按需帧发送（最高 1280px）、支持实时点击与回看校验 |
| **毫秒级开口打断、改口纠偏与 Esc 急停** | 已实现 | 检测到新语音立即冻结未派发动作并释放按住的键鼠；支持顶部指令条中途文字纠偏与全局 `Esc` 急停 |
| **快慢双脑并行协同 + 三层视觉路由** | 已实现 | 实时快脑直接执行清晰操作；遇阻或需复杂定位/多步规划时自动升级高清定位模型或并行慢脑接管 |
| **模型自主选路与跨应用理解** | 已实现 | 通过 macOS 已安装应用能力摘要自主判断留在当前窗口还是切换最合适应用，避免正则/名单硬编码 |
| **地址栏自动补全防误跳 + 落点校准** | 已实现 | 原生 AX 严格核验地址栏输入，自动清除浏览器行内预测后缀防跳转跑偏；结合本地 Vision OCR 校准点击 |
| **三层会话工作记忆 + 按需长期偏好记忆** | 已实现 | 短期/任务工作记忆保持跨步上下文；长期偏好严格按相关性按需召回，不堆积无效上下文 |
| **本地 Rust 安全策略内核** | 已实现 | `< 1 ms` 拦截密码管理器自动化、高危终端命令与不可逆支付/删除操作，支持风险分级确认 |
| **屏幕引导模式（只标不点）+ 便签浮窗** | 已实现 | 可穿透透明标注层（框/圆/箭头/说明气泡），不干扰用户界面且不被二次截屏污染 |
| **剩余 ~15% 演进方向** | 规划中 | 多显示器同步持续追踪、跨会话操作录制回放、Apple Developer ID 公证自动更新 |

---

## 实测性能数据

以下数据提取自 Apple Silicon（macOS 14+）真实桌面运行日志（最近 12 轮真实 `AirCue-*.jsonl` 时间线埋点）及项目自动化测试基准，客观反映**单步本地执行速度、实时通道建连、模型单步响应与定位精度**：

### 1. 单步本地执行与安全内核耗时（极低开销）

| 测量项（时间线事件） | 样本数 | 中位数 (P50) | 最快实测 | 说明 |
| --- | :---: | :---: | :---: | --- |
| **本地 Rust 安全策略审查** (`safety.finished`) | 272 | **`< 1 ms`** | **`0.1 ms`** | JSON 动作校验 + 风险分级拦截 |
| **目标轻量状态预检** (`target.preflight`) | 159 | **`12 ms`** | **`2 ms`** | 窗口/焦点/控件核对，避免无效重复截屏 |
| **单步按键派发** (`input.key`) | 21 | **`44 ms`** | — | 快捷键与单键原子执行 |
| **独立虚拟指针平滑滑行** (`cursor.move`) | 169 | **`101 ms`** | — | 60/120fps `DisplayLink` 丝滑过渡，空闲零 CPU |
| **单步滚轮滚动** (`input.scroll`) | 20 | **`104 ms`** | — | 平滑滚屏控制 |
| **原子地址栏输入 + AX 严格回读核验** | 实测 | **`110 ms`** | — | `input.search`（`77 ms`）+ `verify.search`（`33 ms`） |
| **本地窗口画面采集** (`capture`) | 716 | **`128 ms`** | **`32 ms`** | `SCStream` `FrameSlot` 窗口最新帧复用 |
| **单步完整安全点击** (`input.click`) | 119 | **`208 ms`** | — | 含落点复核、鼠标移动、按压与状态还原 |
| **操作后本地结果校验** (`verify`) | 244 | **`294 ms`** | **`64 ms`** | 动作执行后校验界面实际变化 |

### 2. 全双工实时通道与模型单步响应

| 测量项（时间线事件） | 样本数 | P25 / 中位数 (P50) | 最快实测 | 说明 |
| --- | :---: | :---: | :---: | --- |
| **Live 工具回执往返确认** (`live.receipt.ack`) | 146 | P50 **`103 ms`** | **`73 ms`** | 工具调用结果回传与服务端确认（不阻塞点击） |
| **WebRTC 音视频建连** (`webrtc.connected`) | 27 | P50 **`672 ms`** | **`569 ms`** | 含 SDP 协商与媒体轨就绪 |
| **Live 端到端语音意图路由** (`live.route`) | 139 | P25 **`763 ms`** / P50 **`871 ms`** | **`43 ms`** | 从语音分句到决策/动作触发 |
| **实时快脑单步决策** (`qwen3.8-omni-flash-realtime`) | 255 | P25 **`1.40 s`** / P50 **`1.67 s`** | **`880 ms`** | 看屏理解 + 单步动作直出 |
| **高清视觉定位单步响应** (`qwen4-35b-a3b`) | 41 | P50 **`2.69 s`** | **`1.65 s`** | 复杂控件、小图标与密集列表精准定位 |
| **旗舰策略慢脑单步规划** (`qwen4-max`) | 22 | P50 **`2.97 s`** | **`2.26 s`** | 复杂多步任务拆解与纠偏 |

### 3. 精准度与自动化回归验证

- **Live 合成静态场景纯定位命中率**：**`94.4%`（17 / 18，6 布局 × 3 轮）**
- **全套自动化测试通过率**：**`100%`**（Rust 安全内核 `12/12` + Swift 核心与 Skydive 一致性全套件 + `12` 项 `--live` 实时专项检查 + Python 指标单测 `4/4`）

> 注：云端模型单步耗时受所选服务商与网络状况影响；以上模型型号仅为实测参考，AirCue 不绑定任何特定厂商或模型，可在设置中自由替换。

---

## 快速安装与权限配置

### 第一步：下载安装包

前往 [GitHub Releases](https://github.com/YuyanYYt/AirCue/releases/latest) 下载最新版本（仅支持 **macOS 14.0 Sonoma 及以上**、**Apple Silicon `arm64`**）：

- **推荐**：下载 `AirCue-v0.3.0-macos-arm64.dmg`，双击打开后将 `AirCue.app` 拖入 `Applications` 文件夹。
- **便携压缩包**：下载 `AirCue-v0.3.0-macos-arm64.zip`，解压后将 `AirCue.app` 移入 `/Applications`。
- 可使用同页提供的 `SHA256SUMS.txt` 校验安装包完整性。

> **首次打开**　v0.3.0 使用本地签名，未经 Apple 公证。若提示无法验证开发者，请先核对来源和校验值。确认信任后，可按 [Apple 的操作说明](https://support.apple.com/zh-cn/102445) 在「系统设置 → 隐私与安全性」中选择「仍要打开」。若提示已损坏或将损害电脑，请停止并检查下载文件。

### 第二步：开启 macOS 系统权限

启动后，屏幕顶部菜单栏会出现 AirCue 图标（无 Dock 图标）。点击菜单栏图标 → **系统权限**，或在 **系统设置 → 隐私与安全性** 中为 `AirCue` 开启以下权限：

1. **辅助功能（Accessibility）**：读取前景窗口控件结构、校验地址栏内容并执行键鼠操作（**必需**）。
2. **屏幕与系统音频录制（Screen Recording）**：仅在执行任务或 Live 看屏时采集目标窗口画面（不录制系统音频，**必需**）。
3. **麦克风（Microphone）**：开启语音输入与实时打断（**必需**）。
4. **语音识别（Speech Recognition）**：仅在使用 **macOS 系统听写** 时需要开启。

---

## 模型配置方式说明

点击顶部菜单栏 **AirCue 图标 → 模型方案**。首次安装启动时，所有服务地址、模型 ID 与 API Key 均为**空**（不内置任何密钥）。

点击右上角 **空白导入** 创建新方案（已有方案可点 **复制** 快速派生）；所有修改只有点击底部 **保存并启用** 后才会生效，点 **还原** 可放弃未保存草稿。你可保存多个方案，通过 **我的方案** 或右键菜单栏 **切换方案** 一键切换。

### 三种推荐组合一览

| 方案组合 | 语音输入方式 | 视觉决策与定位 | 适用场景 |
| --- | --- | --- | --- |
| **1. WebRTC · 共用实时模型** | 实时音视频模型（SDP + 实时转写） | 同一实时模型看屏执行（可选配高清定位模型兜底） | **延迟最低**，推荐日常全双工 Live 交互 |
| **2. WebRTC · 独立视觉模型** | WebRTC 实时语音（可选允许看屏进入 Live） | 独立的 Chat / Responses / WebSocket 视觉模型 | 想要实时语音打断，同时用更强的独立视觉模型做复杂任务 |
| **3. ASR + 视觉** | 系统中文听写 / HTTP 转写 / WebSocket 流式识别 | 任意兼容 OpenAI Chat / Responses / WebSocket 的视觉模型 | **自由度最高**，可接任意大模型 API 与专业 ASR |

---

### 详细配置步骤

#### 方式一：WebRTC · 共用实时模型（推荐 · 全双工 Live）

1. 在 **模型方案** 中填写 **方案名称**，点击模式卡片选择 **WebRTC（实时音视频）**。
2. 点击 **实时模型**：
   - 核对 **允许实时模型看画面** 开关。新方案可能默认开启，请确认是否愿意向此服务发送画面。开启后连接时会自动协商 Live 模式。
   - 填写 **服务地址**（HTTPS API 根路径，例如 `https://your-provider.example.com/compatible-mode/v1`）、**API 密钥** 与支持实时音视频的模型 ID（也可点 **获取** 从 `/models` 列表检索）。
   - 可选的信令地址留空即可自动推导。
3. 点击 **视觉模型**：
   - 顶部保持选中 **共用实时模型**。
   - **强烈推荐（可选）**：在下方 **视觉定位** 卡片中填写一个非实时高清 **定位模型**（或点击切换为独立定位接口），当 Live 遇到密集小图标、选集列表或复杂文字输入时，会自动升级到高清视觉模型接管。
4. 点击 **保存并启用**。

#### 方式二：WebRTC · 独立视觉模型

1. 选择模式 **WebRTC（实时音视频）**，先进入 **实时模型** 填好实时语音服务地址、模型 ID 与密钥（可按需勾选 **允许实时模型看画面**）。
2. 进入 **视觉模型**，将顶部切换为 **独立视觉模型**：
   - 选择视觉接口协议：`Chat`（`/chat/completions`）、`Responses`（`/responses`）或 `WebSocket`。
   - 填写视觉模型的 **服务地址**、**API 密钥** 与主模型 ID。
   - 可选填写 **备用模型**（同一接口下的更强模型 ID）：连续两步无明显画面变化时自动升级，步态恢复后自动回落。
3. 点击 **保存并启用**。

#### 方式三：ASR + 视觉（任意语音识别 + 任意视觉模型）

1. 选择模式 **ASR + 视觉（语音转文字）**。
2. 进入 **语音识别**，顶部三选一：
   - **系统听写**：使用 macOS 原生中文识别，**无需填写地址和密钥**。
   - **HTTP**：填写兼容 `/audio/transcriptions` 的服务地址、模型 ID 与密钥。v0.3.0 按停顿分段转写，请求指定中文（`language=zh`）。
   - **WebSocket**：在 **服务地址** 填 HTTPS API 根地址，填写模型 ID 和密钥。自定义 `wss://` 地址填在 **直连地址**，能自动推导时留空。需要单独的转写模型时再填 **转写模型**。
     - *豆包方舟 Plan 双向流式识别*：在 **语音识别 → WebSocket** 的服务地址粘贴 `https://ark.cn-beijing.volces.com/api/plan/v3` 或 `wss://openspeech.bytedance.com/api/v3/plan/sauc/bigmodel_async`，填入你自己的套餐密钥即可自动匹配双向流式协议与固定模型，无需手动查询 `/models`。
3. 进入 **视觉模型**，选择 `Chat` / `Responses` / `WebSocket`，填写任意支持图片输入的视觉模型服务地址、密钥与模型 ID（可选填 **备用模型**）。
4. 点击 **保存并启用**。

#### 进阶选项（模型方案 → 高级设置）

- **动作输出与思考**：对支持独立定位/非实时视觉模型的方案，可切换 **工具调用 / JSON** 输出格式，设置 **思考等级** 与 **参数字段**（支持禁用思考字段以兼容第三方中转）。
- **复杂任务规划（快慢双脑）**：打开开关后，可选择 **规划接口**、**规划模型**（留空则自动选择可用非实时模型）及 **思考等级**。简单步骤由快脑直出，复杂多步任务由慢脑在后台并行拆解与纠偏。
- **按需长期偏好记忆**：开启后仅在本地记录稳定偏好（如常用风格/工具习惯），执行任务时按相关性按需召回，绝不塞满上下文；可随时点击 **清空本次对话记忆** 或 **清空长期记忆**。

---

### 命令行配置与状态检查（可选）

用下面的命令检查主模型、密钥配置标记和部分权限。系统听写的语音识别权限请在「系统权限」中核对。实际连接需要[另做一次测试](docs/INSTALL_AGENT.md#验证结果)。

```bash
/Applications/AirCue.app/Contents/MacOS/AirCue --status
```

> 建议在「模型方案」的「API 密钥」栏输入密钥。高级用户可通过受保护的标准输入向 `--configure-stdin` 依次传入两行（服务地址、密钥），不要把密钥写进命令行或聊天。此命令可能切换当前接口并覆盖同地址密钥。新地址默认使用 `Chat`，模型 ID 为空，仍需在界面确认协议、选择模型并保存。

### 常用快捷键

| 快捷键 | 功能 |
| --- | --- |
| `⌥ 空格` | 短按切换持续聆听；ASR 模式下按住超过 0.5 秒松开即对讲 |
| `⌃⌥ 空格` | 呼出顶部悬浮指令条（支持任务执行中途输入文字直接插话纠偏） |
| `Esc` | 任务运行时全局急停，立即中止动作并释放已按下的键鼠状态 |

---

## 核心架构与安全边界

- **纯菜单栏磨砂玻璃界面（SwiftUI / AppKit）**
  - `LSUIElement = true` 与 `.accessory` 策略，无 Dock 图标打扰；基于 `NSView.displayLink`（`QuartzCore`）的 60/120fps 独立虚拟黑标，空闲时零 CPU 占用，遵循系统「减弱动态效果 / 降低透明度」辅助功能设置。
  - 内置 **屏幕引导模式（只标不点）** 与 **磨砂玻璃便签浮窗**，标注层 `ignoresMouseEvents = true` 且 `sharingType = .none`，不会遮挡操作也不会被下一帧截屏重复采集。
- **本地 Rust 安全策略内核（`Core/src/lib.rs`, `libcptdive_core`）**
  - 提供 JSON Schema 动作校验（`cpt_validate`）、多级风险评审（`cpt_review`）、坐标映射（`cpt_map`）与帧差计算（`cpt_delta`）。
  - 强制单回合单一动作输出；强制拦截密码/凭据管理器自动化、高危终端命令与不可逆支付/删除操作；风险确认卡片提供 `低风险` / `中风险` / `高风险` 分级提示。
- **语音理解、应用自主选路与单击落点校准**
  - 未指定应用时，向模型提供精简的本机应用能力摘要（不含安装路径、私有文件类型或自定义 URL 协议），由模型自主决定操作路径。
  - 地址栏输入通过 macOS Accessibility 严格回读校验，自动剥离浏览器行内自动补全预测后缀后再执行回车，防止误跳转。
  - 普通视觉单击结合本地 Vision OCR 校准落点，并在动作前复核窗口与目标周围画面。
- **本机数据存储、隐私与日志**
  - 方案配置保存于 `~/Library/Application Support/AirCue/preferences.json`；API Key 保存于同目录 `credentials.json`（目录 `0700`、文件 `0600` 权限保护，**绝不写入代码库或上传**）。
  - 任务历史与便签存于 `~/Library/Application Support/AirCue/history.sqlite3`（WAL 模式，敏感内容入库前自动脱敏，不持久化保存截图或录音）。
  - 诊断时间线位于 `~/Library/Application Support/AirCue/Logs/AirCue-<时间戳>.jsonl`，总量上限自动控制在 **2 GB** 并按最旧文件自动轮转清理。

---

## 从源码构建与测试

环境要求：macOS 14+（Apple Silicon）、Xcode Command Line Tools（Swift 5）、Rust（`>= 1.85`，或通过 `python3 Scripts/bootstrap-rust.py` 安装到 `.build`）。

```bash
# 1. 运行核心单元测试（含 Rust 安全内核 + Swift 核心与 Skydive 一致性测试）
Scripts/test-core.sh

# 2. 运行 Live 实时会话、回执、打断与日志轮转测试（完全离线模拟）
Scripts/test-core.sh --live

# 3. 其他专项离线测试
Scripts/test-core.sh --model-config
Scripts/test-core.sh --app-routing
Scripts/test-core.sh --click-alignment

# 4. 首次构建初始化本地签名身份（已有本地签名可跳过）
python3 Scripts/sign-local.py init

# 5. 编译并签名 dist/AirCue.app
./build.sh
codesign --verify --strict --verbose=2 dist/AirCue.app
```

---

## 开源协议

本项目采用 **MIT** 与 **Apache License 2.0** 双重开源协议（`MIT OR Apache-2.0`），你可根据自身需要任选其一遵守：

- [MIT License](LICENSE-MIT)
- [Apache License, Version 2.0](LICENSE-APACHE)

除非你明确另作声明，任何向本项目提交的贡献均默认按上述 `MIT OR Apache-2.0` 双协议授权，不附带额外条款。
