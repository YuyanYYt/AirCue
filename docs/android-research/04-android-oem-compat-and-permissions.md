# Android 11–16 与国内主流 OEM 兼容性、权限限制、输入方案及敏感应用拦截调研

> **调研员**：`research-android-compat`（调研组 #4）  
> **目标分支**：`feat/android-aircue`  
> **工程基线对照**：`compileSdk = 35`、`targetSdk = 35`、AGP `8.7.3`、Gradle `8.9`、`OpenJDK 21`（见委员会 `#3`/`#17`；未来升级 `targetSdk 36` 时须同步升级 AGP 至 `8.9.0-rc01+`）  
> **核实说明**：本文所有 API 常量、错误码、行为变更、包名与 OEM Intent 组件名均经 `search_web` 对照 Android 官方文档、`dontkillmyapp.com`、应用商店/APKMirror/Uptodown/官方站点及社区公开源码核实；严禁编造未经验证的内部组件或承诺“永久保活”。文中仅讨论**合规、用户可见、系统允许**的工程方案，禁止任何 Root/LSPosed/Shizuku 绕过或流氓保活技巧。

---

## 目录

1. [Android 11–16（API 30–36）硬性变更梳理](#1-android-1116api-3036硬性变更梳理)
2. [国内主流 OEM 兼容性与保活坑](#2-国内主流-oem-兼容性与保活坑)
3. [无障碍节点缺失与合规中文文本输入方案对比](#3-无障碍节点缺失与合规中文文本输入方案对比)
4. [敏感 App / 银行 / 支付 / 密码管理器 / 2FA 包名识别清单](#4-敏感-app--银行--支付--密码管理器--2fa-包名识别清单)
5. [UI 权限引导向导：分步文案、状态检测与跳转 Intent 表](#5-ui-权限引导向导分步文案与跳转-intent-表)
6. [面向 8-AI 委员会的直接落地建议](#6-面向-8-ai-委员会的直接落地建议)
7. [核实来源索引](#7-核实来源索引)

---

## 1. Android 11–16（API 30–36）硬性变更梳理

### 1.1 总览矩阵

| Android 版本 | API | 对 AirCue Android 最关键的硬性变更 | 工程影响等级 | 关键应对 |
| :--- | :---: | :--- | :---: | :--- |
| **Android 11** | 30 | `AccessibilityService.takeScreenshot()`（限频 ~333ms / `HardwareBuffer` / `FLAG_SECURE` 错误码）、包可见性 `<queries>` | **高** | 节流 ≥350–400ms、用完即 `close()`、识别错误码 6；清单声明最小 `<queries>` |
| **Android 12** | 31 | 剪贴板读取系统 Toast、后台启动前台服务受限（`ForegroundServiceStartNotAllowedException`）、麦克风隐私绿点 | **高** | 避免无必要读剪贴板；仅前台/豁免场景启动 FGS；UI 明示麦克风常开状态 |
| **Android 12L** | 32 | 大屏/折叠屏多窗口布局与尺寸变更（过渡版本） | 中 | 所有坐标与浮窗基于当前 `WindowMetrics` 动态计算，禁止写死竖屏宽高 |
| **Android 13** | 33 | 侧载 APK「受限制的设置（Restricted Settings）」锁定无障碍、`POST_NOTIFICATIONS` 运行时权限、剪贴板视觉预览与 `EXTRA_IS_SENSITIVE`、`AccessibilityService.getInputMethod()` | **极高** | 侧载引导解锁流；先申通知权限再启 FGS；复制临时文本标敏感；可选 API 33 IME 通道 |
| **Android 14** | 34 | 强制 `foregroundServiceType`（`mediaProjection` / `microphone`）、`MediaProjection` Token 单次授权 + 必先 `registerCallback()`、单应用/全屏捕获对话框、`takeScreenshotOfWindow()` | **极高** | 状态机如实建模「单次授权」；支持 `onCapturedContentResize/VisibilityChanged`；API 34+ 优先 `takeScreenshotOfWindow` 避开自有浮窗 |
| **Android 15** | 35 | `MediaProjection` 顶部状态栏芯片（点击即停）与锁屏自动终止、强制 Edge-to-Edge、FGS 超时（`dataSync`/`mediaProcessing` 6h/24h）及 `BOOT_COMPLETED` / `SYSTEM_ALERT_WINDOW` 启动收紧、敏感通知 OTP 脱敏 | **极高** | 监听 `onStop()` 优雅收尾；Compose 全量 `WindowInsets`；严禁从 `BOOT_COMPLETED` 启 FGS；不滥用 `dataSync` |
| **Android 16** | 36 | 移除 `windowOptOutEdgeToEdgeEnforcement`、预测性返回默认启用（`onBackPressed()` / `KEYCODE_BACK` 失效）、`MediaProjection` 分区边界尺寸要求、FGS 发起后台 Job 受配额限制、OTP 脱敏/投屏隐藏强化、本地网络保护预演、高级保护模式（AAPM）、Intent 重定向默认加固 | **高（升级前瞻）** | 现阶段 `targetSdk 35` 已按无 opt-out、用 `BackHandler`/`OnBackPressedDispatcher` 编写；检测 AAPM 提醒侧载受限 |

---

### 1.2 Android 11（API 30）详析

#### (1) `AccessibilityService.takeScreenshot()` 能力与错误码
无需 `MediaProjection` 弹窗即可截屏，直接返回包含 `HardwareBuffer` 与 `ColorSpace` 的 `ScreenshotResult`，但存在严格限频与隐私约束：

- **频率限制**：AOSP 内部最小间隔常量 `ACCESSIBILITY_TAKE_SCREENSHOT_REQUEST_INTERVAL_TIMES_MS` 为 **333 ms**；调用过快会回调 `ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT`。工程上必须节流到 **≥ 350–400 ms**（即 ≤ ~2.5 FPS），高频视觉追踪仍须依赖 `MediaProjection`。
- **内存泄漏风险**：成功回调后必须显式转换（如 `Bitmap.wrapHardwareBuffer()` 后 copy 到软件位图或缩放编码）并**在 `finally` 中调用 `hardwareBuffer.close()`**，避免图形缓冲区耗尽/OOM。
- **配置前置**：`res/xml/accessibility_service_config.xml` 必须声明 `android:canTakeScreenshot="true"`（低版本自动忽略）。

| 错误常量 | 值 | 含义 | AirCue 工程处理 |
| :--- | :---: | :--- | :--- |
| `ERROR_TAKE_SCREENSHOT_INTERNAL_ERROR` | `1` | 系统内部错误 | 记录诊断计数，退避一次后降级纯节点树或提示用户 |
| `ERROR_TAKE_SCREENSHOT_NO_ACCESSIBILITY_ACCESS` | `2` | 服务未授权或已失活 | 立即暂停会话，切至 `PERMISSION_MISSING` 引导态 |
| **`ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT`** | **`3`** | **请求间隔过短（< 333ms）** | 按单调时钟节流，复用上一帧或等待剩余窗口，严禁死循环重试 |
| `ERROR_TAKE_SCREENSHOT_INVALID_DISPLAY` | `4` | `displayId` 无效 | 刷新默认/当前交互窗口所属 `displayId` |
| `ERROR_TAKE_SCREENSHOT_INVALID_WINDOW` | `5` | 目标窗口 ID 无效（API 34 `takeScreenshotOfWindow`） | 回退至当前活跃窗口 ID 或整屏 `takeScreenshot` |
| **`ERROR_TAKE_SCREENSHOT_SECURE_WINDOW`** | **`6`** | **窗口含 `FLAG_SECURE`（隐私保护）** | **立即触发隐私保护逻辑：不重试、不截图、不上传模型，暂停或硬拦截时间轴并清空待发图像缓存** |

#### (2) 包可见性过滤（Package Visibility `<queries>`）
`targetSdk >= 30` 后默认屏蔽第三方已安装应用列表。若 AirCue 需要支持「打开 XX 应用」L0 本地指令（`queryIntentActivities()` / `getApplicationLabel()`），必须在 `AndroidManifest.xml` 中声明：

```xml
<queries>
    <intent>
        <action android:name="android.intent.action.MAIN" />
        <category android:name="android.intent.category.LAUNCHER" />
    </intent>
</queries>
```

> **合规与重要区分**：
> - 上述 `<queries>` 遵循最小权限原则，优于申请高危的 `QUERY_ALL_PACKAGES`；但若未来上架 Google Play，仍须在 Play Console 证明「可启动应用查询」属于无障碍/辅助操控核心功能。
> - **敏感包名拦截无需 `QUERY_ALL_PACKAGES`**：`AccessibilityEvent.packageName` / `AccessibilityWindowInfo.root?.packageName` 由系统无障碍事件直接下发，不依赖 `<queries>` 枚举已安装列表。

---

### 1.3 Android 12（API 31）详析

1. **剪贴板读取系统 Toast 提示**：
   - 后台或非当前输入法/非焦点应用首次调用 `ClipboardManager.getPrimaryClip()` 读取其他应用写入的数据时，系统会在底部弹出 Toast：`「<应用名> 从你的剪贴板粘贴了内容」`。
   - **设计约束**：AirCue **严禁在后台轮询读取剪贴板**；仅在用户明确授权走「受控粘贴兜底输入」且目标框即将接收文本时读取/备份旧剪贴板（详见第 3.2 节）。
2. **后台启动前台服务（FGS）限制**：
   - `targetSdk >= 31` 的应用处于后台时，除少数豁免场景外直接调用 `startForegroundService()` 会抛出 `ForegroundServiceStartNotAllowedException`。
   - **设计约束**：启动录音/录屏 FGS 必须发生在 `MainActivity` 可见、通知点击 PendingIntent 或满足系统明确豁免的交互路径中；并捕获该异常向用户展示可操作恢复提示。
3. **麦克风隐私指示点与全局开关**：
   - 调用 `AudioRecord` 时状态栏持续显示系统绿色麦克风隐私指示点；用户可在快捷设置全局关闭麦克风权限（系统送出静音全零帧）。
   - **设计约束**：UI 应诚实显示录音状态与音量电平；若连续检测到纯零/异常低幅且非主动静音，提示检查系统麦克风隐私开关。

---

### 1.4 Android 13（API 33）详析

1. **侧载 APK「受限制的设置（Restricted Settings）」**：
   - 通过浏览器、文件管理器、IM 等非信任会话式安装器（non-session-based / 非 Google Play）侧载的 APK，开启无障碍服务（及通知监听权限）时开关呈**灰色不可点**，点击弹出：`「受限制的设置 — 出于安全考虑，此设置目前不可用」`。
   - **系统解锁前置条件（必须按顺序执行，无合规代码绕过 API）**：
     1. **先触发一次拦截**：前往「设置 → 无障碍 → 已下载应用 → AirCue」点击开关，弹出「受限制的设置」对话框后点确定（系统仅在被触发过一次后才显示解锁菜单）。
     2. **打开应用信息页**：前往「设置 → 应用 → AirCue」。
     3. **点右上角「⋮」→「允许受限制的设置」**，通过锁屏 PIN / 指纹 / 人脸确认。
     4. **返回无障碍页面**开启开关。
   - **注**：部分国内 OEM ROM 修改了应用信息页布局，可能导致右上角「⋮」缺失或位置变更（详见第 2 节）。
2. **`POST_NOTIFICATIONS` 运行时权限**：
   - `targetSdk >= 33` 须在 Manifest 声明 `<uses-permission android:name="android.permission.POST_NOTIFICATIONS" />` 并主动请求运行时授权。
   - **对 FGS 的影响**：前台服务常驻通知（尤其是急停操作按钮、录音/投屏提示）受通知权限影响；拒绝后通知被折叠/隐藏会导致用户难以看到状态及一键急停入口。**必须在权限向导靠前步骤引导开启。**
3. **剪贴板敏感标记与视觉预览框**：
   - Android 13 写入剪贴板时会在左下角弹出内容预览浮窗。若临时写入待粘贴文本（尤其是可能含个人信息的短句），应设置 `ClipDescription.EXTRA_IS_SENSITIVE = true`（API <33 使用字符串 `"android.content.extra.IS_SENSITIVE"`）以隐藏预览明文。
4. **`AccessibilityService.getInputMethod()`（API 33 新增）**：
   - 在 `accessibility_service_config.xml` 声明 `flagInputMethodEditor` 后，可通过 `onCreateInputMethod()` / `getInputMethod()` 获取 `InputConnection` 调用 `commitText()` / `setComposingText()`（详见第 3.2 节与 Play `isAccessibilityTool` 政策限制）。

---

### 1.5 Android 14（API 34）详析

1. **强制前台服务类型（`foregroundServiceType`）**：
   - `targetSdk >= 34` 必须在 Manifest `<service>` 上声明具体类型，并声明对应细分权限，否则 `startForeground()` 抛出 `MissingForegroundServiceTypeException` 或 `SecurityException`：
     - `FOREGROUND_SERVICE_MEDIA_PROJECTION`（`mediaProjection`）
     - `FOREGROUND_SERVICE_MICROPHONE`（`microphone`）
   - 组合示例：`android:foregroundServiceType="mediaProjection|microphone"`。**关键注意**：若同时声明 `mediaProjection`，启动 FGS 时必须在已获取有效 `MediaProjection` 授权 `Intent` 后执行（`mediaProjection` 类型启动校验严格），因此建议将「语音监听 FGS（`microphone`）」与「屏幕投影 FGS（`mediaProjection`）」解耦或按需动态传入 `ServiceInfo.FOREGROUND_SERVICE_TYPE_*` 位掩码（`ServiceCompat.startForeground`）。
2. **`MediaProjection` Token 单次授权限制**：
   - 严禁缓存并复用 `createScreenCaptureIntent()` 返回的 `resultData`，也严禁对同一 `MediaProjection` 实例多次调用 `createVirtualDisplay()`，否则抛出：
     `SecurityException: Don't re-use the resultData to retrieve the same projection instance...`
   - **产品结论**：每次新开启投屏/高精度采帧会话都必须重新弹出系统授权框；UI **绝对不得**将 `MediaProjection` 渲染成“永久已开启”的绿色勾选项。
3. **必先注册 `MediaProjection.Callback`**：
   - `targetSdk >= 34` 在调用 `createVirtualDisplay()` 前**必须**先调用 `registerCallback()`，否则抛出 `IllegalStateException`。
4. **单应用 / 全屏共享对话框与新回调**：
   - 系统授权框默认让用户选择「共享单个应用」或「共享整个屏幕」。单应用共享会排除状态栏、导航栏与通知。
   - 必须实现：
     - `onCapturedContentResize(width, height)`：响应旋转、分屏、窗口缩放，动态 `virtualDisplay.resize()` 并更新 `ScreenGeometry`；
     - `onCapturedContentVisibilityChanged(isVisible)`：当用户切离所选单个应用导致 `isVisible == false` 时暂停分析并提示「当前共享应用已离开前台」。
5. **`AccessibilityService.takeScreenshotOfWindow(windowId, executor, callback)`（API 34 新增）**：
   - 支持按 `windowId` 精确截取下层应用窗口，**天然排除自身悬浮标注层与状态条遮挡**（无需再靠“瞬时隐藏浮窗→等待一帧→截屏→恢复”产生闪烁）。遇到 `FLAG_SECURE` 同样回调 `ERROR_TAKE_SCREENSHOT_SECURE_WINDOW (6)`；低版本 API 30–33 或异常时回退 `takeScreenshot()` + 瞬时隐藏浮窗策略。
6. **Google Play 无障碍政策（前瞻）**：
   - Google Play 仅允许真正服务于残障辅助/合规辅助工具的应用声明 `isAccessibilityTool="true"` 并使用广泛无障碍与 `FLAG_INPUT_METHOD_EDITOR`。若面向国内 APK 侧载发布，仍应按最小权限与显式隐私披露设计，保持随时可审计。

---

### 1.6 Android 15（API 35）详析

1. **`MediaProjection` 状态栏芯片与锁屏自动终止**：
   - 系统（尤其 Android 15 QPR1+）会在状态栏展示显著的投屏/录屏芯片（chip），用户**点击即可瞬间终止共享**；
   - **锁屏（安全 Keyguard：PIN/密码/指纹等）会主动终止 `MediaProjection`** 并回调 `onStop()`。
   - **设计要求**：`onStop()` 回调中必须原子清理 `VirtualDisplay`、`ImageReader`、`Surface`、`MediaProjection` 引用，同步回退会话状态并通知 UI「屏幕共享已停止」。
2. **强制 Edge-to-Edge（边缘到边缘）**：
   - `targetSdk >= 35` 默认全屏延伸至状态栏与导航栏下方。Compose 页面必须使用 `enableEdgeToEdge()` 并严格应用 `WindowInsets.safeDrawing` / `ime` / `displayCutout` padding，避免急停按钮、输入框被手势条或挖孔遮挡。
   - 临时豁免属性 `windowOptOutEdgeToEdgeEnforcement` 仅作过渡，在 Android 16 已被完全废弃禁用（见 1.7）。
3. **前台服务超时与启动限制**：
   - **`dataSync` 与 `mediaProcessing` 超时**：24 小时内累计运行上限 **6 小时**；超时触发 `Service.onTimeout(int startId, int fgsType)`，须在数秒内调用 `stopSelf()`，否则触发系统强杀/ANR 异常。**AirCue 严禁将长驻语音/投屏挂在 `dataSync` 上**；仅应使用 `microphone` / `mediaProjection` 并正确实现 `onTimeout()` 兜底（防止未来版本扩展超时类型）。
   - **`BOOT_COMPLETED` 启动限制**：严禁在开机广播接收器中直接启动 `dataSync`、`camera`、`mediaPlayback`、`phoneCall`、`mediaProjection`、`microphone` 类型 FGS（直接抛 `ForegroundServiceStartNotAllowedException`）。AirCue 应仅在用户打开 App 或显式点击通知/磁贴后启动会话。
   - **`SYSTEM_ALERT_WINDOW` 豁免收紧**：仅持有悬浮窗权限**不再**足以从后台启动 FGS，**必须**当前已实际展示可见的 `TYPE_APPLICATION_OVERLAY` 等悬浮窗时才满足条件。
4. **敏感通知（Sensitive Notifications）与投屏通知隐藏**：
   - 锁屏上标记敏感的通知内容被隐藏；
   - 非受信任 `NotificationListenerService` 无法读取含一次性密码（OTP）的通知原文；
   - **屏幕共享期间系统自动隐藏/脱敏通知内容**（避免 OTP/隐私短信通过 `MediaProjection` 泄露给云端 VLM）。

---

### 1.7 Android 16（API 36）详析与 `targetSdk 36` 升级前瞻

虽然当前工程锁定 `compileSdk 35` / `targetSdk 35`（复用本机 AGP `8.7.3`），但代码在运行于 Android 16 真机或后续升级 `targetSdk 36`（须 AGP `8.9.0-rc01+`）时需提前规避以下变更：

1. **Edge-to-Edge 完全强制**：`targetSdk 36` 下 `windowOptOutEdgeToEdgeEnforcement` 被彻底忽略/移除；必须从第一天就完全按 `WindowInsets` 排版。
2. **预测性返回（Predictive Back）默认启用（破坏性变更）**：`targetSdk 36` 运行在 Android 16+ 上时，`onBackPressed()` 与 `KeyEvent.KEYCODE_BACK` **不再被调用或派发**。所有返回拦截（如退出标注模式/收起配置弹窗）必须使用 AndroidX `OnBackPressedDispatcher`、Compose `BackHandler` 或 `OnBackInvokedCallback`。
3. **`MediaProjection` 分区与可变尺寸边界**：可调整大小（resizable）应用中投影边界须严格匹配当前显示分区（display partition）与 `Activity` 上下文边界，不得假设物理全屏分辨率。
4. **后台 Job 配额收紧**：从 FGS 内直接调度的 `JobScheduler` 任务同样计入应用待机分组（Standby Bucket）运行时配额。
5. **无障碍变更**：废弃会打断用户的过度 `announceForAccessibility` 播报方式；新增强化 UI 语义一致性 API。
6. **安全与隐私加固**：
   - **OTP 脱敏与投屏隐藏**进一步固化；
   - **本地网络保护（Local Network Protection）**：Android 16 提供 `RESTRICT_LOCAL_NETWORK` 兼容测试开关，后续大版本将强制权限化（若 AirCue 连接局域网自建 Ollama / vLLM / llama.cpp 服务 `http://192.168.x.x`，须提前关注局域网连接测试与用户引导）；
   - **高级保护模式（Advanced Protection Mode, AAPM）**：用户开启后系统将**永久拦截侧载 APK 安装**、限制 USB 数据、禁用不安全 2G/WEP；可通过 `AdvancedProtectionManager`（需 `QUERY_ADVANCED_PROTECTION_MODE`）查询状态并在 UI 给出诚实说明；
   - **Intent 重定向默认加固**与 **`MediaStore.getVersion()` 按应用隔离**。

---

## 2. 国内主流 OEM 兼容性与保活坑

> **合规红线**：本节仅总结系统真实限制与**官方/用户可见的白名单引导策略**。严禁使用 1 像素透明 Activity、后台无声音乐保活、双进程互拉、伪造系统通知等违规黑灰产保活手段。

### 2.1 五大主流厂商对比总表

| 厂商 / 系统 | Android 基座 | 无障碍自动关闭原因 | 后台杀进程机制 | 额外悬浮窗 / 弹窗权限 | 截屏保护 / 隐私差异 | 侧载与无障碍启用摩擦 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **小米 MIUI / HyperOS** | Android 11–15/16 | 省电策略/内存清理杀死进程后系统自动解绑无障碍；偶发重启后开关复位 | 极激进（神隐模式/安全中心定时清理，需自启动+无限制+多任务锁） | **「显示悬浮窗」** 与 **「后台弹出界面」**（AppOp `OP_BACKGROUND_START_ACTIVITY` / 拒绝常伴错误码 **`10021`**）相互独立！ | 安全键盘自动防截屏；支付保护监测浮窗/风险；最近任务卡片默认模糊隐私页；`FLAG_SECURE` 黑屏 | **高**：开启无障碍强制 **10 秒风险倒计时**；部分 HyperOS 版本应用信息页缺少右上角「⋮」显示「允许受限制的设置」，需查子菜单/底部提示 |
| **华为 HarmonyOS 4.x / EMUI** | Android 10–12（AOSP 混合） | 手机管家自动管理杀死进程导致服务失效 | 极激进（`App launch` 自动管理，须关闭自动管理并手开三个子开关：自启动/关联启动/后台活动） | 独立「悬浮窗」开关（部分机型另在应用权限管理内）；后台弹页同样可能被拦截 | 安全键盘/支付保护中心检测异常环境与浮窗；`FLAG_SECURE` 严格黑屏 | **高**：需关注「纯净模式/应用安全管控」拦截侧载 APK；部分安全管理页 Intent 需签名权限 `com.huawei.permission.external_app_settings.USE_COMPONENT`，三方跳转抛 `SecurityException` |
| **华为 HarmonyOS NEXT（5.0+）** | **纯血鸿蒙（无 AOSP！）** | **完全不支持 Android APK 与 `AccessibilityService`** | N/A（仅支持 HAP / ArkTS `ohos.accessibility` `AccessibilityExtensionAbility`） | N/A | N/A | **不可运行**：侧载容器/模拟器（如第三方虚拟环境）无法稳定绑定宿主机无障碍服务。**必须在文档与下载页明确标注不支持 HarmonyOS NEXT 5.0+** |
| **OPPO ColorOS / 一加 OxygenOS / Realme UI** | Android 11–16 | 后台冻结（Athena / `com.oplus.battery`）杀进程导致无障碍停用或息屏撤权 | 激进（须「允许后台活动」+「允许自启动」+ 关闭「睡眠待机优化」+ 多任务锁） | 安全中心独立「悬浮窗」权限（部分国内版涉及「后台弹出界面」管控） | 支付保护（安全键盘/风险环境提醒）、`FLAG_SECURE` 黑屏、应用锁隐藏近期缩略图 | **高**：启用无障碍有风险倒计时；部分 **ColorOS/OxygenOS 15** 反馈标准「⋮ → 允许受限制的设置」菜单缺失或受安装来源影响 |
| **vivo / iQOO OriginOS / Funtouch OS** | Android 11–16 | i管家/电源管理杀进程导致无障碍停用 | 极激进（须在电池页设为「允许后台高耗电」+ i管家开启「自启动」+ 多任务锁） | 独立「悬浮窗」与「后台弹出界面」权限（`com.vivo.permissionmanager` / `com.iqoo.secure`） | 财务安全模块/安全键盘自动接管密码框；`FLAG_SECURE` 黑屏且常伴无法截屏 Toast | **中-高**：风险提示与倒计时；侧载解锁依赖「允许未知应用安装」+ 系统标准触发解锁流，隐藏组件随版本频繁变动 |
| **三星 One UI** | Android 11–16 | 相对接近原生，但「将未使用的应用置于休眠」和「深度休眠」会静默冻结服务 | 中等（`com.samsung.android.lool` 设备维护；须电池选「无限制」+ 加入「从不休眠应用」） | 遵循原生 `SYSTEM_ALERT_WINDOW`，相对少额外隐藏弹窗开关 | **Knox / 安全文件夹（Secure Folder）** 严格隔离；Samsung Pay/Pass 触发 `FLAG_SECURE` 黑屏 | **低-中**：标准 Android 13+ 「⋮ → 允许受限制的设置」路径最规范；需留意 Google Play Protect 扫描提醒 |
| *补充：荣耀 MagicOS* | Android 12–16 | 同 EMUI 血统，手机管家管控导致杀进程 | 激进（需应用启动管理手动放行 + 无电池优化 + 锁卡片） | 独立悬浮窗开关，建议同路径提示 | 隐私保护/安全键盘、`FLAG_SECURE` 黑屏 | 中-高：类似华为/国产 ROM 风险倒计时 |

### 2.2 特别踩坑提示

1. **「后台弹出界面」导致 `MainActivity` 透明确认窗拉不起（小米/vivo/部分 ColorOS）**：
   - 当 `AirCueAccessibilityService` 或 `AirCueForegroundService` 在后台收到高风险动作（需弹出 `SafetyConfirmSheet`）而尝试 `startActivity()` 时，若未授予「后台弹出界面」，在 MIUI/HyperOS 上会被静默拦截（错误码 `10021` / `OP_BACKGROUND_START_ACTIVITY`）。
   - **工程双保险**：
     - 权限向导专门提示开启「后台弹出界面」；
     - 后台无法弹 Activity 时，**同步降级为高优先级 Heads-up 通知（`PendingIntent` 点击确认）+ 已展示悬浮条内的内联确认按钮**（悬浮条处于 `TYPE_APPLICATION_OVERLAY` 可直接响应点击，不依赖后台启动 Activity！）。
2. **安全键盘接管与 `FLAG_SECURE` 的双重黑屏**：
   - 国内银行、支付宝、微信支付输入密码时，往往叠加「系统安全键盘 + 窗口 `FLAG_SECURE`」。截屏会返回错误码 `6`（`takeScreenshot`）或全黑帧（`MediaProjection`）。
   - **严禁误判为“卡死/空白页面”而循环重试或让模型盲点**！检测到 `ERROR_TAKE_SCREENSHOT_SECURE_WINDOW` 或连续黑帧特征（均值极低且方差近 0）叠加敏感包名/`isPassword` 时，必须立即切入隐私暂停/硬拦截态。
3. **无障碍服务“看似已开实则假死（Zombie Binding）”**：
   - 部分 OEM 杀进程或热更新 APK 后，系统设置中开关仍显示打开，但 `onServiceConnected()` 未重连或 `rootInActiveWindow` 持续返回 `null`。
   - **工程提示**：健康检测不能只读 `Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES`，必须叠加**进程内活体心跳标志**（`AirCueAccessibilityService.isConnectedFlow`）。若设置显示已开但服务未连接，向导文案明确提示「请先关闭再重新开启一次无障碍开关（或重启手机）」。
4. **HarmonyOS NEXT 检测与提示**：
   - 无法通过简单 `Build.MANUFACTURER == "HUAWEI"` 区分 HarmonyOS 4.x 与 HarmonyOS NEXT 5.0+（且 NEXT 本身不能原生跑 APK）。在官网/发布说明/README 中明确声明「仅支持基于 Android 的 HarmonyOS 4.x/EMUI，**不支持 HarmonyOS NEXT 5.0+**」。
5. **不依赖“检测自启动开关是否真的开启”**：
   - 国内厂商几乎不公开合法查询「自启动 / 后台高耗电 / 后台弹出界面」精确状态的公共 API（`AppOpsManager` 反射私有值在 Android 14+ 极易失效且不合规）。UI 向导对这些 OEM 项应诚实标注为**「请手动确认」**而非伪造绿色已授权勾。

---

## 3. 无障碍节点缺失与合规中文文本输入方案对比

### 3.1 UI 渲染栈无障碍节点覆盖度对比

| UI 技术栈 | `AccessibilityNodeInfo` 完整度 | 常见节点缺失/异常坑 | 推荐感知策略 |
| :--- | :---: | :--- | :--- |
| **原生 Android View**（XML / `EditText` / `RecyclerView`） | **高** | `ImageView` / 自定义 `View` 缺 `contentDescription`；`RecyclerView` 仅渲染可见子项（离屏不可见）；`includeNotImportantViews` 会导致树暴增拖慢遍历 | **节点树为主 + 截图辅助**；限制树深度/节点数上限与遍历超时，避免 ANR |
| **Jetpack Compose**（`AndroidComposeView`） | **中高** | 整个页面挂载在单个 `AndroidComposeView` Canvas 下，依赖 Semantics Tree；默认 **`testTag` 不会暴露为 `viewIdResourceName`**，除非应用开发者显式设 `semantics { testTagsAsResourceId = true }`；未加 `contentDescription` 的图标按钮仅剩坐标框 | **节点文本/角色 + 视觉融合**；不要强依赖 `viewIdResourceName` 定位第三方 Compose App |
| **系统 `WebView`（Chromium 内核）** | **中** | 无障碍树常**懒加载**，首次进入页面可能只看到空容器 `WebView`；复杂 SPA/Shadow DOM 节点层级极深且不稳定；`iframe` 跨域节点偶发丢坐标 | 节点树为空/仅 1 个 `WebView` 容器时触发**短延迟重读或自动切换视觉定位**；动作派发优先 `dispatchGesture` |
| **第三方 WebView 内核（腾讯 X5 / TBS、UC、小程序 WebView）** | **低–中** | 腾讯 X5 等私有内核与 Android `AccessibilityNodeInfo` 对接常不同步，尤其在 Virtual Display 嵌入模式下出现**节点缺失、`ACTION_SET_TEXT` 失效、坐标偏移**；Hybrid Composition 相对好于 Virtual Display | **视觉兜底必须开启**；检测到容器包名含小程序/X5 且子节点 sparse 时直接以 VLM 坐标 + `dispatchGesture` 为主 |
| **Flutter（Skia / Impeller Canvas）** | **低–中** | 仅当系统存在活跃无障碍服务时才**懒初始化 Semantics Tree**；未包 `Semantics` 的 `CustomPainter` / 手势区无节点；PlatformView 内嵌地图/WebView 与主树脱节 | 若节点数极少或大面积无语义覆盖，**自动降级纯视觉 + 手势点击** |
| **游戏 / Unity / Unreal / 直播弹幕 / 纯 Canvas 绘屏**（`SurfaceView` / `TextureView`） | **极低（≈0）** | 无障碍树通常仅返回根窗口或悬浮控件，画布内部按钮/摇杆/文本**零节点** | **必须纯视觉兜底**（`MediaProjection` 采帧 → VLM 定位 → `dispatchGesture`）；且注意游戏高频重绘需自适应限帧防烧 Token |

> **工程建议（节点稀疏判定阈值参考）**：若前景非系统桌面窗口满足「可点击节点数 ≤ 1 且总节点数 < 5」或「窗口面积 > 60% 被单一无子节点 `View`/`WebView`/`SurfaceView` 占据」，即标记 `nodeTreeSparse = true`，自动提升视觉采帧与 VLM Grounding 权重。

---

### 3.2 合规中文文本输入方案对比

| 方案 | API / 机制 | 中文/Emoji 稳定性 | 副作用与系统限制 | Google Play / 隐私风险 | 适用场景 |
| :--- | :--- | :---: | :--- | :---: | :--- |
| **① `ACTION_SET_TEXT`** | `node.performAction(ACTION_SET_TEXT, Bundle(ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE))` | 原生 `EditText` 高；部分 WebView/X5/React Native/Compose 自定义框**不生效或仅替换不触发搜索/onChange** | **无剪贴板污染、无 Toast 提示**；但直接覆盖全文而非增量输入，无法保留光标选区；部分输入框须先 `ACTION_FOCUS`/点击获焦 | **最低（完全合规）** | **首选方案**。执行后必须**回读节点文本校验**（注意部分搜索框存在占位符假阳性，移植 macOS `AddressBarGuard` 思路核验） |
| **② `ACTION_PASTE`（受控剪贴板粘贴）** | `ClipboardManager.setPrimaryClip()`（标 `EXTRA_IS_SENSITIVE=true`）→ `node.performAction(ACTION_PASTE)` → 延时还原旧剪贴板 | **高**（几乎所有能弹出粘贴菜单的 App/WebView/Flutter/QQ/微信都兼容中文与 Emoji） | 1. **API 31+ 读取旧剪贴板触发系统 Toast**（`从你的剪贴板粘贴了内容`）；<br>2. **API 33+ 写入弹出预览框**（须设 `EXTRA_IS_SENSITIVE`）；<br>3. 延时还原太短（<200ms）易粘贴成旧内容，太长易覆盖用户刚复制的新内容（可用序列号/哈希比对防误还原）；<br>4. **异步/跨 App 竞态风险** | **中（须显式授权 + 严禁静默读取）** | **二级兜底**。仅当 `ACTION_SET_TEXT` 返回 `false` 或回读未生效、**非密码/敏感框**、且用户显式打开「允许受控粘贴输入」开关时启用；**还原失败绝不长期留存用户剪贴板在日志中** |
| **③ 无障碍 IME（API 33+ `InputMethod`）** | `AccessibilityService` 声明 `flagInputMethodEditor` → `getInputMethod().currentInputConnection.commitText()` / `setComposingText()` | **极高**（走标准 `InputConnection`，原生支持中文、`beginBatchEdit`、选区替换、提交动作） | 1. **仅 API 33+ 可用**；<br>2. 目标输入框必须已获焦且 `InputConnection` 非空；<br>3. 部分银行/密码框使用私有安全键盘会拒绝外部 `InputConnection` | **中高（Play 审查极严）**：`FLAG_INPUT_METHOD_EDITOR` 赋予类软键盘读写权限，Play 仅对合规 `isAccessibilityTool="true"` 放行 | **可选高级通道（API 33+ 侧载版开关）**。不作默认强制要求；开启前弹出清晰隐私说明 |
| **④ 独立合规 `InputMethodService`（辅助输入法）** | 用户在系统「语言与输入法」手动启用并切换至 AirCue 辅助键盘（如广播/本地 IPC 接收待上屏文本后 `commitText`） | **极高**（对 X5/Flutter/游戏输入框兼容性最佳，零剪贴板污染，支持 `IME_ACTION_SEARCH/SEND`） | 1. 用户每次或按需切输入法**交互摩擦大**；<br>2. 若作为长期默认键盘，AirCue 需提供基本打字界面或提供一键切回系统键盘按钮（`InputMethodManager.showInputMethodPicker()`） | **中（须完全用户主动启用、绝不强切默认输入法）** | **专业可选兜底**（Phase 2/进阶开关），适合重度在 X5/Flutter/游戏内中文输入的侧载用户 |

> **严禁的非合规方案**：禁止使用 ADB `input text`（原生且不支持中文、强依赖 PC 调试）、Root/Xposed 注入、无授权常驻劫持系统剪贴板、或诱导用户跳过安全键盘。

### 3.3 AirCue Android 推荐「三级合规中文输入阶梯」

```text
目标输入非空且已通过 SafetyKernel（非 isPassword / 非敏感包 / 非 FLAG_SECURE）
  ├─ [Level 1] 原生节点 ACTION_SET_TEXT（先尝试 focus/click 确保获焦）
  │    └─ 120ms 后回读节点 text（严格比对非占位符）→ 成功则结束（零 Toast、零剪贴板接触）
  ├─ [Level 2]（仅 API 33+ 且用户已启用 flagInputMethodEditor）
  │    └─ AccessibilityService.getInputMethod().currentInputConnection?.commitText(text, 1)
  │         └─ 回读核验 → 成功则结束
  ├─ [Level 3]（仅当用户已在设置显式勾选「允许受控粘贴输入」）
  │    └─ 可选备份当前剪贴板（记录变更时间与 hash；API 31+ UI 事先告知会触发系统粘贴 Toast）
  │         → 写入 ClipData（API 33+ 标记 EXTRA_IS_SENSITIVE=true）
  │         → ACTION_PASTE（失败则长按菜单视觉兜底需谨慎）
  │         → 延迟 300–500ms（期间监听 primaryClip 未被用户新复制篡改）后还原并清空临时对象
  └─ [Fail] 全失败 → 绝不盲敲/盲按回车发送，播报并提示「该输入框受保护或不支持自动填词，请手动输入」
```

---

## 4. 敏感 App / 银行 / 支付 / 密码管理器 / 2FA 包名识别清单

### 4.1 重要架构原则：信号优先，包名纵深防御

1. **包名清单不是唯一防线**！双开/应用分身/工作空间、小众城商行、浏览器内网银页面、超级 App 内嵌小程序（如微信内运行在 `com.tencent.mm` 的支付页）都可能逃逸单一包名表。
2. **第一道硬信号（零误漏，即时触发）**：
   - 节点/聚焦控件 `isPassword == true` 或 `EditorInfo.inputType` 属于密码变体；
   - `takeScreenshot()` / `takeScreenshotOfWindow()` 返回 `ERROR_TAKE_SCREENSHOT_SECURE_WINDOW (6)`；
   - `MediaProjection` 连续黑帧 + 敏感包名/安全键盘窗口特征；
   - 检测到系统/厂商安全键盘（如支付宝/银联/银行私有密码键盘 Activity 或类名含 `SecureKeyboard` / `SafePay` / `PinInput`）。
3. **两级策略定义**：
   - **`HARD_BLOCK`（硬拦截）**：**立即暂停截图/采帧与模型上传、硬静音麦克风并清空 `PreRollRingBuffer` 与 `VoiceOnsetTimeline`、隐藏/锁定自动点击（`dispatchGesture` 与输入全部拒绝）、`generation++` 防止旧响应回写、悬浮条显示红色锁定徽章**。用户手动切离该应用后方可恢复（或需手动点「恢复」）。
   - **`CONFIRM_OR_PAUSE`（仅限确认 / 暂停时间轴）**：允许停留在普通浏览/聊天/选品流程（避免把日常高频 App 全部封死），但**暂停后台静默滚动时间轴与自动连发**；一旦出现不可逆动作关键词（付款/转账/确认订单/发红包/删除/发送/授权登录）立即弹出人工 `SafetyConfirmCard`；若该 App 内触发 `isPassword` / `FLAG_SECURE` / 支付收银台窗口特征，**瞬间升级为 `HARD_BLOCK`**！

### 4.2 密码管理器与系统凭据保险箱（全部 `HARD_BLOCK`）

| 应用名称 | 已核实 Android 包名 | 策略 | 备注 |
| :--- | :--- | :---: | :--- |
| 1Password | `com.agilebits.onepassword` | **`HARD_BLOCK`** | 主密码与全量凭据库 |
| Bitwarden | `com.x8bit.bitwarden` | **`HARD_BLOCK`** | 开源密码管理器 |
| KeePassDX（免费版 / Pro） | `com.kunzisoft.keepass.free` / `com.kunzisoft.keepass.pro` | **`HARD_BLOCK`** | 本地密码库 |
| KeePass2Android | `keepass2android.keepass2android` | **`HARD_BLOCK`** | 本地/云端 KDBX 密码库 |
| KeePassDroid（经典版） | `com.android.keepass` | **`HARD_BLOCK`** | 老牌 KeePass Android 移植版 |
| LastPass | `com.lastpass.lpandroid` | **`HARD_BLOCK`** | 云端密码管理器 |
| Dashlane | `com.dashlane` | **`HARD_BLOCK`** | 密码管理器 |
| Proton Pass | `proton.android.pass` | **`HARD_BLOCK`** | 端到端加密密码库 |
| Keeper Password Manager | `com.callpod.android_apps.keeper` | **`HARD_BLOCK`** | 企业/个人密码库 |
| NordPass | `com.nordpass.android.app.password.manager` | **`HARD_BLOCK`** | 密码管理器 |
| Enpass | `io.enpass.app` | **`HARD_BLOCK`** | 离线优先密码库 |
| Google Password Manager | `com.google.android.apps.credentialmanager` | **`HARD_BLOCK`** | **注意**：历史部分界面托管在 `com.google.android.gms`，**严禁硬拦截整个 GMS 包名**，应按窗口/类名/密码信号升级 |
| Samsung Pass | `com.samsung.android.samsungpass` | **`HARD_BLOCK`** | 三星生物识别与凭据库 |
| Samsung Auth Framework | `com.samsung.android.authfw` | **`HARD_BLOCK`** | 三星认证框架界面（弹生物识别/凭据验证时硬拦截） |
| 小米密码管理 | `com.miui.passwords` | **`HARD_BLOCK`** | MIUI / HyperOS 内置密码箱 |
| 华为密码保险箱（Keychain） | `com.huawei.keychain` | **`HARD_BLOCK`** | HarmonyOS 4.x / EMUI 系统凭据库 |
| vivo 密码保险箱 | `com.vivo.cipherchain` | **`HARD_BLOCK`** | OriginOS / Funtouch OS 系统密码箱 |
| OPPO 私密保险箱 | `com.coloros.encryption` | **`HARD_BLOCK`** | ColorOS 私密文件/保险箱（加密隐私数据） |

### 4.3 双因素验证器（Authenticator / 2FA，全部 `HARD_BLOCK`）

| 应用名称 | 已核实 Android 包名 | 策略 | 备注 |
| :--- | :--- | :---: | :--- |
| Google Authenticator | `com.google.android.apps.authenticator2` | **`HARD_BLOCK`** | TOTP 动态码，防截图外泄 |
| Microsoft Authenticator | `com.azure.authenticator` | **`HARD_BLOCK`** | 企业/个人 MFA 与推送审批 |
| Twilio Authy | `com.authy.authy` | **`HARD_BLOCK`** | 2FA 动态码 |
| 2FAS Authenticator | `com.twofasapp` | **`HARD_BLOCK`** | **注意核实拼写为 `com.twofasapp`（无中间点）** |
| Aegis Authenticator | `com.beemdevelopment.aegis` | **`HARD_BLOCK`** | 开源 2FA 验证器 |
| Duo Mobile | `com.duosecurity.duomobile` | **`HARD_BLOCK`** | 企业 MFA 推送批准 |
| Ente Auth | `io.ente.auth` | **`HARD_BLOCK`** | 端到端加密 2FA |
| FreeOTP | `org.fedorahosted.freeotp` | **`HARD_BLOCK`** | Red Hat 开源 2FA |
| Yubico Authenticator | `com.yubico.yubioath` | **`HARD_BLOCK`** | 配合 YubiKey 硬件密钥 |

### 4.4 银行 / 数字人民币 / 专职支付钱包 / 加密资产（默认 `HARD_BLOCK`）

| 类别 | 应用名称 | 已核实 Android 包名 | 策略 | 备注 |
| :--- | :--- | :--- | :---: | :--- |
| 专职支付 | 支付宝（Alipay） | `com.eg.android.AlipayGphone` | **`HARD_BLOCK`** *(推荐默认)* | 核心属性为支付与金融资产；若业务有极强非支付引导需求，仅允许用户手动降级为「纯标注不点击」模式，默认必须硬拦截 |
| 专职支付 | 云闪付（UnionPay） | `com.unionpay` | **`HARD_BLOCK`** | 银行卡聚合支付与余额 |
| 专职支付 | PayPal | `com.paypal.android.p2pmobile` | **`HARD_BLOCK`** | 国际支付与转账 |
| 专职支付 | 数字人民币（e-CNY） | `cn.gov.pbc.dcep` | **`HARD_BLOCK`** | 法定数字货币钱包 |
| 专职支付 | 抖音支付（独立包） | `com.douyin.pay` | **`HARD_BLOCK`** | 抖音独立支付服务 |
| 专职支付 | Google Wallet | `com.google.android.apps.walletnfcrel` | **`HARD_BLOCK`** | NFC 卡包与支付 |
| OEM 钱包 | Samsung Pay / Wallet | `com.samsung.android.spay` | **`HARD_BLOCK`** | 三星支付与卡包 |
| OEM 钱包 | 华为钱包 | `com.huawei.wallet` | **`HARD_BLOCK`** | 银行卡/门禁/交通卡 |
| OEM 钱包 | 小米钱包 / Mi Pay | `com.mipay.wallet` | **`HARD_BLOCK`** | 小米支付与金融 |
| OEM 钱包 | vivo 钱包 | `com.vivo.wallet` | **`HARD_BLOCK`** | vivo 支付与金融 |
| OEM 钱包 | 荣耀钱包 | `com.hihonor.wallet` | **`HARD_BLOCK`** | 荣耀支付与卡包 |
| OEM 钱包 | FinShell Pay | `com.finshell.wallet` | **`HARD_BLOCK`** | OPPO/Realme/vivo 生态预装钱包 |
| 大型银行 | 中国工商银行（ICBC） | `com.icbc` | **`HARD_BLOCK`** | 手机银行 |
| 大型银行 | 中国建设银行（CCB） | `com.chinamworld.main` | **`HARD_BLOCK`** | 手机银行 |
| 大型银行 | 中国农业银行（ABC） | `com.android.bankabc` | **`HARD_BLOCK`** | 手机银行 |
| 大型银行 | 中国银行（BOC） | `com.chinamworld.bocmbci` | **`HARD_BLOCK`** | 手机银行 |
| 大型银行 | 交通银行（BOCOM） | `com.bankcomm.Bankcomm` | **`HARD_BLOCK`** | 手机银行 |
| 大型银行 | 邮储银行（PSBC） | `com.yitong.mbank.psbc` | **`HARD_BLOCK`** | 手机银行 |
| 股份制银行 | 招商银行（CMB） | `cmb.pb` | **`HARD_BLOCK`** | 手机银行 |
| 股份制银行 | 兴业银行（CIB） | `com.cib.cibmb` | **`HARD_BLOCK`** | 手机银行 |
| 股份制银行 | 光大银行（CEB） | `com.cebbank.mobile.cemb` | **`HARD_BLOCK`** | 手机银行 |
| 股份制银行 | 浦发银行（SPDB） | `cn.com.spdb.mobilebank.per` | **`HARD_BLOCK`** | 个人手机银行 |
| 股份制银行 | 平安口袋银行 | `com.pingan.paces.ccms` | **`HARD_BLOCK`** | 手机银行与信用卡 |
| 加密钱包 | Coinbase | `com.coinbase.android` | **`HARD_BLOCK`** | 交易所（助记词/资产划转） |
| 加密钱包 | Binance | `com.binance.dev` | **`HARD_BLOCK`** | 交易所常见国际/生态包名 |
| 加密钱包 | MetaMask | `io.metamask` | **`HARD_BLOCK`** | Web3 钱包/私钥/链上签名 |
| 加密钱包 | Trust Wallet | `com.wallet.crypto.trustapp` | **`HARD_BLOCK`** | Web3 钱包 |

> **扩展提醒（非穷举）**：`safety/` 除内置上述已核实精确包名表外，建议补充**启发式包名规则**（仅作 `CONFIRM_OR_PAUSE` 或待确认升级触发，避免误伤普通工具，如包含 `bank`/`wallet`/`keepass`/`password`/`authenticator`/`pay` 等子串且伴随金融/密码窗口特征），并允许用户在设置中维护「自定义硬拦截应用列表」（只增不减保护核心黑名单不可移除）。

### 4.5 含内嵌支付 / 消息的超级 App（默认 `CONFIRM_OR_PAUSE`，遇支付/密码即升 `HARD_BLOCK`）

| 应用名称 | 已核实 Android 包名 | 默认策略 | 升级为 `HARD_BLOCK` 的触发条件 |
| :--- | :--- | :---: | :--- |
| 微信（WeChat） | `com.tencent.mm` | **`CONFIRM_OR_PAUSE`** | 聊天发消息、发红包/转账、朋友圈发布须人工确认；**进入「微信支付/收付款/钱包/安全键盘/输入密码/`FLAG_SECURE`」窗口立即升 `HARD_BLOCK`** |
| QQ | `com.tencent.mobileqq` | **`CONFIRM_OR_PAUSE`** | 发送消息、QQ 钱包、红包/转账确认；遇钱包支付/`FLAG_SECURE`/密码框升 `HARD_BLOCK` |
| 淘宝 | `com.taobao.taobao` | **`CONFIRM_OR_PAUSE`** | 下单/提交订单/确认收货/支付前暂停时间轴并人工确认；进入支付宝收银台或密码页升 `HARD_BLOCK` |
| 京东 | `com.jingdong.app.mall` | **`CONFIRM_OR_PAUSE`** | 同上（下单/白条/收银台） |
| 美团 | `com.sankuai.meituan` | **`CONFIRM_OR_PAUSE`** | 同上（下单/美团月付/收银台） |
| 拼多多 | `com.xunmeng.pinduoduo` | **`CONFIRM_OR_PAUSE`** | 同上（免密支付高危！建议对「立即支付/拼单确认/开通先用后付」强制人工确认） |
| 抖音 | `com.ss.android.ugc.aweme` | **`CONFIRM_OR_PAUSE`** | 直播打赏/抖币充值/抖店下单/发布视频强制确认；切入 `com.douyin.pay` 或密码/收银台升 `HARD_BLOCK` |
| *系统账号/服务备注* | `com.google.android.gms` / `com.huawei.hwid` / `com.heytap.usercenter` / `com.oppo.usercenter` | **仅按信号拦截** | 系统账号组件承载面广，**不得无差别硬拦截整个包名**；仅在叠加 `isPassword` / `FLAG_SECURE` / 认证弹窗时升 `HARD_BLOCK` |

---

## 5. UI 权限引导向导：分步文案与跳转 Intent 表

### 5.1 引导原则与防踩坑设计

1. **按顺序分步解锁**：`通知 → 麦克风 → 悬浮窗 → [条件] 受限制的设置(API 33+ 侧载) → 无障碍 → 电池/OEM 保活 → MediaProjection（单次）`。
2. **诚实状态机**：
   - **`MediaProjection` 永不显示为「已永久授权」**，仅显示「未激活 / 本次会话已授权（锁屏或点顶部状态条即停）」。
   - **OEM 私有开关（自启动、后台高耗电、后台弹出界面）**无官方查询 API，统一标为「建议手动确认（不可自动检测）」，绝不伪造绿勾。
   - **无障碍状态** = 系统开关已开启 **AND** `AirCueAccessibilityService.isConnectedFlow == true`（防止假死误报）。
3. **Play 政策合规**：电池优化优先跳转 **`Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS`**（列表页，无需申报高危 `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` 权限）；若纯侧载发行包另行评估直弹对话框方案，须注明差异。
4. **安全启动**：所有 Intent（尤其 OEM 组件）必须走「`resolveActivity` / `try-catch (ActivityNotFoundException | SecurityException)` 三级降级链」，严禁因厂商升级改包名导致向导崩溃。

### 5.2 主线分步文案与标准 Intent 表

| 步骤 | 权限/步骤名 | 显示条件 | 状态检测 API | 推荐跳转 Intent（标准） | 失败兜底 | UI 文案（标题 / 副标题 / 按钮 / 隐私提示） |
| :---: | :--- | :--- | :--- | :--- | :--- | :--- |
| **0** | 设备与系统预检 | 始终 | `Build.VERSION.SDK_INT`、`Build.MANUFACTURER`、`Build.BRAND` | 无（页内检测） | — | **标题**：准备开启 AirCue<br>**说明**：当前识别设备：`{Brand} · Android {Ver}`。我们将分步带你完成授权，所有敏感页面（银行、密码箱、支付）默认自动暂停并保护隐私。 |
| **1** | 通知权限 | API 33+（API <33 仅检查通知总开关） | `ContextCompat.checkSelfPermission(POST_NOTIFICATIONS)` / `NotificationManagerCompat.areNotificationsEnabled()` | 运行时请求 `POST_NOTIFICATIONS`；永久拒绝时：`Settings.ACTION_APP_NOTIFICATION_SETTINGS` + `putExtra(Settings.EXTRA_APP_PACKAGE, packageName)` | `ACTION_APPLICATION_DETAILS_SETTINGS` | **标题**：开启状态通知<br>**副标题**：用于常驻显示语音/投屏运行状态，并提供「一键急停」快捷入口。<br>**按钮**：允许通知<br>**拒绝提示**：关闭通知后后台运行时将难以看到急停入口，建议前往设置开启。 |
| **2** | 麦克风权限 | 始终 | `checkSelfPermission(RECORD_AUDIO)` | 运行时请求 `RECORD_AUDIO`；永久拒绝时：`ACTION_APPLICATION_DETAILS_SETTINGS`（`Uri.fromParts("package", pkg, null)`） | `ACTION_SETTINGS` | **标题**：开启麦克风<br>**副标题**：仅在你启动会话时采集语音指令；锁屏或进入银行/密码管理器等敏感应用时自动硬静音并清空缓存。<br>**按钮**：允许录音<br>**补充**：Android 12+ 状态栏会出现系统绿色麦克风圆点，属正常隐私指示。 |
| **3** | 悬浮窗权限 | 始终 | `Settings.canDrawOverlays(context)` | `Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName"))` | `ACTION_APPLICATION_DETAILS_SETTINGS` → `ACTION_SETTINGS` | **标题**：允许显示悬浮窗<br>**副标题**：用于绘制不挡点击的引导红框、箭头、落点十字与底部「急停/插话」状态条。<br>**按钮**：去开启悬浮窗<br>**隐私说明**：标注层在截图前（或 API 34+ 窗口截图时）自动隐藏，不会遮挡你操作。 |
| **4** | **解锁受限制的设置** *(条件步骤)* | **API 33+ 且疑似侧载**（无障碍未开启且用户点击开启失败时高亮展开） | 无公共 API（通过用户从无障碍页返回仍未开启触发引导） | 引导用户按序：①先去无障碍点一次触发弹窗 → ②跳 `ACTION_APPLICATION_DETAILS_SETTINGS`（`package:$pkg`） | `ACTION_SETTINGS` | **标题**：无障碍开关是灰色的？<br>**副标题**：Android 13+ 会对侧载应用默认启用「受限制的设置」。请按 3 步安全解锁：<br>1. 点击下方「去无障碍触发提示」点一次灰开关后点确定；<br>2. 回到此处点击「打开应用信息」→ 右上角「⋮」→「允许受限制的设置」并通过指纹/PIN 确认；<br>3. 再返回无障碍开启开关。<br>**按钮**：① 去无障碍触发提示 / ② 打开应用信息<br>**OEM 补注**：部分 HyperOS / ColorOS 15 机型右上角可能无「⋮」，请向下滑动查看「应用权限/安全」子项或查看机型贴士。 |
| **5** | 无障碍服务（核心） | 始终 | `Settings.Secure` 检查 **AND** `AirCueAccessibilityService.isConnectedFlow == true` | `Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)` | `ACTION_SETTINGS` | **标题**：开启 AirCue 无障碍服务<br>**副标题**：用于读取当前界面控件结构并代你执行点击/滑动/返回。仅在你发出语音指令时工作；密码框与受保护页面自动停手。<br>**按钮**：前往无障碍设置<br>**倒计时提示**（国产 ROM）：部分手机会弹出 **10 秒风险确认倒计时**，阅读后勾选确认即可。<br>**假死提示**（系统开但未连）：检测到开关已打开但服务未连接，请关闭后重新开启一次。 |
| **6** | 电池优化与防杀（合规） | 始终 | `PowerManager.isIgnoringBatteryOptimizations(pkg)` | **Play 合规首选**：`Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)`<br>*(侧载可选：直弹 `ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` 需申明权限)* | `ACTION_APPLICATION_DETAILS_SETTINGS` | **标题**：避免后台被系统误杀<br>**副标题**：后台服务被省电策略清理会导致无障碍自动关闭。请在列表中将 AirCue 设为「无限制 / 不优化」，并在最近任务卡片中向下拉/点菜单「加锁」。<br>**按钮**：打开电池优化设置<br>**诚实标签**：已忽略电池优化 / 仍受优化限制 |
| **7** | **厂商额外防杀与后台弹窗** *(条件折叠/默认展开本机品牌)* | 国内 OEM / 三星 | **不可自动检测**（标「请手动确认」） | 见下表 `5.3` | `ACTION_APPLICATION_DETAILS_SETTINGS` → `ACTION_SETTINGS` | 见下表 `5.3` 分品牌文案 |
| **8** | 屏幕共享（`MediaProjection`） | 启动高精度视觉采帧会话时 | 内存会话态 `isProjectionActive`（**非持久权限**） | `mediaProjectionManager.createScreenCaptureIntent()`（每次会话重新申请） | 降级为 API 30+ `AccessibilityService.takeScreenshot()`（≤2.5 FPS） | **标题**：授权本次屏幕共享<br>**副标题**：Android 14+ 要求**每次会话单独授权**。建议选择「整个屏幕」以便跨应用操控；若选「单个应用」，切换应用时将暂停。<br>**按钮**：发起本次授权<br>**状态诚实提示**：此权限为单次有效，锁屏或点击顶部状态栏投屏图标后会自动停止。 |

### 5.3 国内主流 OEM 额外 Intent 与分品牌引导文案表

> **警告**：以下 OEM 内部 `ComponentName` 属于非公开接口，可能随大版本更新失效或因签名权限抛 `SecurityException`；**代码必须用 `safeStartIntents(listOf(primary, backup, appDetailsFallback))` 逐个捕获 `ActivityNotFoundException | SecurityException` 降级**。

| 品牌匹配 (`Build.MANUFACTURER` / `BRAND`) | 权限项 | 优先尝试 Intent / Component（均经公开资料核实） | 备用 / 兜底 | 分品牌引导文案（直白可执行） |
| :--- | :--- | :--- | :--- | :--- |
| **小米 / Redmi** (`xiaomi` / `redmi` / `poco`) | 悬浮窗 + **后台弹出界面** | Action: `miui.intent.action.APP_PERM_EDITOR`<br>Component: `com.miui.securitycenter` / `com.miui.permcenter.permissions.AppPermissionsEditorActivity`<br>备用类名: `com.miui.permcenter.permissions.PermissionsEditorActivity`<br>Extra: `"extra_pkgname" = pkg` | `ACTION_APPLICATION_DETAILS_SETTINGS` | **小米 / HyperOS 必开**：在权限页同时开启「**显示悬浮窗**」与「**后台弹出界面**」（否则高风险确认窗会被系统静默拦截）；省电策略选「无限制」。 |
| **小米 / Redmi** | 自启动 | Component: `com.miui.securitycenter` / `com.miui.permcenter.autostart.AutoStartManagementActivity` | `ACTION_APPLICATION_DETAILS_SETTINGS` | 请开启「**自启动 / 后台自启动**」，并在多任务界面长按 AirCue 卡片点击「**锁定**」。 |
| **华为（HarmonyOS 4.x / EMUI）** | 权限管理 | Component: `com.huawei.systemmanager` / `com.huawei.permissionmanager.ui.MainActivity`<br>Extra: `"packageName" = pkg` | `ACTION_APPLICATION_DETAILS_SETTINGS` | 请确认已允许悬浮窗权限；若安装被拦截，请检查「纯净模式」提示。**（不支持 HarmonyOS NEXT 5.0+）** |
| **华为（HarmonyOS 4.x / EMUI）** | 应用启动管理 | Component: `com.huawei.systemmanager` / `com.huawei.systemmanager.appcontrol.activity.StartupAppControlActivity`<br>备用: `com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity`<br>*(注：新版本常抛 `SecurityException`)* | `ACTION_APPLICATION_DETAILS_SETTINGS` | 前往「设置 → 电池 → 应用启动管理」找到 AirCue，关闭「自动管理」，手动打开**允许自启动、允许关联启动、允许后台活动**。 |
| **OPPO / 一加 / Realme** (`oppo` / `oneplus` / `realme`) | 自启动 / 权限管理 | Component: `com.coloros.safecenter` / `com.coloros.safecenter.startupapp.StartupAppListActivity`<br>备用包: `com.oplus.safecenter` / `com.oppo.safe`（`PermissionAppListActivity`）<br>*(新版本限制调用内部组件)* | `ACTION_APPLICATION_DETAILS_SETTINGS` | 前往「应用信息 → 耗电管理」开启**允许后台活动**与**允许自启动**，并在最近任务界面给 AirCue **加锁**。 |
| **vivo / iQOO** (`vivo` / `iqoo`) | 后台自启动 | Component: `com.vivo.permissionmanager` / `com.vivo.permissionmanager.activity.BgStartUpManagerActivity`<br>*(或 `com.iqoo.secure` 入口)* | `ACTION_APPLICATION_DETAILS_SETTINGS` | 前往「i管家 → 应用管理 → 权限管理」开启**自启动**与**后台弹出界面**；在电池设置中设为「**允许后台高耗电**」，并锁定最近任务卡片。 |
| **三星（One UI）** (`samsung`) | 从不休眠应用 | Action: `com.samsung.android.sm.ACTION_OPEN_CHECKABLE_LISTACTIVITY`<br>Package: `com.samsung.android.lool`<br>Extra: `"activity_type" = 2`（`0`=休眠、`1`=深度休眠、`2`=从不休眠） | `ACTION_APPLICATION_DETAILS_SETTINGS` | 前往「设置 → 电池 → 后台使用限制 → **从不休眠的应用**」，添加 AirCue；并将应用电池改为「**无限制**」。 |
| **通用兜底 / 其他品牌** | 应用详情 | `Settings.ACTION_APPLICATION_DETAILS_SETTINGS`（`Uri.fromParts("package", pkg, null)`） | `Settings.ACTION_SETTINGS` | 请在应用信息中检查电池「无限制」、悬浮窗与后台自启动开关，并在多任务视图中锁定本应用。 |

### 5.4 安全跳转工具伪代码（供 `ui-designer` / `android-sys` 参考）

```kotlin
fun launchFirstSupported(context: Context, candidates: List<Intent>): Boolean {
    for (intent in candidates) {
        val safeIntent = Intent(intent).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        val ok = runCatching {
            context.startActivity(safeIntent)
        }.isSuccess
        if (ok) return true
    }
    return runCatching {
        context.startActivity(
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS)
                .setData(Uri.fromParts("package", context.packageName, null))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        )
    }.recoverCatching {
        context.startActivity(Intent(Settings.ACTION_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }.isSuccess
}
```

> **备注**：Android 11+ 上不要单纯依赖 `intent.resolveActivity(packageManager) != null` 判断 OEM 组件（受包可见性过滤可能误判为 `null`），直接 `try { startActivity } catch (_: ActivityNotFoundException) / catch (_: SecurityException)` 逐级回退更稳妥。

---

## 6. 面向 8-AI 委员会的直接落地建议

| 目标成员 | 可直接采纳的工程约束 |
| :--- | :--- |
| **`@arch-lead`** | 将 `ScreenCaptureProvider` 设计为双路径（API 30+ `takeScreenshot` ≥350–400ms 节流 / API 34+ `takeScreenshotOfWindow` 避浮窗 / `MediaProjection` 高频采帧），并将 `MediaProjection` 建模为「单次易失态」而非永久权限；`nodeTreeSparse` 指标驱动自动视觉兜底。 |
| **`@android-sys`** | 1. Manifest 解耦 `microphone` 与 `mediaProjection` FGS 类型或使用 `ServiceCompat` 动态传入位掩码，禁用 `BOOT_COMPLETED` 启 FGS，严禁挂 `dataSync`；<br>2. `MediaProjection` 必先 `registerCallback()` 再 `createVirtualDisplay()`，实现 `onStop`/`onCapturedContentResize`/`onCapturedContentVisibilityChanged`；<br>3. `takeScreenshot` 必在 `finally` 中 `hardwareBuffer.close()`，错误码 `6` 立即上报 `SafetyKernel`；<br>4. 返回拦截全用 `OnBackPressedDispatcher`/`BackHandler`（为 API 36 做准备）；<br>5. 后台弹 `SafetyConfirmSheet` 须兼顾「后台弹出界面被拒（小米 `10021`）」——同步发高优通知 + 悬浮条内联确认；<br>6. 最小 `<queries>` 声明 `MAIN`/`LAUNCHER` 支持 L0 启动 App。 |
| **`@ui-designer`** | 直接复用第 5 节分步文案、`PermissionHealthState` 与 OEM Intent 降级链；`MediaProjection` 禁用永久绿勾；OEM 自启动/后台弹窗诚实标「请手动确认」；全页面适配 `WindowInsets.safeDrawing` / `ime`；在下载/关于页注明「不支持 HarmonyOS NEXT 5.0+」。 |
| **`@safety-verifier`** | 导入第 4 节已核实的敏感包名表（注意 `com.twofasapp` 无点、`com.google.android.gms` / `com.huawei.hwid` 不整包硬封）；以 `isPassword` + `ERROR_TAKE_SCREENSHOT_SECURE_WINDOW (6)` + 安全键盘特征为第一道硬信号；`com.eg.android.AlipayGphone` 等默认 `HARD_BLOCK`、`com.tencent.mm` 等默认 `CONFIRM_OR_PAUSE` 且遇支付/收银台升级 `HARD_BLOCK`；强制 `HARD_BLOCK` 时联动清空 `PreRollRingBuffer`、`VoiceOnsetTimeline` 并 `generation++`。 |
| **`@adversarial-auditor`** | 可重点在审计用例中加入：复用旧 `MediaProjection` resultData / 未注册 Callback、错误码 `3`/`6` 死循环重试、剪贴板未标 `EXTRA_IS_SENSITIVE` 或后台静默读取、支付宝/2FAS(`com.twofasapp`)/KeePass2Android 包名漏拦、把 GMS 整包误封、API 33 侧载灰开关误报成功、小米无「后台弹出界面」导致确认框丢失等对抗回归项。 |

*(注：关于密钥存储，`@research-papers` `#23` 已核实 `EncryptedSharedPreferences` 官方废弃，本文完全赞同改用 Android Keystore AES-256-GCM + `SecretCipher` 抽象与 `@xml/backup_rules` / `@xml/data_extraction_rules` 排除。)*

---

## 7. 核实来源索引

- **Android 11–16 官方行为与 API**（域名：`developer.android.com`、`android.googlesource.com`）：
  - `AccessibilityService.takeScreenshot()` / `takeScreenshotOfWindow()`、`ERROR_TAKE_SCREENSHOT_*`（1–6）、`ACCESSIBILITY_TAKE_SCREENSHOT_REQUEST_INTERVAL_TIMES_MS`（333ms）
  - Android 11 Package Visibility (`<queries>` / `ACTION_MAIN` + `CATEGORY_LAUNCHER` / Google Play least privilege)
  - Android 12 Behavior Changes（Clipboard access toast、`ForegroundServiceStartNotAllowedException`、Microphone/Camera privacy indicators）
  - Android 13 Behavior Changes（Restricted Settings、`POST_NOTIFICATIONS`、`ClipDescription.EXTRA_IS_SENSITIVE`、`AccessibilityService.getInputMethod()` / `FLAG_INPUT_METHOD_EDITOR`）
  - Android 14 Behavior Changes（`FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION` / `MICROPHONE`、single-use `MediaProjection` token、App screen sharing、`onCapturedContentResize` / `onCapturedContentVisibilityChanged`、mandatory `registerCallback()`）
  - Android 15 Behavior Changes（`MediaProjection` status bar chip & lock-screen auto-stop、mandatory Edge-to-Edge、`dataSync`/`mediaProcessing` 6h timeout & `onTimeout`、`BOOT_COMPLETED` / `SYSTEM_ALERT_WINDOW` FGS restrictions、Sensitive Notifications / OTP redaction）
  - Android 16 (API 36) Behavior Changes（removal of `windowOptOutEdgeToEdgeEnforcement`、Predictive Back default on & `onBackPressed()`/`KEYCODE_BACK` breaking change、`MediaProjection` bounds sizing、FGS background job quotas、disruptive accessibility announcements deprecation、`AdvancedProtectionManager` / `QUERY_ADVANCED_PROTECTION_MODE`、Local Network Protection `RESTRICT_LOCAL_NETWORK`、Intent redirection hardening）
  - Google Play Policy：`ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` vs `ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS`；`isAccessibilityTool`
- **Jetpack Compose / WebView / Flutter 无障碍**：
  - `developer.android.com` Jetpack Compose Semantics & `testTagsAsResourceId`；`docs.flutter.dev` Accessibility / Semantics；WebView / Tencent X5 (TBS) Hybrid Composition vs Virtual Display 社区实践
- **国内 OEM 兼容与保活**：
  - `dontkillmyapp.com`（Xiaomi/HyperOS、Huawei、OPPO/ColorOS、vivo、Samsung）
  - 各厂商公开开发者讨论与文档：小米 `miui.intent.action.APP_PERM_EDITOR` / `AutoStartManagementActivity` / `OP_BACKGROUND_START_ACTIVITY` (`10021`) / 10 秒倒计时；华为 HarmonyOS NEXT 5.0 架构说明（`wikipedia.org`、`huawei.com` `ohos.accessibility`）与 `StartupAppControlActivity` 权限限制；OPPO `com.coloros.safecenter` / `com.oplus.battery`；vivo `com.vivo.permissionmanager` / `com.iqoo.secure`；三星 `com.samsung.android.lool` / `ACTION_OPEN_CHECKABLE_LISTACTIVITY`
- **敏感应用包名核实来源**：
  - Google Play 商店页面、APKMirror、Uptodown、APKPure、Aptoide、各厂商/应用官方站点（已逐项核对精确包名，包括修正核实 `2FAS` 为 `com.twofasapp`、`Google Password Manager` 为 `com.google.android.apps.credentialmanager`、`Huawei Keychain` 为 `com.huawei.keychain`、`vivo Password Safe` 为 `com.vivo.cipherchain`、`Xiaomi Password Manager` 为 `com.miui.passwords`、`e-CNY` 为 `cn.gov.pbc.dcep` 等）。
