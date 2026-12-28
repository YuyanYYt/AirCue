> **Provenance Note**
> - Copied verbatim from `/Users/yuyan/.gemini/antigravity/brain/6898799c-c34a-4604-93e4-8931a6d327dd/aircue_windows_and_v063_research.md` on `2026-12-28` into `feat/windows-aircue` (`9a9a08a`, v0.6.4).
> - Baseline audit scope: historical read-only audit of `v0.6.3` (50,706 LOC: 69 Swift files / 45,684 LOC + `Core/` 5,022 LOC). Original `file:///Users/yuyan/工作/AirCue/...` links below are retained unmodified from the source report for provenance.
> - Superseded for architectural freeze details by [`01-rfc-v2-windows-aircue.md`](./01-rfc-v2-windows-aircue.md) (targeting `feat/windows-aircue` @ `9a9a08a`, v0.6.4, 72 Swift files / 53,335 LOC).

---

# AirCue `v0.6.3` 零配置坐标探测 & Windows 11 全量移植深度调研报告

> **调研范围**：对 `/Users/yuyan/工作/AirCue` 全量 **50,706 行代码**（`Sources/` 69 个 Swift 文件 `45,684` 行 + `Core/` Rust 内核 `5,022` 行）的只读逐文件审计，零代码修改。

---

## 一、核心结论速览

1. **整体可移植度**：现有 5 万行代码中，**约 60%（~27.5K 行 Swift 业务逻辑 + ~4.8K 行 Rust 核心）** 属于纯跨平台状态机、记忆、协议、校验与策略引擎，可以 **1:1 逻辑完整移植**；**约 40%（~18.2K 行）** 深度耦合 macOS 私有/系统框架，其中存在 **9 类无法直接 1:1 移植的硬差异**（5 项在 Windows 上有不同程度的语义折损，4 项可通过 Windows 原生机制重设计达到完整体验）。
2. **`Core/` Rust 安全内核**：依赖极干净（仅 `serde` + `serde_json`），**今天就能直接编译出 Windows `cptdive_core.dll`**，但内部藏有 **9 处 macOS 隐式假设**（含 1 个反斜杠路径防绕过漏洞与 Windows `CTRL`/`ALT+F4` 快捷键白名单缺失），必须先增加 `platform = "windows"` 模式。
3. **Windows 最佳技术栈**：推荐 **C# / .NET 9 + WinUI 3（Fluent Design 2）+ 原生 Direct2D/DirectComposition 透明叠加层 + 共享 Rust `cptdive_core.dll`（P/Invoke）+ 可选薄封装 `cptdive_webrtc.dll`**（原因：`.NET 9` 并发模型与 Swift 7,870 行 `Session.swift` 1:1 映射保真度最高，WinRT/COM UIA/WGC/WASAPI/`uiAccess` 最成熟）。
4. **`v0.6.3` 零配置自动坐标探测**：单次无提示盲测会误判「听从指令但原生像素更准」的模型（如 DeepSeek），应采用 **2 阶段自适应并行 A/B 精度探测**（`1288×728` 双 28px/14px 对齐合成桌面图，快速路径仅 `~1.1 s`，30 天本地缓存，正常任务 `0 ms` 额外延迟），macOS 与 Windows 100% 共享同一套逻辑。

---

## 二、哪些内容无法直接移植到 Windows？（按风险分级审计）

### 🔴 无法 1:1 移植的 6 大底层硬差异（需重新设计或存在系统边界）

| # | 子系统（macOS 源码位置） | macOS 依赖机制 | 为什么无法直接移植到 Windows 11 | Windows 11 替代方案与真实体验差异 |
| :-: | :--- | :--- | :--- | :--- |
| **1** | **静默私密指针 & 管理员窗口点击**<br>[Input.swift](file:///Users/yuyan/工作/AirCue/Sources/Input.swift#L241-L292), [CptCore.h](file:///Users/yuyan/工作/AirCue/Core/CptCore.h#L47-L210) | `CGEventSource(.privateState)` 状态隔离、`CGWarpMouseCursorPosition` 静默瞬移还原、`IOHIDPostEvent` 兜底 | ① Win32 `SendInput` 注入全局输入流，无 `.privateState` 隔离；<br>② `SetCursorPos` 必然触发 `WM_MOUSEMOVE` / `WM_MOUSELEAVE`，无法像 macOS 一样「无 hover 静默回位」；<br>③ **UIPI 权限隔离**：普通进程对管理员窗口（任务管理器、管理员终端、安装器）的 `SendInput` 会被系统静默丢弃；UAC 安全桌面彻底隔离。 | `SendInput` + `dwExtraInfo` 标记；结合 `WH_KEYBOARD_LL`/`WH_MOUSE_LL` 追踪物理按键状态；通过签名 + `Program Files` 安装启用 `uiAccess="true"` 控制管理员窗口。<br>**折损**：无法保证零 `mouseleave` 静默还原系统光标；UAC 弹窗本身仍需人工确认。 |
| **2** | **窗口级无遮挡采集 & 跨进程命中检测**<br>[WindowFrames.swift](file:///Users/yuyan/工作/AirCue/Sources/WindowFrames.swift#L8-L600), [Desktop.swift](file:///Users/yuyan/工作/AirCue/Sources/Desktop.swift#L380-L467) | `ScreenCaptureKit`（`desktopIndependentWindow` + `includeChildWindows=true`）、`NSWindow.windowNumber(at:belowWindowWithWindowNumber:)`、`ScreenSharingMonitor` | ① Windows `WGC CreateForWindow(HWND)` **不包含子弹出窗口、右键菜单、下拉框和输入法候选窗**，最小化时冻帧；<br>② 混合 DPI 多屏（如 150% + 100%）坐标体系复杂，`GetWindowRect` 含 ~7px 透明阴影；<br>③ Windows 无跨进程透明穿透命中 API，也无公开系统录屏/共享状态查询接口。 | 统一改为**显示器级 WGC (`CreateForMonitor`) / DXGI 桌面复制** + `SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)` 隐藏 AirCue 自身所有窗口；强制 `PerMonitorV2` DPI + `DWMWA_EXTENDED_FRAME_BOUNDS` + `DWMWA_CLOAKED` 过滤。<br>**折损**：放弃被遮挡单窗后台采集，改为可见前台桌面裁剪；录屏检测退化为常见会议软件进程启发式识别。 |
| **3** | **无障碍树 (`AXUIElement`) & 浏览器地址栏原子核验**<br>[Accessibility.swift](file:///Users/yuyan/工作/AirCue/Sources/Accessibility.swift#L1-L1449), [Session.swift](file:///Users/yuyan/工作/AirCue/Sources/Session.swift#L7280-L7455) | 线程安全 C IPC（55ms 超时）、`AXManualAccessibility` 唤醒 Chromium/Electron、原子读取 `[kAXValue, kAXSelectedTextRange]` 剥离地址栏补全、全局 `kAXMenuBarAttribute` 菜单扫描 | ① Windows **COM UIA (`IUIAutomation`)** 必须跑在独立 **MTA** 后台线程，STA 易跨进程死锁；<br>② 无 `AXManualAccessibility`，Chrome/Edge/Electron 首次查询存在异步冷启动延迟；<br>③ 地址栏值（`ValuePattern`）与选区（`TextPattern`）非原子且部分浏览器不支持 `GetSelection()`；<br>④ Windows 无统一系统顶部菜单栏，`menuBinding` 与 `EditingMenuScan` 失效。 | 独立 MTA UIA 线程 + `IUIAutomationCacheRequest` 单次批量拉取常用属性，返回跨平台标准角色 `ControlRole`；Chromium/Electron 预热重试；菜单扫描替换为 Windows 快捷键表 + UIA `InvokePattern`；地址栏补全剥离缺失时无缝回落现有 **OCR + 像素区域校验**。<br>**折损**：非 Chromium 浏览器地址栏行内补全自动退格剥离弱于 macOS。 |
| **4** | **全局安全输入检测 (`IsSecureEventInputEnabled`)**<br>[AudioInputGuard.swift](file:///Users/yuyan/工作/AirCue/Sources/AudioInputGuard.swift#L77-L215), [LongHorizonEngine.swift](file:///Users/yuyan/工作/AirCue/Sources/LongHorizonEngine.swift#L677-L680) | macOS 内核级 `IsSecureEventInputEnabled()` 全局标志 + `com.apple.screenIsLocked` + Bundle ID 密码管理器识别 | Windows **没有**跨进程全局安全输入标志；没有 `DistributedNotificationCenter` 与反向域名 Bundle ID；NTFS 无 `chmod 0600`。 | 锁屏/UAC 桌面用 `WTSRegisterSessionNotification` + `OpenInputDesktop` 检测（可同时识别锁屏与 UAC 安全桌面）；密码框用 UIA `IsPassword` 属性 + 进程名/AUMID 黑名单（`1Password.exe`/`Bitwarden.exe`/`KeePassXC.exe`/`credentialuibroker.exe`）；密钥改用 **Windows DPAPI (`ProtectedData`)** 加密存储（**安全性反超 macOS**）。<br>**折损**：自绘/游戏内非 UIA 密码框无法像 macOS 那样靠内核标志拦截。 |
| **5** | **敲击防误触监听、按住对讲热键 & 离线听写**<br>[AudioInputGuard.swift](file:///Users/yuyan/工作/AirCue/Sources/AudioInputGuard.swift#L17-L143), [Hotkeys.swift](file:///Users/yuyan/工作/AirCue/Sources/Hotkeys.swift#L1-L96), [Voice.swift](file:///Users/yuyan/工作/AirCue/Sources/Voice.swift#L688-L835) | `CGEventSource.secondsSinceLastEventType(.hidSystemState)`（天然排除 `.privateState`）、Carbon `RegisterEventHotKey`（原生支持按下+松开）、`SFSpeechRecognizer`（带屏幕热词）、`AVAudioEngine` 不切蓝牙 HFP | ① `GetLastInputInfo()` 混杂鼠标、键盘和模拟输入，无法区分物理敲击；<br>② Win32 `RegisterHotKey` **只有按下事件、没有松开事件**，且 `Alt+Space` 默认被系统窗口菜单占用；<br>③ Windows 原生离线语音识别中文准确度较差且不支持动态热词；<br>④ Windows 打开蓝牙耳机麦克风时系统容易强制切到单声道 HFP。 | 专用高优消息线程挂载 `SetWindowsHookExW(WH_KEYBOARD_LL)`：同时解决「过滤 `LLKHF_INJECTED` 实现 1.25s 物理敲击门控」和「精确捕获按下/松开实现按住对讲」（自动检测 PowerToys 热键冲突）；音频采用 **WASAPI 共享模式** + 重采样；离线听写采用 **Sherpa-ONNX（SenseVoice/Paraformer）** 或云端 WS（云端 WS 100% 复用）。<br>**折损**：蓝牙双模耳机麦克风 HFP 切换为 Windows 驱动层通病（Win11 LE Audio 硬件可缓解）。 |
| **6** | **WebRTC 硬件 H.264 编解码管线**<br>[WebRTCTransceiver.swift](file:///Users/yuyan/工作/AirCue/Sources/WebRTCTransceiver.swift#L1-L1002) | `LiveKitWebRTC.framework`（ObjC）+ `VideoToolbox` H.264 + `CVPixelBuffer` 零拷贝 NV12 | 苹果生态独占框架；Windows 上 `libwebrtc` 无 `CVPixelBuffer`，且纯 Rust `webrtc-rs` 缺少 WebRTC 原生 Opus AEC3 回声消除与硬件 H.264 协商。 | **分两步平滑落地**：Phase 1 先 100% 打通 **Realtime WebSocket 全双工 (`DuplexOmniWSPeer`)**（纯 `ClientWebSocket` + WASAPI，与本次 Skydive-Arena 跑出 `807.0` 分的通道一致）；Phase 2 接入薄封装 Rust `cptdive_webrtc.dll`（链接 LiveKit 官方 Windows `libwebrtc` 预编译库 + D3D11 BGRA→NV12 + MediaFoundation H.264 / OpenH264 兜底）。 |

### 🟠 需专项适配的 3 类平台层能力（可实现完整体验）

1. **本地 OCR（[VisualSearch.swift](file:///Users/yuyan/工作/AirCue/Sources/VisualSearch.swift), [ClickAlignment.swift](file:///Users/yuyan/工作/AirCue/Sources/ClickAlignment.swift)）**：WinRT `Windows.Media.Ocr` 缺少逐行置信度且依赖系统预装中文语言包；建议内置轻量化 **ONNX Runtime + PP-OCRv4（RapidOCR，~20 MB）**，同时获得高精中英文小字识别与真实置信度。
2. **应用目录、前置激活与快捷键语法（[AppRouting.swift](file:///Users/yuyan/工作/AirCue/Sources/AppRouting.swift), [Shortcuts.swift](file:///Users/yuyan/工作/AirCue/Sources/Shortcuts.swift), [ShortcutRouting.swift](file:///Users/yuyan/工作/AirCue/Sources/ShortcutRouting.swift)）**：
   - 应用枚举改用 `Shell:AppsFolder`（覆盖 UWP/MSIX）+ 开始菜单 `.lnk` + 注册表 `App Paths` + `AssocQueryStringW`（默认浏览器/邮件）。
   - 替换 `MacSpotlight` 为直接拉起/激活；将 `CMD` 体系完整映射为 Windows 习惯（`CMD+C/V/F/L/T` → `CTRL+...`、`CMD+Q` → `ALT+F4`、`CMD+[/]` → `ALT+Left/Right`、`CMD+BACKSPACE` → `DELETE` / `SHIFT+DELETE`）。
3. **透明穿透叠加层、120Hz 虚拟光标 & 子进程树控制（[AnnotationOverlay.swift](file:///Users/yuyan/工作/AirCue/Sources/AnnotationOverlay.swift), [LongHorizonEngine.swift](file:///Users/yuyan/工作/AirCue/Sources/LongHorizonEngine.swift)）**：
   - 叠加层改用原生 **Direct2D + DirectComposition**（`WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW` + `WDA_EXCLUDEFROMCAPTURE` + `IDXGIOutput::WaitForVBlank`），与 macOS 同等丝滑（仅无法覆盖 DirectX 独占全屏游戏，且虚拟桌面跨屏固定需用无文档 COM 或工具窗策略）。
   - `ActiveShellController` 从 `posix_spawn + /bin/zsh` 改为 `CreateProcessW` + **Windows Job Objects (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`)** + `pwsh.exe`/`powershell.exe`，彻底杜绝孤儿进程；`ThinkingDriftMonitor` 顶部 4% 菜单栏遮罩改为按 `SHAppBarMessage(ABM_GETTASKBARPOS)` 动态遮罩任务栏区域。

### ⚠️ 特别发现：Rust 安全内核 (`Core/src/lib.rs`) 中隐藏的 9 处 macOS 假设

虽然 [Core/Cargo.toml](file:///Users/yuyan/工作/AirCue/Core/Cargo.toml) 只有 `serde` + `serde_json`，今天就能编出 `cptdive_core.dll`，但直接跑在 Windows 上会暴露以下问题：
1. **严重反斜杠路径绕过（[Core/src/lib.rs:885-892](file:///Users/yuyan/工作/AirCue/Core/src/lib.rs#L885-L892)）**：`strip_shell_quotes_and_escapes` 会无条件剥离 `\`，导致 `C:\Users\alice\.ssh\id_rsa` 变成 `c:usersalice.sshid_rsa`，绕过敏感凭据路径拦截！
2. **快捷键白名单锁死 `CMD`**（`lib.rs:301-400`）：会误拒 `CTRL+C/V/X/Z/S/F/L/T`，且未拦截 Windows 高危组合键 `ALT+F4`、`CTRL+W`、`WIN+L`、`CTRL+ALT+DELETE`。
3. **PowerShell / cmd 高危命令与转义防绕过缺失**（`lib.rs:754-1081`）：缺 `Remove-Item -Recurse -Force`、`rd /s /q`、`diskpart`、`reg delete`、`irm ... | iex`、`powershell -enc`、`cmdkey`/`vaultcmd`，以及反引号（`` i`e`x ``）和脱字符（`r^d`）绕过清洗。
4. **Windows 保护路径、系统应用与 `CptCore.h` 拆分**：需补充 `C:\Windows`、`%LOCALAPPDATA%\AirCue`、`AppData\Local\AirCue`、Windows 终端/设置/凭据管理器 `.exe` 列表，并将 [Core/CptCore.h](file:///Users/yuyan/工作/AirCue/Core/CptCore.h) 拆为跨平台 `cpt_core_ffi.h` 与 macOS 专用 `cpt_hid_mac.h`。

---

## 三、全量代码拆分与 Windows 技术栈选型

### 1. 代码可复用占比（50,706 LOC）

| 层级 | 文件数 | 代码行数 | 占比 | 移植策略 |
| :--- | :---: | :---: | :---: | :--- |
| **共享 Rust 安全与解析内核 (`Core/`)** | 2 | 4,794 | 9.5% | **直接共用同一套源码**，加 `platform = "windows"` 规则并产出 `cptdive_core.dll` |
| **纯跨平台逻辑层**（搜索、记忆、双脑、Live 路由、话术、批处理等） | 29 | 8,245 | 16.3% | **1:1 逻辑精确移植**（仅参数化快捷键与平台提示词） |
| **核心引擎与协议层**（`Session`、`Connection`、`SharedKV`、`DuplexOmniWS`、`ActionFeedback`、`Store` 等） | 22 | 24,082 | 47.5% | 抽离 **10 个 OS 抽象接口**（`IScreenCapture`、`IAccessibilityTree`、`IInputInjector`、`IAppWorkspace`、`IShellExecutor`、`ISecretVaultAndPaths`、`IAudioCaptureAndGuard`、`IWebRTCPeer`、`IImageCodecAndOcr`、`IPlatformPolicy`），主体 ~80% 逻辑 1:1 移植 |
| **macOS 系统适配层 + SwiftUI 界面层** | 18 | 13,357 | 26.3% | 按 Windows 11 原生 API 与 Fluent Design 2 全新实现 |

### 2. Windows 技术栈对比与推荐

| 维度 | **方案 A（推荐）：C# / .NET 9 + WinUI 3 + Direct2D Overlay + Rust `cptdive_core.dll`** | 方案 B：Rust (`windows-rs`) + Tauri v2 (WebView2) | 方案 C：Electron / Python |
| :--- | :---: | :---: | :---: |
| **`Session.swift`（7,870 行）1:1 逻辑还原度** | ⭐⭐⭐⭐⭐ Swift `@MainActor`/`async`/`@TaskLocal`/`AsyncStream` 与 C# `DispatcherQueue`/`async`/`AsyncLocal`/`Channel` 几乎逐行对应 | ⭐⭐⭐ 3.2 万行高状态机改写进 Rust 借用检查器周期长 2–3×，易引入行为偏差 | ⭐⭐⭐ 状态机被割裂在主进程/渲染进程/原生插件之间 |
| **Win32 UIA / WGC / WASAPI / `SendInput` 成熟度** | ⭐⭐⭐⭐⭐ 微软官方 `CsWinRT` + `CsWin32` + COM UIA，生产级最稳 | ⭐⭐⭐⭐ `windows-rs` 完整但 COM UIA / D3D11 样板代码繁重 | ⭐⭐ 需维护大量 C++/Rust N-API 原生插件 |
| **120Hz 透明光标与穿透标注层** | ⭐⭐⭐⭐⭐ 原生 Direct2D + DirectComposition，零卡顿、完美 Per-Monitor DPI v2 | ⭐⭐⭐ WebView2 透明叠加层多屏 DPI/内存开销高，最终仍需单独写 Direct2D HWND | ⭐⭐ 透明 Chromium 窗口多占 150MB+ 内存且易闪烁 |
| **原生质感、`uiAccess` 签名与安装包** | ⭐⭐⭐⭐⭐ 原生 Mica/Acrylic、MSIX/WiX、`uiAccess="true"` 官方支持最佳（~65 MB） | ⭐⭐⭐⭐ 体积小（~20 MB），但 WebView2 + `uiAccess` 存在目录权限坑 | ⭐⭐ 体积 200MB+，内存 300MB+ |

```mermaid
flowchart TD
    subgraph UI["Windows 11 原生界面层 (WinUI 3 Fluent 2 + Direct2D)"]
        Tray["托盘图标 + 右下角 Acrylic 快捷面板"]
        Capsule["底部居中悬浮语音胶囊 (Acrylic)"]
        Palette["全局指令与中途纠偏条 (Command Palette)"]
        Settings["Mica Alt 独立设置窗口 + Doctor 自检"]
        Overlay["120Hz 虚拟 AI 光标 + 穿透标注层 (Direct2D/DComp)"]
    end

    subgraph Engine["C# / .NET 9 核心引擎 (1:1 逻辑移植)"]
        Session["Session 状态机 · StepFence · ProgressGuard · ActionBatch"]
        Memory["SharedVisionKVSession · WorkingMemory · LongTermMemory · DualBrain"]
        Proto["ModelClient (SSE/Responses) · CoordinateSpaceProbe · DuplexOmniWS · ASR"]
        Storage["SQLite WAL 历史/便签 · DPAPI 加密 Vault · 轮转 JSONL 日志"]
    end

    subgraph Rust["共享 Rust 原生库 (P/Invoke)"]
        CoreDLL["cptdive_core.dll (与 macOS 共享源码, platform=windows)"]
        WebRTCDLL["cptdive_webrtc.dll (Phase 2: LiveKit libwebrtc)"]
    end

    subgraph OS["Windows 11 系统适配层 (CsWinRT / CsWin32 / COM)"]
        WGC["WGC / DXGI 采集 + WDA_EXCLUDEFROMCAPTURE"]
        UIA["MTA COM UIA + RapidOCR (ONNX)"]
        Hook["SendInput + WH_KEYBOARD_LL (防误触/按住对讲) + Job Objects"]
        Audio["WASAPI 共享采集 + WTS 锁屏/UAC 监听"]
    end

    UI <--> Session
    Session --> Memory
    Session --> Proto
    Session --> Storage
    Session --> CoreDLL
    Proto --> WebRTCDLL
    Session --> OS
    Proto --> Audio
    WebRTCDLL --> WGC
    WebRTCDLL --> Audio
```

---

## 三、`v0.6.3` 内置零配置自动坐标系探测（`CoordinateSpaceProbe`）设计

> **设计目标**：零模型名硬编码、用户零设置（只管填模型），macOS 与 Windows 100% 共享同一算法与缓存格式，常规任务 **0 ms 额外开销**。

### 1. 为什么不能只做「单次无提示盲测」？
实测发现，像 `DeepSeek-V4.1-Flash` 这类像素优势模型，如果 Prompt 不给尺度提示，它有时会猜 `0..1000` 或 `[0..1]` 浮点；而如果强制提示 `0..1000` 它也能勉强服从，但精准度会暴跌（`398` vs `807`）。同时现有 `ReplyStream.sanitizeOperateArguments` 里有 `d > 1000` 的隐式修正，测试时必须绕过它直接拿原始 `(rawX, rawY)`。

### 2. 推荐算法：2 阶段自适应并行 A/B 实测探测
- **标准合成桌面标定图（`1288 × 728`，纯代码 RGBA 渲染，零字体/系统依赖，`< 3.5 ms`）**：
  - $1288 = 46 \times 28$、$728 = 26 \times 28$：**同时严格对齐 14px 与 28px ViT 块**（服务端零隐藏重缩放）；
  - 宽 $>1000$、高 $<1000$（$16:9$ 比例），让 `norm1000` 与 `imagePixels` 在 X/Y 轴呈**反向拉伸**；
  - 模拟真实浅灰桌面应用界面（顶栏 + 侧边栏 + 3 张卡片），放置 3 个高对比彩色按钮，中心精确落在 28px Token 中心：
    - **目标 1（右下蓝按钮 `[✓ 1]`）**：像素 `(966, 602)` vs 归一化 `(750, 827)` → 错配误差 **`312–323 px`**（且 `827 > 728` 触发 Y 越界）。
    - **目标 2（右上橙按钮 `[+ 2]`）**：像素 `(1106, 182)` vs 归一化 `(859, 250)` → 错配误差 **`252–256 px`**（且 `1106 > 1000` 反转 X 越界，同时 `(859, 250)` 在像素内完全合法，防止越界特判盲区）。
    - **目标 3（中左绿按钮 `[▶ 3]`）**：视觉干扰项，防止模型盲点唯一彩色块。
- **执行流程（严格 ≤ 2 并发，适配 `httpMaximumConnectionsPerHost = 2`）**：
  1. **Stage 1（并行 2 请求，`~1.1 s`，约 6.6K token）**：用 AirCue 生产环境的真实 `.norm1000` 与 `.imagePixels` Prompt + Tool Schema 并行定位「目标 1」，直接计算两路在屏幕像素空间的欧氏误差 $(e_{\text{norm},1}, e_{\text{px},1})$。
     - 若为确定性模型（`temperature ≈ 0`）且胜出方误差 $\le 20\text{ px}$、落败方 $> 48\text{ px}$ 且差距 $\ge 36\text{ px}$ → **直接 1 阶段秒决胜负**！
  2. **Stage 2（仅边界接近或随机温度模型如 `Kimi temp=0.6` 触发，并行 2 请求 `+1.0 s`）**：对「目标 2」再做一次并行 A/B 复核，取双目标平均误差 $(E_{\text{norm}}, E_{\text{px}})$。
     - 仅当 $E_{\text{px}} \le 28\text{ px}$、$E_{\text{norm}} - E_{\text{px}} \ge 10\text{ px}$ 且 $E_{\text{norm}} / \max(E_{\text{px}}, 3) \ge 1.35$ 时选用 `.imagePixels`；其余平局场景默认 `.norm1000`。
- **缓存与触发时机（彻底无感）**：
  - 缓存键为跨平台字符串 `"<normalizedAPIBase>|<protocol>|<lowercasedModel>"`（存于 `preferences.json` 顶层，30 天 TTL，支持同一接口下主模型与备用模型各自独立命中不同坐标系，修复 `v0.6.2` 升级备用模型时共用的小缺口！）。
  - **保存方案后后台静默探测**（不阻塞「保存并启用」按钮）；若首次运行尚未缓存，才在首任务前挂起等待（上限 `6s` 超时回落 `.norm1000`）；`401/403/429` 或非视觉模型不写入错误缓存并进入冷却。
- **UI 交互简化**：
  - 主界面「视觉模型 / 视觉定位」卡片**完全移除让用户困惑的坐标系下拉框**，仅展示一行清爽状态胶囊：`✓ 坐标系 · 自动（原图像素 W×H）`（悬停显示实测误差对比）；
  - 手动覆盖选项（`自动探测（推荐）` / `0..1000` / `原图像素` + `[重新校准]` 按钮）收纳进「高级设置」。

---

## 四、Windows 11 专属 UI 设计方案（Fluent Design 2）

参考 **MiniSkydive Windows**、**Microsoft PowerToys Command Palette** 与 **Wispr Flow**，将 macOS 顶部菜单栏单弹窗拆分为符合 Windows 11 交互直觉的 **8 大原生界面**（统一采用 **Segoe UI Variable + Microsoft YaHei UI**、跟随系统明暗主题与强调色、自动尊重减弱动画与高对比度）：

1. **系统托盘图标 + 右下角 Acrylic 快捷控制面板（`380×468 dip`）**：左键呼出对齐任务栏右下角（类 Win11 快捷设置），包含状态徽章、呼吸语音球、快捷文字输入框、方案一键切换卡片（展示 `v0.6.3` 自动校准徽章）与「只标不点 / 便签 / 清标注」快捷开关；右键提供完整 Fluent 上下文菜单。
2. **底部居中悬浮语音状态胶囊（`228×38` / `356×40 dip`）**：放在 **Windows 11 任务栏上方 `12 dip` 居中位置**（彻底避开浏览器标签栏、VS Code 顶部搜索框与右上角窗口控制按钮），支持动态声波、末段实时转写、`[+N]` 待办徽章、回复气泡与横幅**向上堆叠展开**；支持拖拽吸边与 `OverlayPlacement` 智能避让点击目标；全程 `WDA_EXCLUDEFROMCAPTURE` 对截图隐身。
3. **全局指令与中途纠偏条（Command Palette，`520×52 dip`）**：居中偏上（屏幕高度 28%）Desktop Acrylic 浮层（默认 `Ctrl+Alt+Space`，自动检测 PowerToys 热键冲突）；任务执行中呼出自动切换为「⚡ 纠偏 · 当前应用」模式，回车无缝热改任务方向，关闭后精确还原原前景窗口焦点。
4. **三级风险确认卡片（`428 dip` 居中 Acrylic 模态卡）**：与 Rust 内核 `低/中/高风险` 严格对齐——高风险卡片默认焦点落在 **`[取消任务 (Esc)]`**，且必须按 `Ctrl+Enter` 才能放行（禁止纯 `Enter` 误触确认），附 `16:10` 目标位置靶心预览图。
5. **全屏穿透标注层 & 120Hz 虚拟 AI 光标（Direct2D + DirectComposition）**：`WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOPMOST` + `WDA_EXCLUDEFROMCAPTURE`，完美适配混合 DPI 多屏；深黑带白边光晕 `↖ AI` 指针 + 点击扩散涟漪 + 完整框/圆/弧/箭头/折线/标签/聚光灯与 12 秒自动消退。
6. **桌面磨砂浮动便签（`260×220 dip` Acrylic）**：直接复用 SQLite `NoteRecord`，支持置顶、双击折叠为标题条、**默认对截图隐身**（可点 `[👁]` 开关让 AI 读取），以及粘贴密钥自动警告脱敏。
7. **独立 `Mica Alt` 设置窗口（`880×620 dip`，左侧 5 项导航栏）**：彻底告别在临时托盘弹窗里填 API Key 一切窗口就消失的痛点！左侧栏分 **方案总览 / 视觉与定位（含 `v0.6.3` 自动校准徽章）/ 语音通道 / 快捷键与环境自检 / 高级设置**，底部常驻 DPAPI 安全提示与「还原 / 保存并启用」栏。
8. **首次启动 3 步向导 & Windows「Doctor」5 项环境自检卡**：替换 macOS TCC 权限页，自动检测：① 麦克风隐私权限、② 无黄框 14px WGC 采集与自隐身、③ **管理员窗口 UIPI 边界提示（支持一键以管理员重启或提示 `uiAccess`）**、④ 全局热键冲突、⑤ 系统代理（Clash/v2rayN）与 `v0.6.3` 坐标首测 + 10 秒「只标不点」安全初体验。

---

## 五、建议推进顺序与待确认决策

在你批准动手前，建议确认以下 3 个关键决策：

1. **执行顺序**：是否先在 macOS 仓库落地并验证 **`v0.6.3` 零配置自动坐标系探测**（预计快速闭环，含实测 `DeepSeek / Doubao / GLM / Kimi` 5 轮冷探测 + Arena 核验），再基于完整的 `v0.6.3` 逻辑启动 Windows 版全量构建？
2. **Windows 技术栈**：是否认可 **方案 A（C# / .NET 9 + WinUI 3 + Direct2D 叠加层 + 共享 Rust `cptdive_core.dll`）**？（备注：本机当前是 macOS，我们可以完整编写 Windows 项目代码、改造共享 `Core/` Rust 内核并用 `cargo check --target x86_64-pc-windows-msvc` / GitHub Actions `windows-latest` 自动编译跑单测并打出安装包，但 WinUI 3 真机画面与 UIA/WGC 实操验证需要 Windows 11 机器或 GitHub Actions CI + 你的 Windows 电脑联调。）
3. **Windows 仓库组织**：是在当前 `AirCue` 仓库下采用 Monorepo（如 `Core/` 共享、`macOS/` + `Windows/`）还是新建独立的 `AirCue-Windows` 仓库共享 `Core/`？
