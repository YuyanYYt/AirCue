# CptDive × Skydive 完整架构与工程优化开发文档

> **文档定位**：本开发文档面向后续代码实施者，完整融合以下四份输入：
> 1. **原版 `Skydive.app`（`com.openai.sky.dive`，build `26.1217.1002610`，arm64）与 `SkydiveHelper.app`（`com.openai.sky.dive.agent`）逆向分析报告**；
> 2. **Skydive 1:1 复刻方案、逐模块 Swift 架构、macOS 原生集成与 OS 交互规范**；
> 3. **当前工作区 `CptDive`（v0.1.9）全量代码逐行审计结果**；
> 4. **本机模型与流式语音实测基准（`.build/*.jsonl`）**。
>
> **基线安全说明**：原 untouched GPT 基线已完整备份于 `backups/gpt-original/`（含 `Sources/`、`Core/`、`Tests/`、`dist/CptDive.app` 等），当前 `Sources/` 保持零改动基线状态。

---

## 目录

1. [项目现状与头号严重缺陷根因剖析（连续说两句话打断不了、执行两遍）](#1-项目现状与头号严重缺陷根因剖析)
2. [整体目标架构：从“串行队列步进版”升级为“Skydive 准实时闭环”](#2-整体目标架构)
3. [核心专题一：全双工语音、高优先级 Barge-In 与 Steering（方向盘打断）](#3-核心专题一全双工语音高优先级-barge-in-与-steering)
4. [核心专题二：正则边界治理（原版二进制证据 vs CptDive 35 处正则全景清查）](#4-核心专题二正则边界治理)
5. [核心专题三：模型选型、本机实测数据与 L0/L1/L2 三级分层路由](#5-核心专题三模型选型本机实测数据与三级分层路由)
6. [核心专题四：执行与确定性核验层（用确定性 Gate 替代模型长思考）](#6-核心专题四执行与确定性核验层)
7. [核心专题五：macOS 原生工作台、快捷键、系统级交互与标注模式](#7-核心专题五macos-原生工作台快捷键系统级交互与标注模式)
8. [核心专题六：本地存储、上下文压缩、传输演进与“不可照抄”边界](#8-核心专题六本地存储上下文压缩传输演进与边界)
9. [分阶段实施路线（P0–P3）与逐文件改动蓝图](#9-分阶段实施路线与逐文件改动蓝图)
10. [自动化测试与验收矩阵（含防回归约束）](#10-自动化测试与验收矩阵)

---

## 1. 项目现状与头号严重缺陷根因剖析

### 1.1 当前已具备的优秀基础（保留并放大）

通过全量审计 `Sources/` 与 `Core/`，现有 `CptDive` 已经搭好了非常扎实的地基，实施时**切勿推倒重来**：
- **Rust 强校验边界（`Core/src/lib.rs`）**：动作 JSON 走 `serde` 严格枚举反序列化（`#[serde(deny_unknown_fields)]`）+ `CompatibleCall` 安全修复 + 坐标 0..1000 映射（`cpt_map`）+ 帧亮度差异（`cpt_delta`）+ 按键白名单 + `LocalReview` 策略。**动作解析本身不靠正则，与原版 Skydive 完全一致。**
- **双路感知并行（`Sources/Desktop.swift`、`Sources/WindowFrames.swift`、`Sources/Accessibility.swift`）**：`ScreenCaptureKit` 窗口级单帧截图与 `AXInspector` 控件树并行采集，含 `IsSecureEventInputEnabled()` 与安全输入框拦截、窗口遮挡检测（`NSWindow.windowNumber(at:)`）及独立虚拟光标避让（`OverlayPlacement.swift`）。
- **三路流式语音协议（`Sources/BailianSpeech.swift`、`Sources/ArkSpeech.swift`、`Sources/Voice.swift`）**：已打通百炼 `qwen-audio-3.1-asr-flash-streaming`、`fun-asr-realtime`、火山 `volc.seedasr.sauc.duration` 与系统听写。
- **确定性核验门禁（`Sources/Domain.swift` `ProgressGuard` & `Observation.matches/rebound`）**：支持点击前后局部 patch 对比、控件重排重绑定、防重复发送/防重复点击。

### 1.2 头号严重 Bug 根因剖析：「连续说了两句话，打断不了，会执行两遍」

经逐行追踪 `Voice.swift` → `BailianSpeech.swift` → `SpeechCommands.swift` → `Session.swift` → `Hotkeys.swift` → `Application.swift`，该现象不是单一 Bug，而是 **5 个叠加的架构与代码级根因** 共同导致：

#### 根因 1（最核心）：`Session.receivedSpeech()` 采用“盲目排队”而非原版 Skydive 的“Steering 打断改向”
- **位置**：`Sources/Session.swift` L335–L380，`Sources/SpeechCommands.swift` L6–L33。
- **现象链路**：
  1. 用户说出第一句（如 `"搜索林俊杰"` 或 `"输入恩"`），`Session` 进入 `busy = true`，正在执行观察/模型请求。
  2. 用户紧接着说出第二句（无论是**改口** `"搜索周杰伦"`、**纠正** `"加口字旁的嗯"`、**喊停** `"停一下"` / `"算了"`，还是看反应慢**重复说了一遍** `"帮我搜索林俊杰"`）。
  3. `reviseSpeech()` 调用 `SpeechRevision.parse()`，但 `SpeechRevision` 仅硬编码匹配极少数前缀（`"取消上一条"`、`"不对..."`、以及**仅当前一条是 `SearchCommand` 时**才生效的 `"改成..."`）。
  4. **结果**：
     - 说 `"停"` / `"停一下"` / `"别动"` / `"算了"` / `"取消"`：既不被 `SpeechRevision` 识别，还因为不在 `SpeechCommands.isInstruction()` 白名单中被直接丢弃（`asr.ignored`），**完全打断不了**。
     - 说 `"加口字旁的嗯"` / `"不是那个，点右边"` / `"改成七点"`：被 `isInstruction()` 丢弃，或者落入 `backlog.append(phrase)`。
     - 说第二条新指令或重复指令：`backlog.append(phrase)` 直接排队，`advanceSpeech()` 因 `guard listening, !busy` 直接返回。**第一句完整跑完后，`finish()` 异步拉起第二句，且 `begin()` 清空了所有历史上下文，导致从头再执行一遍（执行两遍或重复动作）！**
- **额外竞态（`Session.swift` L368–L376）**：即使命中了 `reviseSpeech()`，`finish(..., keepListening: true)` 在 `backlog.append(updated)` 之前被调用，`finish()` 内部会 `Task.yield()` 调度一个 `nextQueued` 去调 `advanceSpeech()`，而 `receivedSpeech()` 末尾又同步调一次 `advanceSpeech()`，并且 `attempt = UUID()` 放在 `finish()` 之后才更新。

#### 根因 2：`TranscriptCursor` 与 `BailianSpeech` 存在 4 处流式游标重复派发 / 丢尾缺陷
- **位置**：`Sources/BailianSpeech.swift` L114，`Sources/Voice.swift` L7–L73、L166、L270–L277。
- **缺陷 2a（`begin_time` 漂移清空 `committed`）**：`BailianSpeech.swift:114` 在无 `sentence_id` 时回退到 `begin_time`。流式精修期间 `begin_time` 经常前后抖动 10–150ms；一旦数值变大，`TranscriptCursor` 判定 `currentSentence != n`，**直接清空 `committed = ""`**，如果该句此前已经 early-dispatch 过子句，**整句会被重复派发第二遍**！
- **缺陷 2b（ASR 二遍精修导致严格前缀匹配失败）**：`Voice.swift:17-29` 的 `uncommitted()` 强依赖 `normalized.hasPrefix(committed)`。当开启火山 `enable_nonstream: true` 或千问句末上下文刷新时，模型经常微调已提前派发前缀中的 1–2 个字（如 `"搜一下林俊杰"` 精修为 `"搜索林俊杰"`，或 `"打开备忘录"` 精修为 `"打开了备忘录"`）。此时 `hasPrefix` 立即返回 `false`，导致游标失步或后半句被静默丢弃。
- **缺陷 2c（Early-dispatch 误切纠错前缀与口吃重复）**：`Voice.swift:61-70` 的 `splitter` 正则会在 `，打开` 处提前切分。当用户说 `"说错了，打开备忘录"` 时，`"说错了"` 满 3 字会被提前单独派发，把纠错标记和真正指令生生拆开；当用户口吃 `"打开浏览器，打开浏览器搜索春天"` 时，前半段提前派发后又会执行整句，造成重复执行。
- **缺陷 2d（Apple 听写 `appleSettle` 伪造 `last: true`）**：`Voice.swift:275` 在 900ms 静音后把未结束的 Apple 听写包伪造成 `last: true` 送入 `consume()`，而没有使用 `TranscriptCursor.update` 已经预留的 `settled: Bool` 参数；随后系统真正的 `isFinal` 或续说修正到达时容易与 `renew()` 冲突重放。

#### 根因 3：`VoiceInput.onPartial` 仅刷新 HUD 文案，没有 Partial 级高优先级 Barge-In
- **位置**：`Sources/Voice.swift` L286，`Sources/Session.swift` L173。
- 当前音频端到端静音断句窗口为 500–520ms（`max_sentence_silence: 500` / `end_window_size: 520`）。当模型正在执行或准备点击时，用户喊出 `"停一下"` / `"别点"` / `"别发"`，必须干等半秒静音+封句后才能到达 `Session`，此时误点击往往已经发出去。

#### 根因 4：缺少运行期全局 `Esc` 急停热键、Launcher 禁止运行期 Steering、缺少 OS 锁屏/休眠保护
- **位置**：`Sources/Hotkeys.swift`，`Sources/Application.swift` L215–L225，`Sources/Session.swift` L193–L221。
- `Hotkeys.swift` 仅注册了 `⌥ Space` 和 `⌃⌥ Space`，**没有任何全局 `Esc` 急停热键（原版 `escapeHotKey`）**。
- `Application.swift:217` 写死了 `guard !state.busy else { displayStatus(); return }`，**任务运行时连文字指令条（Launcher）都打不开**，彻底堵死了原版的 `Commands interrupted for launcher steering`；且关闭 Launcher 时未将焦点归还给 `priorApp`。
- `Session.install()` 仅监听前台 App 切换，未监听锁屏（`com.apple.screenIsLocked`）、屏保、系统/屏幕休眠（`willSleepNotification` / `screensDidSleepNotification`）。

#### 根因 5：缺少任务级去重（Dedup）与跨回合会话记忆（Session Context）
- **位置**：`Sources/Session.swift` L346–L350、L458、L796。
- 目前 `Session` 仅对 `PlaybackIntent.isFirst` 做了合并，对普通重复语音指令（例如用户见 1 秒没反应又说了一遍 `"帮我打开浏览器搜春天"`）完全没有归一化去重。
- 每次 `begin()` 都会把 `history` 重置为空数组，新回合完全不知道上一秒刚执行了什么（导致 `"输入恩"` → `"加口字旁的嗯"` 这类原版典型 steering 根本无法工作）。

---

## 2. 整体目标架构

对标原版 `Skydive.app` 逆向证据（第 1–5 部分），`CptDive` 的升级主线可浓缩为一句话：**用“全双工可打断语音 + L0/L1/L2 分层路由 + 确定性 Gate + 原生工作台”替代“串行队列 + 大正则滤句 + 纯步进 VLM”**。

```mermaid
flowchart TD
    subgraph Input["1. 全双工输入与急停层 (Full-Duplex & Barge-In)"]
        Mic["麦克风 AVAudioEngine 16k PCM"] --> ASR["流式 ASR WebSocket (百炼 / 豆包)"]
        ASR -->|"Partial 未提交尾部"| BargeIn["高优先级 Barge-In 急停 (<200ms)"]
        ASR -->|"稳定分句 (容错游标)"| Steering["Steering 调度器 (停止 / 去重 / 打断改向 / 显式续接)"]
        Esc["全局动态 Esc 热键 (仅 busy 时注册)"] -->|"escape_interruption"| Interrupt["立即取消 in-flight 任务"]
        Launcher["非激活 Launcher 面板 (支持运行中唤起)"] -->|"launcher steering"| Steering
        OSGuard["OS 生命周期守卫 (锁屏/休眠/屏保)"] --> Interrupt
    end

    subgraph Route["2. 三级分层感知与路由层 (尽量少调视觉模型)"]
        Steering --> L0["L0 本地零延迟直达 (<50ms, 0 Token)\n打开/切换/关闭/滚动/媒体/唯一精确按钮/查找"]
        Steering -->|"需视觉判断"| Capture["并行采集: ScreenCaptureKit 窗口帧 + AX 控件树"]
        Capture --> FrameGate["帧变化检测 / 局部区域 / 安全输入守卫"]
        FrameGate --> L1["L1 主力极速视觉模型 (~0.8s/步)\nqwen4-35b-a3b (JSON + 关闭思考) / 豆包 Mini"]
        L1 -->|"连续2步无变化 / 歧义 / 复杂规划"| L2["L2 精细兜底模型\nqwen4-max / doubao-seed-2.1-lite"]
    end

    subgraph Gate["3. 确定性执行与核验层 (Deterministic Gate)"]
        L1 --> Schema["Rust Core 强 Schema 校验 (serde, 无业务正则)"]
        L2 --> Schema
        Schema --> Safety["风险分级 & Auto-Review 审查"]
        Safety --> Exec["执行器: 优先 AXPress/AXFocused → 降级 CGEvent\n短静默期 + 1-2ms Unicode 快速输入"]
        Exec --> Verify["状态核验 Gate: 窗口/焦点/局部 Patch/读回校验"]
        Verify -->|"未完成 & 未被打断"| Capture
        Verify -->|"写入已实际生效步骤"| Memory["Steering 短期上下文 + SQLite WAL"]
    end

    subgraph Feedback["4. 视觉反馈与工作台层"]
        Exec --> Cursor["虚拟光标 Overlay (60-120fps 贝塞尔补帧 + 点击涟漪)"]
        L1 -.->|"教学/引导模式 (零风险)"| Annotate["透明画布标注层 (画框/圈选/箭头/文字提示)"]
    end
```

---

## 3. 核心专题一：全双工语音、高优先级 Barge-In 与 Steering

### 3.1 原版 Skydive 原理依据

原版二进制证据明确揭示了 Skydive 的语音操控不是“队列批处理”，而是**全双工连续监听 + 随时打方向盘（Steering）**：
- **双向持续流（Bidi Voice）**：指标 `bidi_listening_ms`、`bidi_voice_ms`、`bidi_user_stop_count`、`speech_to_first_frame_ms`、`speech_to_first_action_ms`；本地 `MicrophoneMeter.SpeechEnvelope` 只做包络/电平与计时，持续推流不中断。
- **打断与方向盘（Steering）**：符号与指标 `SessionSteering`、`steeringRevision`、`steering_interruption_count`、`escape_interruption_count`、`UserInputInterruption`、`Blocked or interrupted by user input.`、`Commands interrupted for launcher steering.`、`input.text.append`。
- **原版提示词核心原则（第 4.4 / 4.5 节）**：
  > `Continue the unfinished tasks silently using the new picture. The display changed, and earlier actions may already have taken effect. Verify their effects before repeating an action and use only current coordinates.`
- **典型场景「口字旁的嗯」**：
  - 用户说 `en` → ASR 识别为 `"恩"` → 原样进入对话与执行记录（不做同音字硬替换）；
  - 用户紧接着说 `"加口字旁的嗯"` → 触发 **Steering**（`steeringRevision++`，打断当前未完成动作）→ 模型同时看到：
    1. `[先前指令] 输入恩` + `[已实际生效] 输入「恩」`；
    2. `[最新用户插话（最高优先级）] 加口字旁的嗯`；
    3. 最新窗口截图。
  - 模型直接凭语言理解算出目标字为 `"嗯"`，在当前屏幕上退格修正或直接输入 `"嗯"`，无需任何偏旁正则或词典表。

### 3.2 四层全双工打断机制设计（直接落地到 `CptDive`）

#### 层级 1：ASR Partial 级即时急停（< 200ms 响应）
- 在 `VoiceInput` 新增回调 `onUncommittedPartial: ((String) -> Void)?` 以及方法 `commitLivePartial()`。
- 当 `Session` 处于 `busy || !backlog.isEmpty` 时，`handlePartialSpeech(tail)` 检测未提交尾部是否命中明确停止词集合（**短语精确匹配，禁止大正则，且排除引号/听写正文内**）：
  - **Partial 急停词（2 字以上无歧义）**：`停下 / 停一下 / 停止 / 停止操作 / 先停 / 先停一下 / 别动 / 别点 / 别点了 / 别发 / 别发了 / 别做了 / 先别动 / 先别点 / 不要了 / 不用了 / 算了 / 取消操作 / 取消任务 / 取消上一条 / 等一下 / 先等一下 / stop / cancel`。
  - **Final 急停词**：在 Partial 集合基础上增加单字 `"停"`、`"取消"`、`"等等"`、`"先别"`。
- **防重复触发关键点**：Partial 触发急停后，**立刻调用 `voice.commitLivePartial()`** 将 `TranscriptCursor.committed` 推进到当前位置；这样 500ms 后 ASR 封句发来同一个 `"停一下"` 时，游标直接跳过，绝不会二次触发；且如果用户连着说 `"停一下，打开备忘录"`，封句后只会干净吐出 `"打开备忘录"`！

#### 层级 2：动态全局 `Esc` 急停热键（`escapeHotKey`）
- 在 `GlobalHotkeys` 中新增 `setEscapeStop(enabled: Bool)`，使用 Carbon `RegisterEventHotKey(UInt32(kVK_Escape), 0, ...)`：
  - **仅当 `busy == true || pending != nil`（且非纯练习模式）时动态武装**；任务结束/取消瞬间立刻 `UnregisterEventHotKey`，保证空闲时其他 App（Vim、浏览器、弹窗）正常使用 `Esc`。
  - **防自杀锁**：当模型自己需要向目标 App 发送 `{"kind":"key","keys":["ESC"]}` 时，派发前临时 `setEscapeStop(enabled: false)`，派发完成后在 `defer` 中重新武装。
  - 触发时记录 `escapeInterruptions += 1` 与 Timeline `escape.interrupt`，立即取消任务并交还控制权。

#### 层级 3：`SpeechDecision` 调度状态机（终结“连续说两句执行两遍”）
当 `busy || !backlog.isEmpty` 时，新到达的一条完整语音短句（仅针对新话语的第 0 句；同一句话内部拆出的后续子句按原顺序入队，不得互相打断）必须经过确定性决策函数 `SpeechSteering.classify(...)` 判定为四类之一：

| 判定结果 | 触发条件 | 执行行为 |
| :--- | :--- | :--- |
| **`.stop`** | 命中 `SpeechBargeIn.isStop(phrase, partial: false)` 或 `SpeechRevision == .cancel` | 立即取消 `task`、清空 `backlog`、记录 `voice.stop_cmd`，**保持麦克风开启**等待下一句 |
| **`.duplicate`** | 与 `activeGoal`（当队列为空）或 `backlog.last` 归一化指纹一致（排除可重复手势如 `"往下滑"`、`"暂停"`）；或空闲态距上一次同指令结束 `< 4.5s` | 直接丢弃，记录 `voice.dedup`，**绝不执行第二遍** |
| **`.queue`** | 仅两种白名单情况允许顺序排队：<br>1. **显式续接词开头**（`然后 / 接着 / 接下来 / 之后 / 完了 / 再打开 / 再切换 / 再搜索 / 再点 / 再输入 / 再关闭 / 再退出 / 并且`，且非纠错词）；<br>2. 当前仅在做**纯启动应用**（`activeTarget.onlyLaunch(activeGoal) == true`），且第二句是在该应用内操作（未切换其他 App、非纠错），例如 `"打开浏览器"` [停顿] `"搜索春天"` | 追加到 `backlog` 顺序执行，不打断正在启动的窗口 |
| **`.steer(newGoal)`** | **其余所有运行中插话**（改口、换词、纠偏如 `"加口字旁的嗯"`、临时换目标 App、修正上一步等） | **立刻执行 Steering 切换**（见下述原子流程） |

**Steering 原子切换流程（彻底消除 `reviseSpeech` 竞态）**：
1. 取消 `nextQueued?.cancel(); nextQueued = nil`。
2. 仅将本次运行中**真正已派发到系统的动作列表 `currentExecuted`**（未派发的思维中步骤不计入）打包成 `TurnSummary`，压入滑动窗口 `recentTurns`（保留最近 4–6 条，45 秒有效）。
3. `steeringRevision += 1`、`steeringInterruptions += 1`。
4. **先刷新 `attempt = UUID()`**，再 `task?.cancel()`（彻底杜绝被取消任务在 `catch is CancellationError` 里二次调用 `finish`）。
5. 清空过期的 `backlog` / `speechTimes`。
6. 调用 `finish(.stopped, ..., keepListening: true, scheduleNext: false)`（**新增 `scheduleNext` 参数**，禁止 `finish()` 另起异步 `nextQueued` 抢跑）。
7. 将 `steered` 入队并统一在 `receivedSpeech()` 末尾调用一次 `advanceSpeech()`。

#### 层级 4：ASR 游标容错与抗重放修复（`Voice.swift` & `BailianSpeech.swift`）
1. **`SpeechPacket` 标记 ID 来源**：新增 `sentenceIDIsTimestamp: Bool = false`。在 `BailianSpeech.swift:114` 区分服务端给的是显式 `sentence_id` 还是回退的 `begin_time`。
2. **`begin_time` 抖动容忍**：当 `sentenceIDIsTimestamp == true` 且当前句尚未 `sentenceEnded` 时，`abs(n - current) <= 350ms` 视为同一句，**禁止清空 `committed`**；封句后对 `n <= done + 250` 且归一化文本相同的迟到包直接丢弃。
3. **二遍精修锚点对齐**：在 `TranscriptCursor.uncommitted()` 中，若 `normalized.hasPrefix(committed)` 失败但 `committed` 非空：
   - 若 `committed.hasPrefix(normalized)`，说明只是尾部微调删字，返回 `nil`（不重放）；
   - 否则取 `committed` 尾部 2–3 字作为锚点，在 `committed.count - 2 ... committed.count + 3` 窗口内对齐截断，只吐出真正新增的尾部，**既不重放前缀、也不丢弃后半句**。
4. **修复 `appleSettle`**：`Voice.swift:275` 改为 `consume(SpeechPacket(text: text, parts: [], last: false), settled: true, session: session)`，不再伪造 `last: true`。
5. **修复 Early-Dispatch 误切**：`Voice.swift:64` 增加保护——禁止把纠错/否定/停止前缀（`不对 / 不是 / 说错 / 不要 / 不用 / 别 / 取消 / 算了 / 停 / 改成 / 换成 / 纠正`）作为独立子句提前切出，并禁止在后半段以相同前缀重复（口吃重说）时提前派发。

#### 附：上下文感知防误过滤（解决 `"加口字旁的嗯"` 被 `isInstruction` 丢弃）
- 当 `hasContext == true`（`busy || !backlog.isEmpty || 距上一条语音结束 < 20s`）时，`SpeechCommands.accept(..., hasContext: hasContext)` 对包含纠偏/字形/空间/修正线索（如 `字旁 / 偏旁 / 部首 / 同音 / 写成 / 打成 / 左边 / 右边 / 不是 / 不对 / 改 / 换 / 删 / 加`）或停止词的短句（≤ 48 字）**一律放行**；同时普通长旁白（如测试里的 `"这一集的话大家可能都看过了"`）仍被过滤。
- 新回合启动时，将 `recentTurns` 压缩为 `[会话上下文]` 注入 `history`（作为 `最近动作与反馈` 传给模型），模型自然完成上下文承接与纠错。

---

## 4. 核心专题二：正则边界治理

### 4.1 原版 Skydive 二进制逆向证据（设计哲学）

对 `Skydive.app` 主二进制静态分析确认，原版**严守正则边界**：
- **全部 6 个 Swift Regex 字面量（`#/…/#`）与 6 条字符串锚定正则，100% 仅用于数据格式校验（Validation）与简单词法切分**：
  - 会话/录制 ID：`#/(?:rtc|live)_[a-zA-Z0-9_-]{1,128}/#`
  - 时间/序号标识：`#/([0-9]+):([0-9]+):([0-9]+)(?:\.[0-9]{1,3}(?<extraFraction>[0-9]+)?)?/#`
  - 通用标识符：`#/[A-Za-z0-9][A-Za-z0-9._:-]{0,255}/#`、`^[A-Za-z0-9_-]+$`
  - ModelSpeed key slug：`#/[a-z0-9][a-z0-9_-]{0,63}/#`
  - 文件名/笔记相对路径：`#/[a-zA-Z0-9._-]{1,64}/#`、`#/[a-zA-Z0-9._/-]{1,256}/#`
  - 历史 VFS 路径：`^session[1-9][0-9]{0,18}/window(0|[1-9][0-9]{0,18})/item[0-9]{6}\z`
  - 标签/名字与表单数字：`\A\p{L}[\p{L}\p{M} '...-]{0,31}\z`、`^(?:[0-9]+|[0-9]{1,3}(?:,[0-9]{3})+)(?:\.[0-9]{1,2})?$`、`^[0-9]+,[0-9]{1,2}$`
  - Launcher 词法切分：`(?:…)(?=\s|$)[ \t]*`
- **模型动作与绘图命令绝不靠正则解析**：
  - 模型动作走结构化 JSON Tool Call / `Codable` 解码 + 强枚举/范围校验（`x/y ∈ 0..1000`、`dx/dy` 整数像素）。
  - 绘图/文本指令（`move X,Y [SPEED]`、`line X1,Y1,X2,Y2`、`circle CX,CY,R`、`label X,Y : TEXT`、`confirm MILLISECONDS X,Y`）走**手写 Tokenizer + 逐字段校验器**。
  - **自然语言指令理解、口语纠错、同音字/偏旁修正、多步拆解，全部交给模型上下文与 Steering，不用巨型中文正则去穷举用户怎么说话！**

### 4.2 `CptDive` 现有 35 处正则全景清查与处置策略

经 `grep` 全量扫描，当前 `Sources/` 共存在 **35 处正则调用**，按性质分为 **三类** 给出明确处置方案：

| 类别 | 数量 | 文件与位置 | 具体用途 | 处置策略 |
| :--- | :---: | :--- | :--- | :--- |
| **A 类：合规的格式/安全/脱敏校验正则** | **6 处** | • `BailianSpeech.swift:48, 104`<br>• `Domain.swift:25`<br>• `Accessibility.swift:433`<br>• `Search.swift:18, 239` | 百炼业务空间 Host 白名单、错误码字符集、密钥/密码脱敏、DOM search role 词边界、禁止 URL scheme 当纯搜索词 | **保留**（与原版正则用途完全一致；后续可统一收敛为静态预编译常量，避免每次调用重复编译 `NSRegularExpression`） |
| **B 类：可收敛为“轻量 Tokenizer / 有限状态机”的结构化规则** | **13 处** | • `DirectCommands.swift:16, 41, 95, 100, 103, 109`<br>• `VisualSearch.swift:20`<br>• `Search.swift:51, 86, 91, 93, 106` | 明确单步本地快路径（上下左右滑、暂停/播放、窗口按钮保护、序数“第 N 个”、OCR 汉字间空格清理、时长格式 `mm:ss`） | **保留 L0 快路径能力，逐步去正则化**：改为短词表扫描/轻量前缀 Tokenizer（O(n) 零回溯，易于维护与单测），**且绝不拦截歧义表达**（不确定一律透传给视觉模型） |
| **C 类：过度拟合中文口语、会与 LLM/Steering 打架的高风险正则** | **16 处** | • `SpeechCommands.swift:46, 63, 84, 123, 148`<br>• `SpokenPrefix.swift:17, 20, 23, 32, 35`<br>• `CommandPlan.swift:17, 22`<br>• `Voice.swift:62`<br>• `Search.swift:108, 109, 127, 130, 182, 187, 188, 189` | 穷举中文客套/序号前缀改写、用正则拆句、用正则把 `"一首X的歌"` / `"X的《Y》"` / `"《Y》这部电影"` 改写为搜索词、在 partial 里强行正则切分 | **重点治理（降权 + 瘦身）**：<br>1. **禁止增生新口语正则**（以后遇到新的自然语言表达如 `"加口字旁的嗯"`、`"帮我点右下角灰色的那个"`，一律靠 Steering 上下文 + VLM 理解，不再往正则里塞新模式）；<br>2. **P0 阶段先加安全护栏并保留回归测试通过**：`Voice.swift:62` 禁止切分纠错/否定前缀；`SpeechCommands.swift` 在 `hasContext` 时不被 `isInstruction` 误杀；<br>3. **P1–P2 阶段逐步收缩**：把 `CommandPlan` 的跨句正则拆分与 `SearchCommand` 的语义重写下沉为纯显式边界 Tokenizer（只处理最确定的“打开 App”与“关闭 App”，复杂自然语言原样交由模型决策） |

### 4.3 工程红线（写入代码审查规范）
1. **模型动作解析零正则**：所有模型输出（包括未来新增的 `annotate` / `highlight` 绘图标注动作）必须走 `Codable` / Rust `serde` + 强字段校验或手写词法 Tokenizer。
2. **严禁对用户口语做有损“纠错改写”**：ASR 原文必须原样保留进对话/Steering 上下文（原版第 4.5 节原则），不要用正则猜用户是不是说错了字。
3. **所有保留的校验正则必须静态编译并锚定长度上限**（防止 ReDoS 与热路径反复编译开销）。

---

## 5. 核心专题三：模型选型、本机实测数据与三级分层路由

### 5.1 现有可用模型全景与本机实测基准

结合用户手头模型与本机 `.build/*.jsonl` 真实压测结果（2026-12-19 实测）：

#### 视觉 / 动作规划模型对比

| 模型 ID | 定位与特点 | 基础定位 (1280px, 7场景) | 易混淆困难场景 (12场景) | 4 步练习场总耗时 | 单步延迟 (中位/区间) | 推荐角色 |
| :--- | :--- | :---: | :---: | :---: | :---: | :--- |
| **`qwen4-35b-a3b`** *(JSON + 关闭思考)* | 35B 总参 / **3B 激活** MoE，原生多模态 + 1M 上下文 | **7/7 (100%)** | **12/12 (100%)** | **3.94s – 5.09s** | **773 – 935 ms** | **绝对主力（Fast / Balanced 默认）** |
| **`qwen4-35b-a3b`** *(Tool Calls + 关闭思考)* | 同上，走 Function Calling | 7/7 (100%) | — | 5.30s | 1453 ms（比 JSON 慢 ~600ms） | 仅在格式回退时切换 |
| **`qwen4-max`** *(JSON + 关闭思考)* | 千问旗舰多模态 | 7/7 (100%) | — | 11.01s | 1744 ms（开思考偶发 40s 超时） | **困难/精细兜底档（Deliberate）** |
| **`doubao-seed-2.0-mini`** *(关闭思考)* | 火山 Agent Plan 轻量高速档（若开通 2.1-mini 定位同此） | — | — | **6.75s** | 1245 – 1498 ms | **纯火山套餐高频点击主力** |
| **`doubao-seed-2.1-lite`** *(关闭思考)* | 火山 1M 上下文 + Prompt Caching + 多工具并行 | — | — | 9.72s | 1705 – 2688 ms | **纯火山套餐复杂/长程兜底** |
| `qwen3.8-omni-flash` *(对照)* | 端到端全模态 | 7/7 (100%) | — | 6.97s – 10.69s | 1107 – 2911 ms | 延迟偏高，不作桌面主循环 |

> **关键发现**：
> 1. **`qwen4-35b-a3b` 必须显式传 `enable_thinking: false`**（[thinking-auto.jsonl](file:///Users/yuyan/工作/CptDive/.build/thinking-auto.jsonl) 显示默认档偶发 202 段 reasoning chunks 耗时 5.2s 并失效，关闭后稳定 850–920ms）。
> 2. **JSON 模式比 Tool Calls 快 ~600ms/步** 且在 12 个易混淆场景达成 12/12、0 格式错误；继续保持“主跑 JSON，遇 `ModelFormatError` 自动切 Tool Calls 重试一次”的双保险策略。
> 3. **解耦架构（专用流式 ASR + 极速视觉 VLM）在当前开放 API 条件下显著快于端到端 Omni 模型**。

#### 流式语音识别（ASR）模型对比

| 维度 | 百炼 `qwen-audio-3.1-asr-flash-streaming` | 百炼 `fun-asr-realtime` | 火山 豆包流式语音识别 2.0 (`volc.seedasr.sauc`) |
| :--- | :--- | :--- | :--- |
| **本机实测延迟** | 建连 190ms，首字 425ms（`bailian-live.jsonl`） | 建连 **162ms**，首字 **404ms** | 同属百毫秒级第一梯队 |
| **强项场景** | 中英混杂 App/术语、多方言、上下文热词纠偏 | 极简高速普通话指令 | 自然中文口语顺滑、去语气词、中途改口、二遍精修（`enable_nonstream`）+ `definite` 时间戳分句 |
| **工程运维** | **共用百炼 Key**，单连接静默保活 **20 分钟** | 同左 | 独立火山套餐 Key + 二进制 gzip 协议，约 **130 秒**静音轮换 |
| **选型结论** | **视觉用百炼时首选**（全栈一 Key + 英文软件名稳 + 长连接） | 极致低时延纯指令备选 | **纯中文高频自然口语 / 全栈火山套餐首选** |

### 5.2 三级分层路由策略（核心目标：尽量少调视觉模型、压低端到端延迟）

对标原版 `ModelSpeed`（`fast / balanced / deliberate`）与“少调大模型”原则，建立 **L0 → L1 → L2 三级路由与自动升档机制**：

| 层级 | 处理范围 | 耗时与 Token 成本 | 实施要点 |
| :--- | :--- | :--- | :--- |
| **L0：本地确定性直达层** | • 打开/切换已安装 App（`NSWorkspace`）<br>• 命名/当前窗口·标签关闭、退出（`AX` 菜单绑定）<br>• 单次方向滚动（`ScrollRequest`）<br>• 唯一播放/暂停控制组（`MediaIntent`）<br>• 唯一精确匹配名称的原生按钮（`ClickRequest.namedButton`）<br>• 浏览器空白地址栏 / 原生搜索框查找（`BrowserSearch` / `runSearch`）<br>• 窗口采集自检、语音急停 | **< 50ms，0 Token** | 1. 仅在**完全无歧义**时命中 L0，任何模糊/多匹配立刻降级到 L1；<br>2. 新增 L0 能力时走结构化 `AX` 能力探测（如 `MenuIntent` 查菜单快捷键），**绝不为单个 App 写死专用脚本**；<br>3. 扩展高确定性复合原语（如 `search` 已合并“聚焦→全选→输入→读回→回车”，一次替代 4 轮 VLM 往返） |
| **L1：极速视觉主力层** | 90% 的常规 GUI 定位、单步点击、输入、选结果、常规多步任务 | **~0.8s / 步** | • 百炼：`qwen4-35b-a3b`（`enable_thinking: false` + JSON 模式 + 1024/1280px）<br>• 火山：`doubao-seed-2.0-mini` / `2.1-mini`（`thinking: disabled`）<br>• 优先给模型提供精简 AX 控件摘要，优先 `click_element`，自绘区再退回 `click` 坐标 |
| **L2：自动升档兜底层** | 以下任一条件触发**单步临时升档**（完成后自动回落 L1）：<br>1. 同一目标状态连续 **2 步无可见变化**（`ineffective == 2`）；<br>2. L1 连续格式异常或返回坐标越界；<br>3. 用户手动切到“精细”档（`Pace.precise` / `deliberate`） | **~1.7–2.5s / 步** | • 百炼自动升档至 `qwen4-max`（关闭思考或 `low` 思考）<br>• 火山自动升档至 `doubao-seed-2.1-lite`<br>• 在 Timeline 记录 `model.escalate`，便于后续统计 L1 命中率与成本 |

### 5.3 视觉 Token 与通信延迟深度优化（对标原版第 2.12 & 5.3 节）

1. **稳定系统提示词前缀，吃满服务端 Prompt Caching**：
   - 将 `ModelClient.directive` 保持为**完全静态不变的 System Message**，所有动态信息（目标、App 列表、历史、AX 树、截图）只放在 User Message 末尾，最大化触发阿里云百炼与火山方舟的自动上下文缓存（降低 TTFT 30%–50%）。
2. **帧去重与按需降采样（`latest-frame-wins` + 亮度变化门限）**：
   - 已有 `Core.change`（Rust `cpt_delta`）；在多步循环中，`fast` 档严格控在长边 `1024px`、JPEG `quality = 0.65`（当前 `Domain.swift:175` 为 `0.72`，降至 `0.62–0.65` 体积可降 ~25% 且文字清晰度无损）。
3. **预热与连接复用**：
   - `ModelClient` 已复用单个 `URLSession`（HTTP/2 + TLS Keep-Alive）；可在用户点击麦克风开启持续聆听时，可选对配置地址做一次轻量预建连/DNS 预热，消掉首步 TLS 握手 ~200ms。
4. **控制历史窗口与上下文压缩（对标 `contextWindow` / `contextResetPercent`）**：
   - 当前 `Connection.swift:354` 截断最近 18 条 `history`；升级为“**任务目标 + Steering 摘要 + 最近 12 条执行反馈**”，并在达到步数阈值时自动滚动压缩，既不丢关键事实（例如已输入了什么、已提交过什么），又防止长任务 Prompt 膨胀。

---

## 6. 核心专题四：执行与确定性核验层（用确定性 Gate 替代模型长思考）

关闭模型深度思考能把单步延迟从 3–10 秒压到 ~0.8 秒，代价是模型不再长篇自我反思。**因此必须用客户端的确定性 Gate（状态校验 + 安全审查 + 物理执行节奏）来兜底可靠性——这正是原版 `ComputerUseCore` 与 `CptDive` Rust `Core` 的核心价值。**

### 6.1 确定性 Gate 五道防线（现状强化清单）

| 防线 | 现有实现 | 对标原版优化项 |
| :--- | :--- | :--- |
| **1. Schema 强边界** | Rust `Core/src/lib.rs` `serde` 严格解析 + `CompatibleCall` 修复 + 坐标 0..1000 校验 | • 保持零正则解析；<br>• 若新增 `annotate`（屏幕画圈/引导）动作，同样在 Rust `Action` 枚举严格校验坐标、宽高与文本长度，且标记为**只读无副作用**（`effect == false`） |
| **2. 执行前复核（Pre-Dispatch Gate）** | `Observation.rebound/matches` + `AXItem.sameHit` + `DesktopCapture.ensure` + 窗口遮挡检测（`recipient(at:)`） | • 保持“执行前必核对前台进程、窗口号、边界、安全输入、点击落点不被遮挡”；<br>• **减少不必要整窗重截**：目前 `Session.swift:1179` 在每一步**模型刚返回后、执行前**都会完整重新 `observe`（含一次 SCK 截屏 + 整棵 AX 树遍历，增加 100–250ms 延迟！）。对非 `review`（无人工确认等待）的快速点击/按键，可先做轻量级校验（窗口位置 + 焦点 + `hitTest(at: point)`），仅在窗口/控件有变动时才重截整图，可为每步直接省下 ~150ms！ |
| **3. 风险分级与 Auto-Review** | Rust `review()` 仅做 `secure` 拦截与 `strict` 全量确认；`Session.swift:1150` 防重复发送 | 对标原版 `computer.safety.started/finished` 与风险分级（第 2.8 / 5.3 节）：<br>• **低风险（读/滚/等待/标注）**：免确认直通；<br>• **中风险（普通点击/搜索/切应用/非敏感输入）**：自动模式直通，严格模式确认；<br>• **高风险（密码框/`AXSecureTextField`、删除/清空、支付/下单、终端高危命令、系统敏感设置弹窗、应用白名单如钥匙串/密码管理器）**：强制拦截或要求确认，不可被屏幕内文字绕过（防 Prompt Injection） |
| **4. 物理执行节奏（`DesktopControl` / `ClickPacing`）** | `Input.swift`：优先 `AXPress`/`AXFocused`，失败降级 `CGEvent`；已做按键组合原子构建与修饰键逆序释放、检测双侧按键按住状态 | **关键性能瓶颈修复**：<br>• `Input.swift:295` 当前逐字符输入每次 `Task.sleep(for: .milliseconds(17))`（输入 100 字纯睡 1.7 秒！）。原版 Skydive `skydive.textEventMilliseconds` 默认仅 **0.25ms**！建议将 Unicode 文本分片间隔改为可配置项，默认降至 **1.5–2ms**（最后一片不睡），并支持可配置的 `clickQuietPeriod` / `keyboardQuietPeriod` / `pointerQuietPeriod`（30–60ms）；<br>• 保持“绝不自动把用户剪贴板里的隐私覆盖/泄露”，仅在用户显式开启或超长中文 IME 异常时才考虑受控粘贴并立即还原原剪贴板 |
| **5. 执行后核验（Post-Action Verification）** | `ProgressGuard` 追踪连续重复操作与连续 3 步无变化；输入后读回；局部 patch 对比 | • 强化 **Steering 协同**：一旦模型返回动作后、执行后或等待中发生 `steeringRevision` 变更，立即终止 `settle` 睡眠，不阻塞新方向；<br>• 在系统提示词中显式写入原版核验准则：*“画面已更新，先前动作可能已经生效；执行动作前先核实当前屏幕状态，切勿重复已生效操作；用户最新插话和纠偏（包括偏旁/字形/同音说明）拥有最高优先级。”* |

---

## 7. 核心专题五：macOS 原生工作台、快捷键、系统级交互与标注模式

融合原版逆向文档（第 3 部分）与 `CptDive` 现有 SwiftUI/AppKit 代码（`Application.swift`、`Hotkeys.swift`、`OverlayPlacement.swift`），明确以下 5 项高价值原生升级：

### 7.1 全局快捷键体系（对齐 `SkydiveHelper` & `CarbonHotKey`）
1. **现状**：`Hotkeys.swift` 已用 Carbon `RegisterEventHotKey` 注册语音键（`⌥ Space` / 备选 `⌃⌥ V`）与指令条键（`⌃⌥ Space` / 备选 `⌃⌥ D`），不依赖辅助功能权限。
2. **立即升级（P0）**：
   - 增加**运行期动态全局 `Esc` 急停键**（仅在 `busy || pending != nil` 时注册，空闲即卸载，且对模型自发 `ESC` 临时让行）。
   - 支持**长按说话（Push-to-Talk）与点击切换（Toggle）双模式可选**：`Hotkeys.swift` 已经监听了 `kEventHotKeyPressed` 与 `kEventHotKeyReleased`（目前 `onVoiceUp` 为空闭包！），只需记录按下时长（如长按 > 350ms 松手即停，短按切换持续聆听）即可零成本同时支持按住说话和免提持续聆听！
3. **进阶规划（P2–P3，对标原版）**：
   - **冲突检测与明确提示**：针对 `eventHotKeyExistsErr` 给出清晰改键入口（对应原版 `"is already in use. Choose another shortcut."`）。
   - **可选借用系统快捷键（Spotlight `⌘Space` / 上一个输入源 `⌃Space`）**：优先采用「读取 `CopySymbolicHotKeys` 检测状态 + 引导用户在系统设置关闭」的合规路径（规避私有 `CGSSetSymbolicHotKeyEnabled` 的系统升级断裂风险），并在退出/改键时确保归还。
   - **独立 `SkydiveHelper` LoginItem（`SMAppService.agent` + XPC）**：当需要“主 App 关闭后热键常驻唤起”时再拆分为独立 Helper 进程。

### 7.2 工作台 UX 升级（Launcher / HUD / Cursor / Notes）
1. **Launcher 运行期可唤起（Launcher Steering）**：
   - 移除 `Application.swift:217` 的 `guard !state.busy` 阻塞，允许任务执行中随时按 `⌃⌥ Space` 唤起文字指令条直接输入纠偏指令，提交即触发 `launcher.steer` 打断旧任务并继承上下文。
2. **焦点归还（Prior App Restoration）**：
   - `Controller.toggle()` 弹出 Launcher 前记录 `priorApp = NSWorkspace.shared.frontmostApplication`；用户按 `Esc` 或点关闭按钮取消时，调用 `priorApp?.activate(options: [])` 把焦点平滑交回原应用，不让用户丢焦点。
   - 面板定位遵循原版 `Composer Top Offset = 12pt`（当前鼠标所在屏幕 `visibleFrame.maxY - 12 - height`），跨全屏 App 与所有 Space 可见（已有 `[.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]`）。
3. **虚拟光标与 HUD 细节**：
   - 现有 `CursorRoute` + `PointerArt` 已实现平滑曲线移动与点击涟漪，可进一步将 12ms `Task.sleep` 升级为 `CVDisplayLink` / `NSView.displayLink`（macOS 14+），静止时 0 CPU，移动时 60/120fps 丝滑无抖动。
   - HUD 在发生 **Steering 打断** 或 **语音急停** 时给出 1.5s 视觉状态反馈（如 `"已切换方向"` / `"已急停，继续聆听"`），让用户明确感知“系统听到了我的打断”。

### 7.3 差异化杀手级能力：屏幕标注 / 教学模式（`Annotate / Ink Overlay`）
- 对标原版 `DesktopDrawingOverlay` / `DrawingLabelLayer` / `InkTool`：
  - 新增**只看不点**的引导模式（Guide Mode），在动作 Schema 中增加只读动作：
    ```json
    {"kind":"annotate","x":420,"y":680,"w":120,"h":44,"shape":"box","label":"点这里导出 PDF"}
    ```
  - 客户端在 `.screenSaver` 级透明穿透 `NSPanel`（`ignoresMouseEvents = true`、`sharingType = .none` 避免进下帧截图）上绘制高亮圆圈/矩形框/箭头与悬浮文字气泡，支持 `annotations.clear` 或用户点击后自动淡出。
  - **价值**：零误操作风险，天然解决软件教学、财务/审批/系统设置引导等高敏场景，且 100% 复用现有视觉定位与多屏坐标转换管线。

### 7.4 macOS 系统级生命周期交互（补齐 OS 守卫）
在 `Session.install()` 统一注册并在 `tearDown()` 注销以下系统通知（对标原版第 3.7.4 节）：

| OS 事件 | API / 通知名 | CptDive 响应策略 |
| :--- | :--- | :--- |
| 系统休眠 / 屏幕休眠 / 切换用户 | `NSWorkspace.willSleepNotification` / `screensDidSleepNotification` / `sessionDidResignActiveNotification` | 若 `busy || listening`，立即 `stop()` 关闭麦克风 WebSocket 并中止任务 |
| 锁屏 / 屏保启动 | `DistributedNotificationCenter`：`com.apple.screenIsLocked`、`com.apple.screensaver.didstart` | 同上，严禁在锁屏态继续采集或派发键鼠事件 |
| 活跃 Space 切换 | `NSWorkspace.activeSpaceDidChangeNotification` | 清除残留虚拟光标/标注，校验当前目标窗口是否仍在活跃 Space |
| 显示器参数变更（外接屏拔插/改缩放） | `NSApplication.didChangeScreenParametersNotification` | 重算 HUD/Launcher/Overlay 边界，避免浮窗落在屏外 |
| 辅助功能显示选项变更（减弱动态效果/降低透明度） | `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification` | 动态调整光标动画时长与玻璃材质不透明度 |
| 低电量模式 | `ProcessInfo.processInfo.isLowPowerModeEnabled` | 适当放宽轮询间隔、优先 L0/L1 快速档 |

---

## 8. 核心专题六：本地存储、上下文压缩、传输演进与边界

### 8.1 SQLite 持久化升级（`Sources/Store.swift`）
- **P0 立即优化**：打开数据库后立即开启 `PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;`，并把频繁的事件写入放到独立串行队列（不阻塞 `@MainActor`）。
- **P2–P3 表结构演进（对标原版 `skydive.sqlite3` 简化版）**：
  - 在现有 `sessions` + `events` 基础上，按需扩展：
    - `tasks(id, run_id, title, state, priority, created)`：支撑多任务排队、取消与状态快照；
    - `notes(task_id, path, contents, touched)`：支撑任务级共享笔记与跨步记忆；
    - `state(singleton, steering_rev, last_run_id, updated)`：支撑异常恢复与单实例状态。

### 8.2 传输层演进路线（从当前直连 API → 持续帧流）
- **当前阶段（MVP / V1，最实用）**：客户端直接通过 HTTP/2 SSE Keep-Alive 调百炼/火山视觉 API + 独立双向 WebSocket 跑流式 ASR。优点是零额外自建服务器运维成本，单步已压到 0.8–1.0s。
- **进阶阶段（V2，更接近原版持续视频流）**：引入 `SCStream` 常驻低帧率后台采集槽（`FrameSlot`，`latest-frame-wins` + `crc32`/亮度去重 + `queueDepth = 3`），把每次动作后的“按需冷启动截屏（80–200ms）”降为“从 `FrameSlot` 零毫秒直接取最新完整帧（< 1ms）”！
- **远期阶段（V3，若未来开放国内 Realtime 音视频一体低延迟模型）**：切到 WebSocket 二进制帧网关或 LiveKit WebRTC（H.264 VideoToolbox `EnableLowLatencyRateControl` + Opus 音轨 + DataChannel 动作事件），端到端看屏+听音+出动作合一。

### 8.3 严禁照抄的原版私有边界（合规红线）
- 不借用 ChatGPT / Codex 桌面端登录态、`chatgpt.com/backend-api/*`、私有 Transceiver `/realtime/sd` 协议或 OpenAI 内部 `engine` / `tokenCommand`。
- 坚持使用用户自有合规 API Key（存入 macOS Keychain，按 Endpoint 隔离，禁止重定向泄露凭据）。
- 坚持本地诊断日志脱敏原则（不落盘截图、录音、凭据、完整敏感正文）。

---

## 9. 分阶段实施路线与逐文件改动蓝图

> **给执行工程师的直接开工指南**：严格按 **P0 → P1 → P2 → P3** 推进；每完成一个阶段必须跑通 `Scripts/test-core.sh` 并检查既有 11 组测试全部零回归，最后再跑阶段化构建 `APP_DIR="$PWD/.build/staged" ./build.sh` 与 `codesign --verify --strict`。

### 阶段 P0（最高优先级：彻底根治“连续说两句打断不了、执行两遍” + 急停安全）

| 目标文件 | 改动类型 | 具体实现要点 |
| :--- | :---: | :--- |
| **`Sources/Steering.swift`** | 新增 | 实现无大正则的 `SpeechBargeIn`（Partial/Final 急停短语判定，排除引号与听写正文）、`SpeechDecision`（`.stop / .duplicate / .queue / .steer(String)`）、`TurnSummary`、`SpeechSteering`（归一化去重指纹 `canonical`、显式续接识别、纯启动 App 续接判断、纠偏/字形跟进放行 `isLikelyFollowUp`、上下文摘要生成 `contextNotes`） |
| **`Sources/ArkSpeech.swift`** | 修改 | `SpeechPacket` 增加 `var sentenceIDIsTimestamp = false` |
| **`Sources/BailianSpeech.swift`** | 修改 | 解析 `result-generated` 时区分显式 `sentence_id` 与回退 `begin_time`，正确填充 `sentenceIDIsTimestamp` |
| **`Sources/Voice.swift`** | 修改 | 1. `TranscriptCursor` 容忍 `begin_time` ±350ms 抖动不清空 `committed`；<br>2. `uncommitted()` 增加尾锚点容错对齐（抗 ASR 二遍精修）；<br>3. 新增 `commitThrough(_:)` 与 `VoiceInput.commitLivePartial()`；<br>4. 修复 `appleSettle` 传 `settled: true, last: false`；<br>5. Early-dispatch 禁止切分纠错/否定/停止前缀及口吃重复；<br>6. `VoiceInput` 新增 `onUncommittedPartial` 回调 |
| **`Sources/SpeechCommands.swift`** | 修改 | `accept()` 增加默认参数 `hasContext: Bool = false`，当 `hasContext == true` 时放行 `SpeechSteering.isLikelyFollowUp` 与停止词，防止 `"加口字旁的嗯"`、`"停一下"`、`"不是那个"` 被 `isInstruction` 静默丢弃 |
| **`Sources/Hotkeys.swift`** | 修改 | 增加 `onEscape` 回调与 `setEscapeStop(enabled: Bool)`，仅在运行期动态注册/卸载 Carbon `kVK_Escape` |
| **`Sources/Session.swift`** | 修改 | 1. 接入 `voice.onUncommittedPartial` → `handlePartialSpeech` 即时急停；<br>2. 重构 `receivedSpeech()` 使用 `SpeechSteering.classify`，同句拆分的 `index > 0` 顺序入队，跨句插话按 `.stop / .duplicate / .queue / .steer` 处理；<br>3. 实现原子 `interruptForSteering`（先更新 `attempt = UUID()`、记录 `currentExecuted` 到 `recentTurns`、`steeringRevision += 1`、传 `scheduleNext: false` 消除竞态）；<br>4. 在 `performGoal` 初始化 `history` 时注入 `SpeechSteering.contextNotes(from: recentTurns)`；<br>5. 在 `begin/finish/stop` 与模型自发 `ESC` 处联动 `keys.setEscapeStop`；<br>6. `install()/tearDown()` 注册并清理休眠/锁屏/屏保 OS 观察者；<br>7. 开放 `voiceSimulation` 测试钩子以便单元测试验证真实 `Session` 打断链路 |
| **`Sources/Application.swift`** | 修改 | 1. `Controller.toggle()` 允许 `busy == true` 时唤起 Launcher 做文字 Steering；<br>2. 记录并恢复 `priorApp`（关闭 Launcher 未执行新任务时归还焦点）；<br>3. Launcher 定位采用 `visibleFrame.maxY - 12 - height`（Top Offset 12pt） |
| **`Sources/Connection.swift`** | 修改 | 更新 `ModelClient.directive` 系统提示词：加入原版核验准则（先前动作可能已生效、勿重复已生效操作）与 Steering 最高优先级规则（理解偏旁/字形/同音纠错如“加口字旁的嗯”） |
| **`Sources/Store.swift`** | 修改 | 开启 `PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;` |

### 阶段 P1（速度、路由与确定性 Gate 优化）

| 目标文件 | 改动类型 | 具体实现要点 |
| :--- | :---: | :--- |
| **`Sources/Input.swift`** | 修改 | 将 `text` 动作逐字符休眠从 `17ms` 优化为可配置短间隔（默认 `2ms`，末片不睡）；将 `click/keyboard/pointer` quiet period 参数化 |
| **`Sources/Session.swift`** & **`Sources/Connection.swift`** | 修改 | 1. 实现 **L1 → L2 自动升档**：同一窗口连续 2 步无变化（`ineffective == 2`）时，自动将单步请求临时升档到 `qwen4-max`（百炼）或 `doubao-seed-2.1-lite`（火山），成功变化后自动回落 L1；<br>2. 非 `review` 快速动作执行前改为“先轻量复核窗口/焦点/`hitTest`，有变动再重截整图”，每步省 ~150ms；<br>3. `Picture` 默认 JPEG 质量在 `fast` 档压至 `0.62` |
| **`Sources/Hotkeys.swift`** & **`Sources/Session.swift`** | 修改 | 利用 `onVoiceDown` / `onVoiceUp` 时长区分：**短按切换持续聆听，长按（>350ms）松手自动停止（Push-to-Talk）** |
| **`Sources/SpokenPrefix.swift` / `CommandPlan.swift` / `Search.swift`** | 重构瘦身 | 将高频调用的校验正则提升为 `static let` 预编译对象；清理 C 类中与 LLM 重叠的过度口语重写逻辑，保证测试全绿的同时降低维护复杂度 |

### 阶段 P2（常驻帧槽 + 原生工作台体验 + 安全分层）

| 目标文件 | 改动类型 | 具体实现要点 |
| :--- | :---: | :--- |
| **`Sources/WindowFrames.swift` / `Desktop.swift`** | 增强 | 引入运行期按需复用的 `FrameSlot`（`latest-frame-wins` + `SCStream` 低帧率常驻于单次任务生命周期内），将动作后二次观察耗时压低至毫秒级 |
| **`Core/src/lib.rs` & `Sources/Session.swift`** | 增强 | 细化风险分级（低/中/高危敏感应用与不可逆动作列表），引入高危应用默认拦截/确认保护 |
| **`Sources/Application.swift`** | 增强 | 虚拟光标升级 `CADisplayLink`/`NSView.displayLink` 补帧；HUD 增加 Steering / Barge-In 瞬态提示；监听 `didChangeScreenParametersNotification` 与 `accessibilityDisplayOptionsDidChangeNotification` |

### 阶段 P3（差异化演进：屏幕标注教学模式 + 笔记/任务持久化）

| 目标文件 | 改动类型 | 具体实现要点 |
| :--- | :---: | :--- |
| **`Core/src/lib.rs` & `Sources/Domain.swift`** | 扩展 | 新增只读 `annotate`（画框/圆圈/箭头/标签）与 `clear_annotations` 动作及 Rust 严格校验 |
| **`Sources/AnnotationOverlay.swift`** | 新增 | `.screenSaver` 级透明穿透标注层（`sharingType = .none`），支持“只指导不代点”的 Guide Mode |
| **`Sources/Store.swift`** | 扩展 | 扩展 `tasks`、`notes` 表及置顶 Notes 面板，支持长任务滚动摘要与会话恢复 |

---

## 10. 自动化测试与验收矩阵

执行工程师完成 P0 后，除保持现有 `Scripts/test-core.sh` 全量通过外，**必须在 `Tests/CoreTests.swift` 与 `Tests/SpeechCommandsTests.swift` 中补齐以下 8 项自动化验收用例**：

| # | 测试用例 | 验证目标 | 预期通过条件 |
| :---: | :--- | :--- | :--- |
| **T1** | `Bailian` `begin_time` 抖动测试 | `sentence_id` 缺失时 `begin_time` 从 `1200` 漂移到 `1240` | `committed` 不被清空，整句只输出 **1 次** |
| **T2** | ASR 二遍精修前缀微调测试 | 提前派发 `"打开备忘录"` 后，封句修订为 `"请打开备忘录，然后输入你好"` | 不重放 `"打开备忘录"`，且完整输出新增尾部 `"然后输入你好"` |
| **T3** | Apple 听写 `settled` + 重复封句测试 | `settled: true` 结算后再收到相同 `last: true` 包 | 仅输出 **1 次**，无重复派发 |
| **T4** | 连续说两句重复指令去重（真实 `Session` + Mock `ActionPlanner`） | 任务 1 `"帮我搜索林俊杰"` 执行中或刚结束 2s 内，再次输入 `"搜索林俊杰"` | 记录 `voice.dedup`，模型只执行 **1 轮任务**，不执行两遍 |
| **T5** | 连续说两句打断改向 Steering（真实 `Session` + 慢速 Mock） | 任务 1 `"搜索春天"` 阻塞在模型请求中，中途收到 `"搜索夏天"` | 任务 1 立即被取消（0 个动作派发），`steeringRevision == 1`，仅执行 `"搜索夏天"` 1 次 |
| **T6** | Partial 级高优先级语音急停（Barge-In） | 任务执行中调用 `handlePartialSpeech("停一下")` | 立刻取消运行任务、清空 `backlog`、调用 `commitLivePartial()`，随后封句 `"停一下"` 不重复触发 |
| **T7** | 「口字旁的嗯」上下文纠错（运行中 & 刚结束后） | 任务 1 执行 `"输入恩"` 后 2s 内收到 `"加口字旁的嗯"` | 不被 `isInstruction` 过滤；传递给 Mock `ActionPlanner` 的 `history` 包含 `[会话上下文]` 与先前实际执行记录 |
| **T8** | 显式续接与纯启动续接不误打断 | 1. `"打开浏览器"` 启动中收到 `"搜索春天"`；<br>2. `"搜索春天"` 运行中收到 `"然后再打开备忘录"` | 两种场景均判定为 `.queue`，按序执行，不打断前一步 |

### 最终构建与签名验收命令
```sh
# 1. 运行 Rust 单元测试 + Swift 核心与语音打断测试
Scripts/test-core.sh

# 2. 阶段化构建并严格校验代码签名（确认通过后再替换 dist/）
APP_DIR="$PWD/.build/staged" ./build.sh
codesign --verify --strict .build/staged/CptDive.app

# 3. 如有需要，回滚到原始 GPT 基线
# cp backups/gpt-original/Sources/*.swift Sources/
```
