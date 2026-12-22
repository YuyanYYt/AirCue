# AirCue (`com.aircue.mac`)

AirCue 是一款面向 macOS 14+ 的极简纯菜单栏（`.accessory`）桌面智能引导与操作助手。结合本地 SwiftUI / AppKit 磨砂玻璃工作台与 Rust 安全策略内核，AirCue 支持语音实时打断与纠偏、多供应商视觉模型调度、屏幕教学标注（引导模式）以及本地任务/便签持久化。

---

## 核心架构

- **纯菜单栏常驻界面（`Sources/Application.swift`, `Design.swift`, `Workspace.swift`, `Panels.swift`）**
  - `LSUIElement = true` 与 `.accessory` 策略，无 Dock 图标打扰；状态栏采用模板图标 `Resources/AirCueMenuBar.svg`。
  - 左键打开工作台（`NSPopover`），可选择 **控制台 / 模型方案 / 系统权限**。右键可切换已保存方案、配置模型或开始和停止语音。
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
   - 短按 `⌥ 空格` 切换持续聆听。ASR 模式下按住超过 0.5 秒再松开可完成对讲。WebRTC 模式下由服务端判断句末，按快捷键或 Esc 停止。
   - 连续两步无明显画面变化时自动由主视觉模型（L1）升级至备选模型（L2），步态恢复后自动回落。
   - 非严格模式下先核对窗口、焦点与控件命中，未变化时跳过重复完整截屏。
3. **风险分级保护与屏幕反馈（P2）**
   - 确认卡片展示 `低风险` / `中风险` / `高风险` 徽章；对敏感应用与高危操作强制人工确认。
   - 浮窗胶囊在发生语音插话、指令条纠偏或 `Esc` 急停时展示 1.5 秒瞬态反馈条。
4. **屏幕引导模式与便签浮窗（P3）**
   - **引导模式（只标不点）**：通过 `annotate` / `clear_annotations` 在目标窗口上方绘制可穿透（`ignoresMouseEvents = true`, `sharingType = .none`）的高亮框、圆圈、箭头与说明气泡，不改动用户界面，且不会被下一帧截屏重复采集。
   - **便签浮窗**：支持独立的磨砂玻璃便签面板，记录常用指令或工作上下文并持久化到本机 SQLite。

---

## 模型方案

点击菜单栏图标，进入 **模型方案**。首次使用时，服务地址、模型 ID 和密钥均为空。已经配置过的用户可点 **复制** 保留当前组合，也可点 **空白导入** 从头填写。只有点击 **保存并启用** 才会替换当前方案，**还原** 可以放弃草稿。

| 组合 | 语音输入 | 视觉处理 |
| --- | --- | --- |
| WebRTC 共用实时模型 | 填写支持 SDP 信令和实时转写事件的媒体模型 | 同一模型还需支持 WebSocket 图像输入与工具调用，可另填视觉直连地址 |
| WebRTC 独立视觉 | 实时模型接收语音 | 选择 **视觉模型 → 独立视觉模型**，单独填写视觉接口。AirCue 不通过语音连接发送桌面实况 |
| ASR + 视觉 | 系统中文听写、HTTP 分段转写或 WebSocket 流式识别 | 独立选择 Chat Completions、Responses 或 WebSocket 视觉接口 |

1. 选择方式后，点 **实时模型** 或 **语音识别** 设置输入。HTTP 转写使用 `/audio/transcriptions`。WebSocket 语音需要兼容实时转写事件，可分别指定会话模型和转写模型。使用系统听写时只需配置视觉服务。
2. 点 **视觉模型** 设置接口和模型 ID。可直接输入模型 ID，也可以点 **获取** 从服务的 `/models` 目录搜索。目录中的类型依据名称推断，实际能力取决于服务。视觉模型需要支持图片输入和对应的动作输出格式。
3. 服务地址填写 HTTPS API 根路径。可选的 WebRTC 信令地址和 WebSocket 直连地址会携带对应接口的密钥，请仅填写可信服务。HTTP 和 WS 明文连接仅适用于本机或受支持的局域网地址。需要跨接口定位、备用模型或单独的任务规划模型时，在 **视觉模型** 和 **高级设置** 中配置。
4. 给方案命名后点击 **保存并启用**。多个方案可从控制台、**我的方案** 或菜单栏右键的 **切换方案** 直接切换。聆听和执行期间仍可编辑，停止后再应用。界面显示的就绪状态只反映本机配置与系统权限，远端兼容性需结合实际服务验证。

使用豆包方舟 Plan 双向流式识别时，选择 **ASR + 视觉 → 语音识别 → WebSocket**，在服务地址粘贴 `https://ark.cn-beijing.volces.com/api/plan/v3` 或 `wss://openspeech.bytedance.com/api/v3/plan/sauc/bigmodel_async`。AirCue 会自动匹配双向流式接口和固定模型 `bigmodel`，无需查询 `/models`。填入套餐密钥并单独选择视觉模型后即可保存。

### 配置与凭据

- `~/Library/Application Support/AirCue/preferences.json` 保存当前方案和其他已保存方案。旧版本的设置可直接读取。引导模式、历史记录和操作偏好独立于方案。
- `credentials.json` 位于同一目录，使用本机文件权限保护（目录 `0700`，文件 `0600`），以明文保存。密钥按服务地址复用，相同地址的语音可使用独立密钥。移除方案会保留密钥，点 **清除** 会影响共用该地址的方案。不要将配置目录或签名私钥提交到仓库。
- 点击 **获取** 会请求对应服务的模型目录。启用实时方案后，应用可提前建立备用连接。请在开始聆听前检查服务地址和屏幕共享范围。

---

## 语音理解与应用选择

普通任务由当前操作模型在观察画面时选择应用。开启双脑并进入复杂任务规划时，规划模型也会看到同一份应用目录。两者共用 [AppRouting.swift](Sources/AppRouting.swift) 的语义规则，分别输出下一步动作和分阶段计划。新增能力时优先补充可验证的系统元数据与提示词，避免用应用名单、意图词表或正则表达式替代模型判断。

- 用户未指定应用时，AirCue 从 macOS 的应用目录与运行进程读取候选信息。请求可能把显示名称、应用类别、查看或编辑角色、部分公开文件类型、默认处理程序和运行状态，连同目标和当前画面发给配置的模型。应用目录不包含安装路径、包标识、私有文件类型和自定义网址协议。请使用可信的模型服务。
- 用户在控制台选定应用、明确指定应用或限定网页操作时，保留指定范围。练习、引导和严格模式不会提供完整应用目录。模型选择的应用在执行前要经过本机目录、安装身份和权限检查。能找到应用并不表示已登录或有内容访问权。
- 空闲时，完整语句可以省略动作动词。模型根据上下文与可见控件理解口误和错字。正在执行任务时仍保护当前任务、待输入原文和未结束的语句。急停在本地立即处理。WebRTC 没有可用转写时会提示重说，不凭画面猜测指令。

可用 `Scripts/test-core.sh --app-routing` 离线验证应用目录、语音分句、纠错、急停与浏览器范围。该测试不调用云端模型，也不操作真实窗口。

## 构建、签名、测试与 CLI

> 在仓库根目录执行。全新项目首次构建时可用 `python3 Scripts/sign-local.py init` 初始化本机签名。已有签名请继续使用原身份。

```bash
# 1. 测试菜单配置、方案切换、协议和本地模拟接口
Scripts/test-core.sh --model-config

# 2. 构建并签名 dist/AirCue.app（使用 .env.aircue-signing 本地证书）
./build.sh
codesign --verify --strict --verbose=2 dist/AirCue.app

# 3. 无头查看当前模型、本机密钥配置状态与系统权限（不输出任何明文密钥）
dist/AirCue.app/Contents/MacOS/AirCue --status

# 4. 通过标准输入将 API Key 保存到本机凭据文件
printf '%s\n%s\n' "https://dashscope.aliyuncs.com/compatible-mode/v1" "<YOUR_API_KEY>" \
  | dist/AirCue.app/Contents/MacOS/AirCue --configure-stdin
```

首次运行请前往 **系统设置 → 隐私与安全性** 为 `AirCue` 开启以下权限：
- **辅助功能（Accessibility）**：读取前景窗口控件并执行键鼠交互。
- **屏幕与系统音频录制（Screen Recording）**：采集目标窗口画面供视觉模型定位（不录制系统音频）。
- **麦克风** 用于语音输入。选择系统听写时还需要 **语音识别** 权限。
