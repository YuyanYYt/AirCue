# AirCue (`com.aircue.mac`)

AirCue 是一款面向 macOS 14+ 的极简纯菜单栏（`.accessory`）桌面智能引导与操作助手。结合本地 SwiftUI / AppKit 磨砂玻璃工作台与 Rust 安全策略内核，AirCue 支持语音实时打断与纠偏、多供应商视觉模型调度、屏幕教学标注（引导模式）以及本地任务/便签持久化。

---

## 核心架构

- **纯菜单栏常驻界面（`Sources/Application.swift`, `Design.swift`, `Workspace.swift`, `Panels.swift`）**
  - `LSUIElement = true` 与 `.accessory` 策略，无 Dock 图标打扰；状态栏采用模板图标 `Resources/AirCueMenuBar.svg`。
  - 左键打开磨砂玻璃工作台（`NSPopover`，包含 **控制 / 引导 / 演练 / 记录 / 便签 / 权限 / 设置** 7 个页签）；右键弹出快捷菜单。
  - 基于 `NSView.displayLink`（`QuartzCore`）的 60/120fps 平滑虚拟黑标（`PointerArt`），空闲时零 CPU 占用，支持独立光标与系统辅助功能（减弱动态效果 / 降低透明度）。
- **Rust 安全内核（`Core/src/lib.rs`, `Core/CptCore.h`）**
  - 通过静态库 `libcptdive_core` 提供 JSON Schema 动作校验（`cpt_validate`）、多级风险评审（`cpt_review`）、坐标映射（`cpt_map`）与帧差计算（`cpt_delta`）。
  - 强制单回合单一动作输出、拦截密码/凭据管理工具（如钥匙串访问、1Password 等）自动化、拦截高危终端命令与不可逆支付/删除操作。
- **桌面感知与语音引擎（`Session.swift`, `Desktop.swift`, `WindowFrames.swift`, `Voice.swift`）**
  - 任务级 `FrameSlot`（`SCStream` 单窗口最新帧复用），动作执行后立即使缓存时间戳失效，异常时无缝回退单帧截取。
  - 支持系统中文听写、阿里云百炼实时识别（`qwen-audio-3.1-asr-flash-streaming` / `fun-asr-realtime`）与火山流式识别（`ArkSpeech`）。
- **SQLite 持久化（`Store.swift`）**
  - `~/Library/Application Support/AirCue/history.sqlite3` 启用 WAL 模式与 `synchronous=NORMAL`，独立保存 `sessions`、`events`、`tasks`、`notes` 与 `state`；敏感内容入库前自动脱敏，不保存截图或录音。

---

## 主要能力（P0 – P3）

1. **语音插话、指令条纠偏与全局 Esc 急停（P0）**
   - 执行过程中可通过语音停顿/改口（`SpeechBargeIn` / `SpeechSteering`）或顶部悬浮指令条（`⌃⌥ 空格`）直接切换方向，新任务自动继承短期上下文。
   - 任务运行时动态注册全局 `Esc` 急停热键（指令条开启或模型派发 `ESC` 按键时自动让位），休眠/锁屏/切换空间自动停机并清理浮层。
2. **双模语音、L1 → L2 自动升级与轻量预检（P1）**
   - 语音快捷键（`⌥ 空格`）：短按（`<= 350ms`）切换持续聆听，长按（`> 350ms`）松开即完成对讲并排空多句队列。
   - 连续两步无明显画面变化时自动由主视觉模型（L1）升级至备选模型（L2），步态恢复后自动回落。
   - 非严格模式下先核对窗口、焦点与控件命中，未变化时跳过重复完整截屏。
3. **风险分级保护与屏幕反馈（P2）**
   - 确认卡片展示 `低风险` / `中风险` / `高风险` 徽章；对敏感应用与高危操作强制人工确认。
   - 浮窗胶囊在发生语音插话、指令条纠偏或 `Esc` 急停时展示 1.5 秒瞬态反馈条。
4. **屏幕引导模式与便签浮窗（P3）**
   - **引导模式（只标不点）**：通过 `annotate` / `clear_annotations` 在目标窗口上方绘制可穿透（`ignoresMouseEvents = true`, `sharingType = .none`）的高亮框、圆圈、箭头与说明气泡，不改动用户界面，且不会被下一帧截屏重复采集。
   - **便签浮窗**：支持独立的磨砂玻璃便签面板，记录常用指令或工作上下文并持久化到本机 SQLite。

---

## 模型与密钥配置

- **多供应商与双协议支持（`Sources/Connection.swift`）**
  - 内置阿里云百炼、火山方舟、火山 Agent Plan、OpenAI、OpenRouter 与本地 Ollama / vLLM 预设，支持新增、编辑与删除自定义供应商。
  - 每个供应商可独立配置 **Chat Completions（`/chat/completions`）** 或 **Responses（`/responses`）** 协议、思考模式（`ThinkingMode`）、Function Tool Calls 以及 L1 主模型 / L2 备选模型。
  - 支持一键拉取在线 `/models` 目录，内置关键字实时搜索与「仅视觉」过滤及能力徽章（`视觉` / `通用` / `纯文本`）。
- **钥匙串隔离**
  - 所有 API 密钥均按规范化服务地址独立写入 macOS 登录钥匙串服务 `com.aircue.mac.connection`（`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`），绝不落盘到配置文件或日志。

---

## 构建、签名、测试与 CLI

> 以下操作均在 `/Users/yuyan/工作/AirCue` 内执行。

```bash
# 1. 运行离线 Rust 与 Swift 单元测试
cd /Users/yuyan/工作/AirCue
Scripts/test-core.sh

# 2. 构建并签名 dist/AirCue.app（使用 .env.aircue-signing 本地证书）
./build.sh
codesign --verify --strict --verbose=2 dist/AirCue.app

# 3. 无头查看当前模型、钥匙串与系统权限状态（不输出任何明文密钥）
dist/AirCue.app/Contents/MacOS/AirCue --status

# 4. 通过标准输入写入指定供应商 API Key 到 com.aircue.mac.connection 钥匙串
printf '%s\n%s\n' "https://dashscope.aliyuncs.com/compatible-mode/v1" "<YOUR_API_KEY>" \
  | dist/AirCue.app/Contents/MacOS/AirCue --configure-stdin
```

首次运行请前往 **系统设置 → 隐私与安全性** 为 `AirCue` 开启以下权限：
- **辅助功能（Accessibility）**：读取前景窗口控件并执行键鼠交互。
- **屏幕与系统音频录制（Screen Recording）**：采集目标窗口画面供视觉模型定位（不录制系统音频）。
- **麦克风 & 语音识别（Microphone / Speech Recognition）**：开启语音指令与持续聆听。
