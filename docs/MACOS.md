# macOS 安装与模型配置

[返回 AirCue 首页](../README.md) · [快速上手](../README.md#快速上手)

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
