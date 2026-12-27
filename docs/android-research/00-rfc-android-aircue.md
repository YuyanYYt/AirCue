# [RFC-v2] AirCue Android 原生版完整架构与跨模块契约（投票定稿版）

> **状态**：`RFC-v2`（待 8-AI 工程与审核委员会投票，**≥ 5/8 `APPROVE` 后方可解锁编码**）
> **起草人**：`@arch-lead`（成员 #1）
> **分支与隔离红线**：`feat/android-aircue`；所有新建代码仅限 `/Users/yuyan/工作/AirCue/android/`，设计/审计文档仅限 `docs/android-research/`，**严禁修改或暂存任何现有 macOS 文件**（`Sources/`、`Core/`、`Tests/` 等）。

### v1 → v2 关键修订摘要（逐项闭合 `#29`–`#35` 全部阻断缺陷）
1. **`minSdk` 定案 `30`（Android 11+）**（7/7 共识）：消除 API 28–29 死分支与 `WindowMetrics`/`takeScreenshot` 双路径风险，对齐 MiniSkydive APK。
2. **DAG 零循环彻底闭合**：`IntRect`、`ScreenGeometry`（新增 `contentRect` + `geometryEpoch`）、`ScreenNode`、`WindowSnapshot`、`ReadBudget`、`PlatformFrame : AutoCloseable`、`RedCrossGeometry`、`PromptSanitizer`、`StrictJson`（**严格解析 + 确定性键序严格序列化**）、`redactSensitive`、`stripInvisibleChars` 全部下沉至零依赖叶子包 `safety/`；补齐 `VOICE --> TEL` 边；`ui/` 仅读 `engine/` 与 `telemetry/` 只读 `StateFlow`（不直连 `model/`/`service/`）。
3. **GC / 内存 / 帧载体修复**：废弃 `argbPixels: IntArray`，改用 `PlatformFrame : AutoCloseable`（幂等 `close()` + 单所有权/`Bitmap` `copy` + 单次 `cropAndAnnotateToJpeg` 杜绝二次 JPEG 编码）；`lumaSample` 固定 `64×64`（4KB）；`VoiceOnsetTimeline` 增设 `maxMemoryBytes = 4MB` 硬上限。
4. **音频参数与 AEC 全员统一**：默认 **`VOICE_RECOGNITION + MODE_NORMAL` + P0–P4 分级回退**；统一 **`32ms` 采集帧（512 samples / 1024B）**、`LocalAcousticVAD(onsetConsecutiveFrames = 3 ≈ 96ms)`、**`384ms` Pre-roll（12×32ms = 12,288B）**、`32ms→40ms` 重分帧累加器（EOS/取消 flush）、**有界背压队列 `64×40ms`（2.56s）**、`120` 帧全零抢占检测（**带退避与最大重试上限**）；`AudioCaptureEngine` **独占唯一 `AudioRecord`** 分发 PCM16 给 ASR 或 Realtime WS；`HARD_MUTE` 停止推流并优雅关 WS（零计费/零隐私泄漏），仅 `SOFT_MUTE_KEEPALIVE` 注入全零保活帧；`PartialStop` 在 `TranscriptCursor` 同一串行锁内同步回调推进 `committed` 与 `sessionEpoch`。
5. **Android 14/15 FGS & Overlay & Manifest 加固**：拆分为两个独立前台服务 **`VoiceForegroundService (microphone)`** 与 **`ProjectionForegroundService (mediaProjection)`**；`MediaProjection` 必先 `startForeground` → `getMediaProjection` → `registerCallback` → `createVirtualDisplay`，并补充 **黑帧/窗口标记检测 `FLAG_SECURE`**（因 `MediaProjection` 不报错误码 6）；`dispatchGesture` 强制使用 **`WindowManager.maximumWindowMetrics.bounds`**；`SteeringPill` 编辑文字时动态移除/恢复 `FLAG_NOT_FOCUSABLE`；`withHiddenForCapture` 改为**引用计数**且避免长时间隐藏 `APPLICATION_OVERLAY`；`<queries>` 补充 `RecognitionService`，`usesCleartextTraffic="false"`，移除无用 `flagRequestFilterKeyEvents`；`Theme.AirCue` 继承平台 **`android:Theme.Material.Light.NoActionBar`** / `android:Theme.Material.NoActionBar`。
6. **安全与隐私硬边界收紧**：
   - `Key` 白名单移除 `CTRL+C`/`CTRL+X`/`CTRL+V`（禁绕过 `secret()` 与受控粘贴）；删除键须 `targetIsEditable`；`ENTER` 归一为 `RETURN`；
   - `Activate(app)` 仅限 `getLaunchIntentForPackage()`，禁 `Intent.parseUri()`；命中 `HARD_BLOCK` App 直接明确拒绝（不静默打开死锁）；
   - `Close("app")` **不伪造强杀**，明确返回 `UNSUPPORTED`（`window` 映射 `BACK` 并诚实回执 + `DestructiveGuard` 同轮硬上限 1 & `800ms` 因果级联拦截）；
   - `userConfirmed=true` **绝不可覆盖 `HARD_BLOCK`**；`ActionBatch` 每步派发前**必重抓 `WindowSnapshot` 与 `ReviewContext` 重跑 `SafetyKernel.review()`**，禁批内含 `CONFIRM` 动作；
   - `Text` 在单行输入框拒绝/剥离 `\r\n` 防意外提交；Level-3 受控粘贴先检原剪贴板 `EXTRA_IS_SENSITIVE`，若已敏感直接中止；
   - **`CONFIRM_OR_PAUSE` App（微信/QQ/淘宝/京东/美团/拼多多/抖音）默认完全禁止 `VoiceOnsetTimeline` 缓存帧**（4/7 采纳保守隐私方案），琥珀徽章明示「隐私保护 · 仅实时帧」，入支付/密码/收银台立即升 `HARD_BLOCK` + `purge()` + `generation++`。
7. **时延预算诚实分层**：所有数字明确标注为**目标估算值（无真机实测前禁宣称达成）**；`T4` 与自适应采样周期按采集源拆分为 `media_projection`（`110→280→650ms`）与 `a11y_screenshot`（`≥380ms`：`380→500→650ms` + code 3 退避）。

---

## 1. 目标、范围与非目标

### 1.1 目标
1. 构建**纯端侧独立运行 APK**（不依赖 PC/ADB/外部 Companion 网关），复刻 AirCue macOS 核心能力：全双工语音打断与 Steering、开口瞬间 5 帧时间轴回溯、SharedKV 不可变前缀缓存 + 按需低思考反思、DualBrain 快慢脑协同、逐拍离屏红十字标定、微批执行熔断、双坐标系（`0..1000` / `W×H`）、两层安全风控内核。
2. 覆盖 Android 11–16 与国内主流 OEM（HyperOS/ColorOS/OriginOS/HarmonyOS 4.x/EMUI/One UI/MagicOS）；明确声明 **不支持 HarmonyOS NEXT 5.0+**。
3. **纯 JVM 可测性优先**：`safety/`、`telemetry/`、`engine/`、`voice/` 核心、`model/` 核心均脱离 `android.*` 依赖（注入 `NanoClock`、`CoroutineDispatcher`、平台接口），无真机即可跑高覆盖 `testDebugUnitTest`。

### 1.2 非目标（V1 不做）
- 不内置 228MB+ `sherpa-onnx` / `SenseVoice-Small` 模型（V2 按需下载）。
- 不内置 WebRTC AEC3 原生 `.so`（V2 可选扩展，须 16KB ELF 页对齐）。
- 不使用私有 API 或流氓保活；不申领 `QUERY_ALL_PACKAGES`；不实现任意 `bash/shell` 执行（`Shell` 硬拦）。

---

## 2. 构建工具链与精简依赖矩阵

- **本机环境（`@perf-qa` 核实）**：`JAVA_HOME=/Users/yuyan/.local/opt/temurin-21/Contents/Home`（OpenJDK `21.0.11`）、`ANDROID_HOME=/Users/yuyan/Library/Android/sdk`（`platforms/android-35`、`build-tools/34.0.0 & 35.0.0`）、`/Users/yuyan/.local/opt/gradle-8.9/bin/gradle`；`~/.gradle/caches` 已含 AGP `8.7.3` + `kotlin-stdlib:1.9.20`。`kotlin-gradle-plugin`、`androidx.compose.*`、`okhttp3`、`kotlinx-coroutines`、`junit`、`~/.gradle/wrapper/dists` **未本地缓存**，首次构建需联网拉取（`verify.sh` 兼容首构建联网与后续 `--offline`；若构建沙箱禁外网立即升级 `@coordinator`）。

| 项目 | 锁定版本 | 关键约束 |
| :--- | :--- | :--- |
| AGP / Gradle | `8.7.3` / `8.9` | 复用本地缓存，`gradlew` 配 `8.9-bin.zip` |
| `compileSdk` / `targetSdk` / `minSdk` | `35` / `35` / **`30`** | Android 11–15；`buildToolsVersion "35.0.0"` |
| Kotlin / Compose Plugin | **`2.0.21`** + `org.jetbrains.kotlin.plugin.compose` | 禁用旧 `kotlinCompilerExtensionVersion`；`jvmTarget = "17"` |
| Compose BOM | `2024.10.01`（`ui`, `ui-tooling-preview`, `material3`） | **禁引 `material-icons-extended`、`com.google.android.material:material`、`navigation-compose`** |
| AndroidX | `core-ktx:1.15.0`、`activity-compose:1.9.3`、`lifecycle-viewmodel-compose:2.8.7`、`lifecycle-runtime-compose:2.8.7` | Edge-to-Edge `enableEdgeToEdge()` + 预测性返回 `BackHandler` |
| Coroutines | `kotlinx-coroutines-android:1.9.0` | 结构化并发，禁吞 `CancellationException` |
| HTTP / SSE / WS | `com.squareup.okhttp3:okhttp:4.12.0` | 全局单实例，`followRedirects(false)`、`followSslRedirects(false)`、`pingInterval(20s)` |
| JSON / 安全 | **零三方库** | `safety/StrictJson`（禁 `org.json`、`gson`、`moshi`） |
| 密钥加密 | **Android Keystore `AES-256-GCM`** | 禁用已废弃的 `security-crypto` / `EncryptedSharedPreferences` |
| 单测 | `junit:junit:4.13.2`、`kotlinx-coroutines-test:1.9.0` | 纯 JVM 快速回归测试 |

---

## 3. 严格有向无环依赖（DAG）与独占归属

```mermaid
flowchart TD
    UI["ui/ (@ui-designer) + res/"] --> ENG["engine/ (@arch-lead)"]
    UI --> TEL["telemetry/ (@perf-qa)"]
    ENG --> SAFE["safety/ (@safety-verifier)<br/>ZERO-DEP LEAF"]
    ENG --> TEL
    ENG --> VOICE["voice/ (@voice-engineer)"]
    ENG --> MODEL["model/ (@model-transport)"]
    VOICE --> SAFE
    VOICE --> TEL
    MODEL --> SAFE
    MODEL --> TEL
    SVC["service/ (@android-sys)"] --> SAFE
    SVC --> TEL
    SVC --> ENG
    MAIN["MainActivity / AirCueApplication (@android-sys)"] --> UI
    MAIN --> ENG
    MAIN --> SVC
    MAIN --> VOICE
    MAIN --> MODEL
    MAIN --> TEL
```

- **零循环、零遗漏**：`safety/`、`telemetry/` 为纯 Kotlin 叶子包；`voice/` 与 `model/` 互不依赖、均不依赖 `engine/`/`service/`；`ui/` 仅读取 `engine/` 暴露的状态/回调接口与 `telemetry/` 类型（**绝不直连 `model/`/`service/`/系统 API**）。
- **目录归属严格同 `#17`**：
  - `safety/` + `test/.../{safety,engine}/` → `@safety-verifier`
  - `telemetry/` + `test/.../{telemetry,integration}/` + `android/verify.sh` → `@perf-qa`
  - `voice/` + `test/.../voice/` → `@voice-engineer`
  - `model/` + `test/.../model/` → `@model-transport`
  - `engine/` → `@arch-lead`
  - `service/` + Gradle 脚手架 + `AndroidManifest.xml` + `MainActivity.kt` + `AirCueApplication.kt` → `@android-sys`
  - `ui/` + `res/`（`values/`, `xml/`, `drawable/`, `mipmap-anydpi-v26/`） → `@ui-designer`
  - `docs/android-research/05-review-audit-log.md` + `test/.../audit/` → `@adversarial-auditor`（不写业务代码）

---

## 4. 冻结版核心跨模块契约

### 4.1 `com.aircue.android.safety`（纯 Kotlin 零依赖叶子包）
1. **`StrictJson`（解析 + 序列化）**：
   - 解析器：手写 RFC 8259 Scanner；拒绝重复键（含 `\uXXXX` 解码后等价键）、尾随垃圾字符、整数溢出、未配对 UTF-16 代理项、严格区分整数与浮点；string-aware 尾逗号/双逗号修复；DoS 上限：`≤ 65,536B`、嵌套深度 `≤ 64`、数组元素 `≤ 64`；**拒收模型自带 `confirmed`/`userConfirmed`/`risk`/`strict`**。
   - 序列化器：严格转义 `\u0000..\u001F`、代理对、引号、反斜杠，拒绝 `NaN`/`Infinity`，**强制确定性键序**（保 SharedKV 前缀稳定，禁依赖无序 `HashMap` 迭代序）。
2. **通用文本安全工具**：
   - `stripInvisibleChars(s: String): String`（剥离 `\u00AD`, `\u034F`, `\u061C`, `\u115F-\u1160`, `\u17B4-\u17B5`, `\u180B-\u180F`, `\u200B-\u200F`, `\u202A-\u202E`, `\u2060-\u206F`, `\u3164`, `\uFE00-\uFE0F`, `\uFEFF`, `\uFFA0`, `\uE0100-\uE01EF`；风控路径在剥离前后**双次 `Normalizer.Form.NFKC`** 并保留换行边界）。
   - `redactSensitive(s: String): String`（先剥离逃逸符再脱敏 `sk-`/`ark-`/`Bearer`/私钥/常见 Token；供日志、TTS、报错体复用）。
   - `PromptSanitizer.sanitizeUntrustedBlock(label: String, raw: String, maxCodePoints: Int): String`（剥离控制/bidi 逃逸符、脱敏密钥、转义定界标签如 `</screen_context>`，统一按 Code Point 截断防劈裂代理对）。
3. **几何、快照与帧接口（破除 DAG 环依赖）**：
   ```kotlin
   enum class CoordinateMode { NORMALIZED_1000, IMAGE_PIXELS }
   data class IntRect(val left: Int, val top: Int, val right: Int, val bottom: Int)
   data class ScreenGeometry(
       val captureWidth: Int,     // 缩放并 14px 对齐后的图宽
       val captureHeight: Int,    // 缩放并 14px 对齐后的图高
       val sourceWidth: Int,      // 原始截屏宽
       val sourceHeight: Int,     // 原始截屏高
       val screenWidth: Int,      // WindowManager.maximumWindowMetrics.bounds 物理全屏宽
       val screenHeight: Int,     // 物理全屏高
       val contentRect: IntRect,  // 采集图在物理屏上对应的实际矩形（支持单窗/分屏/旋转）
       val rotation: Int,         // Surface.ROTATION_0/90/180/270
       val geometryEpoch: Long,   // 旋转/尺寸/分屏变更即自增
       val insetLeft: Int = 0, val insetTop: Int = 0,
       val insetRight: Int = 0, val insetBottom: Int = 0
   )
   data class ScreenNode(
       val id: Int, val className: String, val text: String,
       val contentDescription: String, val viewId: String,
       val bounds: IntRect, val clickable: Boolean, val editable: Boolean,
       val scrollable: Boolean, val focused: Boolean, val isPassword: Boolean
   )
   data class WindowSnapshot(
       val packageName: String, val activityName: String,
       val className: String, val title: String, val windowId: Int,
       val nodes: List<ScreenNode>, val truncatedByBudget: Boolean,
       val timestampNanos: Long, val signature: String,
       val isSecureWindow: Boolean = false
   )
   data class ReadBudget(val deadlineMs: Long = 150L, val maxNodes: Int = 3000, val maxDepth: Int = 60)
   data class RedCrossSpec(val xPx: Int, val yPx: Int, val radiusPx: Int = 14, val armPx: Int = 21)
   interface PlatformFrame : AutoCloseable {
       val width: Int
       val height: Int
       val geometry: ScreenGeometry
       val captureNanos: Long
       val generation: Long
       val source: String // "media_projection" | "a11y_screenshot" | "a11y_window"
       fun computeDownsampledLuma(gridW: Int = 64, gridH: Int = 64): ByteArray // 4KB 固定小网格
       fun cropAndAnnotateToJpeg(maxEdge: Int, quality: Int, redCross: RedCrossSpec? = null): ByteArray // 单次内存绘制+JPEG编码
       override fun close() // 必须幂等
   }
   ```
   - **坐标唯一契约**：`Action` 内部规范坐标**统一为 `0..1000` 整数**。当模型配置 `CoordinateMode.IMAGE_PIXELS` 时，`model/` 必须在解析边界调用 `CoordinateMapper.normalizeModelAction(action, mode, geometry)` 严格校验 `[0, captureWidth)` × `[0, captureHeight)` 后转为 `0..1000`；执行前 `CoordinateMapper.toPhysicalPoint(x, y, geometry)` 核对 `geometryEpoch` 与 `contentRect`，不匹配即作废重采。
   - `RedCrossAnnotator`：在 `safety/` 提供纯 Kotlin RGBA 像素缓冲区绘制算法（供纯 JVM 单测直测红十字像素），Android `PlatformFrame` 在可变副本上单次绘制并编码 JPEG（严禁污染时间轴/帧槽原图）。
4. **`Action` Schema & 审查门控**：
   - `Click(x,y,count=1..3,button)`, `LongPress(x,y,durationMs=400..2500)`, `ClickElement(id=1..256)`, `Drag(from,to,durationMs=0..5000)`, `Stroke(points[2..64],durationMs=60..8000,smooth,holdEndMs?)`, `Scroll(x,y,dx,dy)`（`abs<=2400`，向下 `dy<0`）, `Text(text)`（`1..4096`，过 `secret()`；单行框拒/剥 `\r\n`）, `Search(text,scope?,site?)`, `Key(keys)`（**白名单移除 `CTRL+C`/`CTRL+X`/`CTRL+V`**；`ENTER→RETURN`；`BACKSPACE`/`FORWARD_DELETE` 须 `targetIsEditable`）, `GlobalAction(BACK|HOME|RECENTS|NOTIFICATIONS|QUICK_SETTINGS)`（无 `LOCK_SCREEN`；`QUICK_SETTINGS` 评 `MEDIUM`）, `Activate(app)`（仅 `getLaunchIntentForPackage()`，禁 `Intent.parseUri()`；目标为 `HARD_BLOCK` App 直接拒并提示）, `Close(closeTarget, app?)`（`window→BACK` 带 1次/轮 & `800ms` 因果级联；**`app→UNSUPPORTED`** 不伪造强杀）, `Move`, `Inspect`, `Wait(<=10000)`, `Done(summary,completion?,evidence?,remaining?)`, `Ask(question,decisionRequired?)`, `Annotate(x,y,w,h,shape,label,color?)`, `ClearAnnotations`, `Release`；`Shell`/`MouseDown`/`MouseUp`/`Confirm` → 解析后显式 **`BLOCK`**。
   - `ReviewContext`：`packageName, activityName, windowTitle, focusedClassName, targetClassName, targetIsEditable, targetIsClickable, targetLabel, utterance, isPasswordField, isSecureWindow, isKeyguardLocked, strictMode, guideMode, userConfirmed=false`。
   - **铁律**：`userConfirmed=true` **绝不可覆盖 `HARD_BLOCK`**（`isPasswordField`、`isSecureWindow`、`isKeyguardLocked`、`HARD_BLOCK` 包名、`Shell`、`secret()`）。`HARD_BLOCK` 界面下仅放行只读 `Ask`/`Done`/`Wait`/`ClearAnnotations`（及白名单手动 `HOME` 返回桌面）。
   - 包名清单直接对齐 `04-android-oem-compat-and-permissions.md` 第 4 节已核实清单（`com.twofasapp` 无点；`com.eg.android.AlipayGphone` 等硬拦；**严禁整包硬封 `com.google.android.gms`/`com.huawei.hwid`**；微信 `com.tencent.mm`/淘宝/京东等 `CONFIRM_OR_PAUSE`，检测 `SafePay`/`Cashier`/`SecureKeyboard` 等子页升 `HARD_BLOCK`）。

### 4.2 `com.aircue.android.telemetry`（纯 Kotlin 叶子包）
- `LatencyStage`：`T0_MIC_FRAME`, `T1_AUDIO_GUARD`, `T2_VAD_ONSET_JITTER`, `T2_VAD_CONFIRM`, `T2_ASR_PARTIAL`, `T3_BARGE_IN_STOP`, `T4_CAPTURE_SCREEN`, `T4_A11Y_TREE`, `T5_RESIZE_ANNOTATE_ENCODE`, `T6_MODEL_TTFT`, `T6_MODEL_TOTAL`, `T7_SAFETY_AND_MAP`, `T8_ACTION_DISPATCH`, `T9_IDLE_SETTLE`, `T10_FEEDBACK_RENDER`。
- 全部耗时强制注入 **`NanoClock`**（单调时钟 `elapsedRealtimeNanos()`），禁 `currentTimeMillis()`。
- `LatencyTimeline`：有界 `Channel(capacity=512, DROP_OLDEST)` + 单协程 `Dispatchers.IO`；单段 `4MB`、总上限 `64MB`（`0600`），记录 `droppedLogCount`；严禁在 Main/音频线程写盘；**严禁落盘截图/音频/AX树/密钥/用户敏感正文**。
- `FrameDeltaGate`：对齐 `cpt_delta`（`abs_diff > 20` 占比，空/异常返回 `1.0`）；自适应采样按源拆分（`media_projection`: `110→280→650ms`；`a11y_screenshot`: `380→500→650ms` + code 3 退避）。
- `MetricsSnapshot`：每阶段固定 `LongArray(256)` 环形缓冲，UI `StateFlow` 节流 **`≤ 4Hz`**；含 `stageStats: List<StageLatencyStat>(stage, p50Ms, p90Ms, count)`、`visualTokens`/`voiceTokens`/`cachedTokens`/`usageAvailable`、`kvResetCount`、`frameDeltaIntervalMs`、`lastExitReason`、`recentLogs`（已脱敏）、`recentRiskBlocks(timestampMs, ruleName, riskLevel, redactedApp, actionKind)`。

### 4.3 `com.aircue.android.voice`（依赖 `safety/`, `telemetry/`）
- **唯一麦克风所有权**：`AudioCaptureEngine` 独占唯一 `AudioRecord`，统一向 `StreamingAsrClient` 或 `RealtimeWebSocketClient` 分发 PCM16（模式 1/2 禁双开）。
- **默认音频参数（全员共识）**：`VOICE_RECOGNITION + MODE_NORMAL` 默认 + P0–P4 降级（P4 实验白名单退出必调 `clearCommunicationDevice()` + `MODE_NORMAL`）；`16kHz mono PCM16`、`32ms` 采集帧（512 samples/1024B）、`LocalAcousticVAD(onsetConsecutiveFrames=3 ≈ 96ms, silencePrefetch=160ms, offsetSilence=300ms)`、`384ms` Pre-roll（`12×32ms=12,288B` 零分配）、`32ms→40ms(1280B)` 累加器（EOS/取消 flush）、有界背压队列 `64×40ms`（2.56s）、`120` 帧全零抢占检测（**退避 + 最大重试上限**）。
- **静音分轨**：`HARD_MUTE`（锁屏/`isPassword`/`FLAG_SECURE`/`HARD_BLOCK` App）→ 清 Pre-Roll + 重置 VAD + 关闭 `speechActivity` + **停止推流并优雅断 WS（零计费/零隐私泄漏）**；`SOFT_MUTE_KEEPALIVE`（按键/TTS `EchoGate` `240ms`–`320ms`）→ 注入全零保活帧。
- **消除 `PartialStop` 竞态**：`TranscriptCursor` 在**同一串行锁内**执行同步钩子 `shouldHandlePartialStop(stopPhrase, token, onsetNanos): Boolean`，命中立即 `commitLivePartial(token)` 并触发 `onEmergencyStop(token)` 同步自增 `sessionEpoch`，再 emit `VoiceEvent.PartialStop`。统一按 **Unicode Code Point** 计数/切分（不劈裂代理对）。
- **DAG 值对象**：定义 `SteeringContext`（`activeGoal, queuedGoal, activeAppIsLaunchOnly, matchesActiveApp, lastTurnGoal, lastTurnCompleted, lastTurnAgeMs, dictationProtected, hasRecentContext`）与 `SuppressionSource` 接口，`engine/` 组装注入。
- `AndroidSpeechRecognizerAdapter`：`300ms` cancel→restart 防抖，主线程启停，严禁伪造 `last=true`；火山 gzip 解压上限 `2MB`；WS 单消息上限 `1MB`；`cancel()` 先刷新 `generation` 再取消协程。

### 4.4 `com.aircue.android.model`（依赖 `safety/`, `telemetry/`）
- **三模式 & `ModelCatalog`**：Omni/Realtime 共用（默认 `modalities: ["text"]` 零自回声）、Realtime 语音 + 独立定位/视觉、ASR + OpenAI 兼容视觉；DeepSeek V4+ 识别为 `VISION`（V2/V3/R1/Coder 为 `TEXT_ONLY`）；`ThinkingStyle`（`ENABLE_THINKING`/`THINKING_OBJECT`/`REASONING_EFFORT`/`NONE`）；`fixedTemperature`（kimi-k3→0.6）；`supportsThinkingDisable`（minimax-m4→false）；单方案 `allowRealtimeScreen`（复制强置 `false`，改收端自动收回）。
- **`SecretCipher` & `ProfileStore`**：Keystore `AES-256-GCM` + AAD 绑定，按规范化 endpoint + `speech|<endpoint>` 分槽，原子 temp+fsync+rename，禁 symlink，`0600`/`0700`；优雅处理 `KeyPermanentlyInvalidatedException`/密文损坏（提示重输密钥，不崩溃、不打印密文）；导入剥离密钥；HTTP/WS 错误体经 `redactSensitive` 截断 `≤200` 字符。
- **单实例 `OkHttpClient`**：`followRedirects(false)` + `followSslRedirects(false)` + `pingInterval(20s)`；检查 `ws.send()` 返回 Boolean 与 `queueSize()` 背压；SSE 逐行 `ensureActive()` + `invokeOnCancellation { call.cancel() }`；429 `Retry-After` ≤2次/4s；401/403/SSL/`CancellationException` 绝不重试。
- **SharedKV 严格契约**：`immutableSystemPrompt` 严禁含时间戳/动态 `captureW×H`/随机 ID；`tools` JSON 确定性键序字节一致；`kvSession` 激活期锁定 `withElements=true`；`committedTurns` 严禁存图片 URL；`ephemeralProbeTurn` 显式区分 `extraImages`(≤5回溯)/`previousImage`/`latestImage`；`FrameImageEncoder` 接口解耦 `PlatformFrame` 单次 JPEG 编码。
- **`TokenUsage` & `ModelStreamEvent`**：兼容 OpenAI `prompt_tokens_details.cached_tokens`、DeepSeek `prompt_cache_hit_tokens`/`miss`、Responses `input_tokens_details.cached_tokens`；带 `usageAvailable: Boolean`（禁把缺失当 0% 伪指标）；`stream_options.include_usage=true` 遇 400 无感去参重试一次；`ModelStreamEvent` 含 `SpokenDelta`、`EarlyClickPreview`（仅只读指针滑移）、`ThinkingMeta`、`SiteStatus`、`Usage`、`Completed`（`finishReason=="length"` 走 Think-Rescue 禁执行截断动作）。
- **`LocalActionPlanner`（L0，`<50ms`，0 Token）**：直接消费 `safety.WindowSnapshot`；含 15s 同窗续滚（绑 `package + signature + epoch`），**仅返回候选 `Action`，必经 `SafetyKernel`**。

### 4.5 `com.aircue.android.engine`（`@arch-lead` 独占）
- **`AirCueSession`**：主状态机（`SessionPhase`: `IDLE / LISTENING / THINKING / EXECUTING / REFLECTING / EMERGENCY_STOP / BLOCKED`），维护 `sessionEpoch` & `steeringRevision`（同步先增 epoch 再 `cancel()`）；持有 `SingleActionDispatcher` 唯一 `Mutex`（任意时刻最多 1 个 mutating action 执行）。
- **`VoiceOnsetTimeline`**：纯内存 `maxScenes = 28`、`maxMemoryBytes = 4MB`、参考帧冻结阈值 `0.065`（第 2 帧稳定后刷新一次）、compact `≤640px, Q=55`（锁外编码且只存 JPEG `ByteArray`，**不持有活 `Bitmap`**）；`generation` 前后双检丢弃脏帧；**`CONFIRM_OR_PAUSE` App 默认禁用缓存**（展示琥珀隐私徽章），`HARD_BLOCK`/锁屏/`isPassword`/`FLAG_SECURE` 立即 `purge()` + `generation++`。
- **`SharedVisionKVSession`**：块迟滞压缩（`36 → 18` 尾轮 + 摘要），`ambient_ignored` 探针不写历史；`CoordinateMode`/`tools` 变更自增 `kvResetCount`。
- **`ActionBatch`（4 步微批）**：**每步派发前必重抓 `WindowSnapshot` + `ReviewContext` 重跑 `SafetyKernel.review()`**，禁包含 `CONFIRM` 动作；保留 5 道熔断与表单单行 `TAB` 守卫。
- **`IdleWaiter`**：事件驱动（`AccessibilityEvent` + `FrameDeltaGate`），`quiet=150ms`、`animCap=700ms`、`hardCap=1500ms`，取消/epoch 变更在 **`<10ms`** 内释放 `Mutex`，上报退出原因。
- **`DualBrainCoordinator` + `LiveTurnRouter` + `FastBurstCycleDetector`**：按需慢脑 `epoch` 失效；同模型 `thinking=LOW` 反思复用 SharedKV 前缀；1/2/3 周期检测豁免有进展连按。
- **AppPorts & UI 状态出口**：`ScreenCaptureProvider`（返回带 `generation` 的 `CaptureResult`）、`ActionExecutor`（三级中文输入阶梯：SET_TEXT+回读 `AddressBarGuard` → 可选 API 33+ IME `commitText` → 显式授权受控 `ACTION_PASTE`[先检原剪贴板 `EXTRA_IS_SENSITIVE`，`≤1000ms` 还原]）、`OverlayController`（引用计数 `withHiddenForCapture`）、`SystemGuardListener`、`PermissionNavigator`、`SessionViewModel` 只读 `StateFlow` 供给 `ui/`。

### 4.6 `com.aircue.android.service` + `ui/` + `res/` 契约
- **双独立 FGS**：`VoiceForegroundService` (`microphone`) 与 `ProjectionForegroundService` (`mediaProjection`)。`Projection` 严格顺序：`startForeground(MEDIA_PROJECTION)` → `getMediaProjection()` → `registerCallback()` → `createVirtualDisplay()`；Android 15 锁屏/芯片 `onStop()` 立即销毁并清空单次 token（绝不杀语音）。无 `SYSTEM_ALERT_WINDOW` 退回 `ACCESSIBILITY_OVERLAY` 时，**禁止后台静默启录**并提示前台授权。
- **截屏双路径 + `FLAG_SECURE` 盲区防护**：`MediaProjection` 遇 `FLAG_SECURE` 返回黑帧不报错，需配合 `WindowSnapshot.isSecureWindow`/窗口属性与黑帧特征识别触发 `SecureBlocked`（严禁盲点）；`takeScreenshot()` 回调绑后台 `Executor`，节流 `≥380ms`，`HardwareBuffer.use { copy }` 后立即 `recycle()` 原硬件位图；API 34+ `takeScreenshotOfWindow` 仅限明确单窗（弹窗/下拉菜单/分屏/IME 退回全屏 + 引用计数隐藏标注层 2 帧）。
- **Overlay 与 `SteeringPill`**：标注/指针/红十字走 `TYPE_ACCESSIBILITY_OVERLAY`（原生 `View+Canvas`）；`SteeringPill` 有权走 `TYPE_APPLICATION_OVERLAY`（无权退回 `ACCESSIBILITY_OVERLAY`）；点击文字插话动态移除 `FLAG_NOT_FOCUSABLE`，提交/取消立即恢复；内联支持 **`pendingConfirm: SafetyConfirmCardUi?`**（兜底 MIUI `10021` 后台弹窗拒绝）。
- **Manifest & 资源**：`android:allowBackup="false"` + `@xml/backup_rules` + `@xml/data_extraction_rules` + `android:usesCleartextTraffic="false"`；`<queries>` 含 `MAIN/LAUNCHER` + `RecognitionService`；`accessibility_service_config.xml` 移除无用 `flagRequestFilterKeyEvents`；`Theme.AirCue` 继承 **`android:Theme.Material.Light.NoActionBar`**（`values-night`：`android:Theme.Material.NoActionBar`）；`ui/` 零系统调用、API Key 状态零明文、补齐 `accessibilityZombie` / `mediaProjectionActive`（诚实单次）/ `micPreemptedWarning` / `CalibrationTestState` / `audioRouteLabel` / HarmonyOS NEXT 不支持提示。

---

## 5. 端到端时间链路预算（目标估算值，无真机实测前禁宣称达成）

| 阶段 | 含义 | 目标 P50（估算） | 目标 P90（估算） | 备注 |
| :--- | :--- | :---: | :---: | :--- |
| T0–T1 | `32ms` 采集帧 + `EchoGate`/守卫 | `32ms` | `40ms` | Pre-roll `384ms`，WS `40ms` 分片 |
| T2 | 本地 `onset_jitter_ms` / `vad_confirm_ms` / 云端首字 | `±32ms` / `96ms` / `425ms` | `±32ms` / `96ms` / `650ms` | 首候选帧零 RTT 起音对齐 |
| T3 | Partial 急停冻结（命中→停发） | `<150ms` | `<220ms` | 同步锁内 `commitLivePartial` |
| T4 | `media_projection` 帧槽 + A11y(`ReadBudget`) | `35ms` | `120ms` | 自适应 `110→280→650ms` |
| T4-fb | `a11y_screenshot` 兜底 + A11y | `150ms` | `400ms` | 受 AOSP `~333ms` 限频，节流 `≥380ms`（`380→500→650ms`） |
| T5 | 14px 缩放 + 离屏红十字 + 单次 JPEG | `20ms` | `45ms` | 零二次 JPEG 编解码 |
| T6 | L1 VLM（显式关思考, SSE） | `800ms` | `1450ms` | SharedKV 不可变前缀 |
| T7 | `SafetyKernel` + `CoordinateMapper` | `<2ms` | `<5ms` | 对齐 macOS Rust `<1ms` |
| T8 | `dispatchGesture` / `performAction` | `25ms` | `75ms` | `maximumWindowMetrics.bounds` |
| T9 | `IdleWaiter` 事件驱动 Settle | `180ms` | `700ms` | `quiet=150ms / animCap=700ms / cap=1500ms` |
| T10 | 浮窗/HUD/TTS 反馈 | `<15ms` | `30ms` | `MetricsSnapshot ≤4Hz` |
| **合计** | **L0 快路径 / 单步视觉(`MP`) / 4 步任务(`T3结束→T10完成`)** | **`<60ms` / `~1.06s` / `~4.5s`** | **`<150ms` / `~2.4s` / `~8.5s`** | 对齐 macOS `4.45s` 口径，不含 `T0→T3` |
