# 安卓版下载与配置

[返回 AirCue 首页](../README.md) · [快速上手](../README.md#快速上手)

> **版本说明**：最新预览版 **`android-v0.1.1-preview.1`** 已发布，源码位于 [`feat/android-aircue`](https://github.com/YuyanYYt/AirCue/tree/feat/android-aircue) 分支（commit `18bb30f`，30 套 314 项单测通过，Debug 签名预览包）；正式版 `android-v0.1.0`（commit `93cb507`，`debuggable=false`）继续保留作为稳定回退。macOS 正式版 `v0.7.1` 保持 GitHub `Latest`。

## 1. 下载链接与文件校验

| 项目 | 最新预览版 `android-v0.1.1-preview.1` | 正式版 `android-v0.1.0` |
| :--- | :--- | :--- |
| **发布页面** | [AirCue Android v0.1.1-preview.1](https://github.com/YuyanYYt/AirCue/releases/tag/android-v0.1.1-preview.1) | [AirCue Android v0.1.0](https://github.com/YuyanYYt/AirCue/releases/tag/android-v0.1.0) |
| **APK 直链下载** | [AirCue-Android-v0.1.1-preview.1.apk](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.1-preview.1/AirCue-Android-v0.1.1-preview.1.apk)（`30,882,587` 字节，约 `29.5 MB`） | [AirCue-Android-v0.1.0.apk](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.0/AirCue-Android-v0.1.0.apk)（`21,298,182` 字节，约 `20.3 MB`） |
| **SHA-256 校验文件** | [AirCue-Android-v0.1.1-preview.1.apk.sha256](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.1-preview.1/AirCue-Android-v0.1.1-preview.1.apk.sha256) | [AirCue-Android-v0.1.0.apk.sha256](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.0/AirCue-Android-v0.1.0.apk.sha256) |
| **APK SHA-256** | `e00db5bb300afaac29cc921cecf310b12a03268da0e81a4f3fd3e0f3a17c762e` | `5211dc4ff1a64b6518d08d729992c478ee191f59577f48162d2c70105f21668d` |
| **包信息** | `com.aircue.android` `0.1.0`（`versionCode=2`，Debug 预览包） | `com.aircue.android` `0.1.0`（`versionCode=2`，`debuggable=false`） |
| **系统要求** | **Android 11–16**（`minSdk=30`，`targetSdk=35`）；兼容 HarmonyOS 4.x / EMUI，**不支持** HarmonyOS NEXT 5.0+ | 同左 |

> `android-v0.1.1-preview.1` 主要更新：接入 GPT 订阅（SIWC OAuth 2.0 + PKCE + Keystore AES-256-GCM）与 `reasoning: {"effort": "none"}` / `service_tier: "priority"` / `respond_json` 解包；支持隐式意图主动应用路由（如导航到某地优先调起高德地图等）；修复切换模型互相覆盖与配置草稿清空；完成 10 板块对齐 macOS `v0.6.7` 核心修复（`Action.Done` 5 态、`planStep`/抓屏有限重试、`t4` 性能与真耗时拆分、`t2.asr_partial` 锚点、`earlyClause` 急停护栏、听写保护与 `ttsInterruptSeq`、动态音频路由、A16 崩溃防护、A09 剪贴板保护、悬浮窗避让软键盘、`DEFAULT_MAX_STEPS = 50`）。

## 2. 下载与安装方式

### 方式一：手机浏览器直接下载安装
1. 在手机浏览器点击上方 **[最新预览版 APK 直链下载](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.1-preview.1/AirCue-Android-v0.1.1-preview.1.apk)**（如访问慢，可先打开 [发布页面](https://github.com/YuyanYYt/AirCue/releases/tag/android-v0.1.1-preview.1) 下载；如需稳定 Release 包请下载表格右侧 `android-v0.1.0`）。
2. 下载完成后点击 APK 安装；若系统提示「未知来源应用」，请允许当前浏览器或文件管理器安装未知应用。
3. **Android 13+ 侧载无障碍灰置解锁（「受限制的设置」）**：
   1. 先前往「系统设置 → 无障碍 → 已下载的应用 → AirCue」，点一次灰色开关触发系统提示后点确定。
   2. 打开「应用信息 → AirCue」→ 右上角「⋮」→ **允许受限制的设置**，按提示通过指纹 / PIN 验证。
   3. 返回无障碍页面即可开启 AirCue 开关（部分国产 ROM 会弹出 10 秒风险确认倒计时，勾选后等待倒计时结束确认即可）。

### 方式二：电脑通过 `adb` 校验并安装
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

## 3. 权限配置与防掉线（保活）指南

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

### 防止无障碍服务每隔一段时间自动断开（重点）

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

## 4. 模型方案与坐标系配置

进入 **`模型方案`** 页配置接口，填写后点击 **保存并启用**。所有 API 密钥**仅写入、永不回显**，使用设备本地 **AES-256-GCM** 加密保存（不会上传第三方或写入日志）。

### 三种组合模式

| 模式 | 语音通道 | 视觉与定位 | 适用场景 |
| :--- | :--- | :--- | :--- |
| **`Omni / Realtime 共用`** | Realtime WS / WebRTC | 同一实时模型看屏执行 | 延迟最低，适合全双工语音操控 |
| **`Realtime 语音 + 独立视觉`** | Realtime WS / WebRTC 实时语音 | 独立 Chat / Responses / WS 视觉模型 | 实时打断体验 + 独立高清视觉模型 |
| **`ASR + 兼容视觉模型`** | 系统听写或自定义 ASR（HTTP / WS / WebRTC） | 任意 OpenAI 兼容视觉模型 | 兼容性最好，推荐初次配置先用此模式 |

### 内置预设与坐标系对照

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

## 5. 日常使用与悬浮胶囊说明

- **`控制台` 快捷开关**：
  - **`引导标注：只标不点 / 关`**：仅在屏幕叠加透明提示标注，不代点。
  - **`悬浮控制条：开 / 关`**：手动显示或隐藏桌面悬浮胶囊。
  - **`静音：开 / 关`**：一键关闭/恢复语音播报（持久化保存），静音后仍正常执行任务并在悬浮胶囊显示文字回复。
  - **`清标注`**：当屏幕存在引导标注时一键清除。
- **超紧凑悬浮胶囊**（默认停靠右上角顶部留白区域，可自由拖动调整位置）：
  - 单行布局：`8dp` 状态圆点 + 单行气泡回复 + 单颗操作按钮。
  - 任务执行中按钮显示红色 **`终止`**（随时急停）；空闲时按钮显示 **`收起`**（仅隐藏悬浮窗，**不杀进程、不断开无障碍服务**）。需要时回 `控制台` 重新打开 `悬浮控制条` 即可。

## 6. 已知限制与安全边界

- **系统级隐藏悬浮窗**：Android 12+ 在部分敏感系统页面（如「设置」子页面）会由系统强制隐藏非系统悬浮窗（`mForceHideNonSystemOverlayWindow`），退出该子页后自动恢复显示。
- **隐私与敏感页面保护**：进入银行、支付、密码管理器、锁屏或 `FLAG_SECURE` 页面时默认自动硬静音、拦截操作并清空画面缓存；跨换行或常见格式的 API 密钥在动作与文本校验层会被拦截。
- **非 Root 限制**：无法像 macOS 一样强制停止（`force-stop`）其他第三方应用；`close` 仅支持返回桌面/关闭当前界面层。
- **开源个人分发签名**：`v0.1.0` 沿用与 `preview.2` 相同的个人分发签名证书（非商业应用商店证书），可无缝覆盖 `preview.2` 升级；未来若切换为商业商店发布证书，需卸载旧包重装。

## 架构概览

### Android 移动端（`feat/android-aircue` 分支）

| 模块 | 实现 | 职责 |
| :--- | :--- | :--- |
| **原生界面与浮窗** | Kotlin · Jetpack Compose · `OverlayManager` | 四页控制台（`控制台`/`模型方案`/`权限`/`诊断`）、穿透标注与超紧凑悬浮胶囊 |
| **无障碍与截屏采集** | `AccessibilityService` · `MediaProjection` | 控件树读取、手势点击/滑动/输入执行、按需屏幕共享与低频无障碍截屏兜底 |
| **语音与多模型层** | `EchoAwareTtsManager` · WS / HTTP SSE | 持久化静音门控、三种模型组合、6 个内置预设与双坐标系转换 |
| **安全与本地加密** | `ActionValidator` · `TextSecurity` · `AES-256-GCM` | 敏感页硬静音拦截、跨换行密钥检测与仅写入式本机密钥加密槽 |

## 源码构建

### Android 移动端（`feat/android-aircue` 分支）

环境要求：**JDK 21**、**Android SDK（`compileSdk=35` / `build-tools 35.0.0`）**、Gradle 8.9（或内置 `./gradlew`）。

```bash
git checkout feat/android-aircue
cd android

# 自动运行单元测试、Kotlin 编译、lintDebug、assembleDebug 与 APK 签名校验
./verify.sh
```
