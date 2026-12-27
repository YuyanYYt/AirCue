# 语音操控手机（Voice-Controlled Mobile / GUI Agent）技术知识点与论文调研

> **调研员**：`research-papers`（调研方向 1a）
> **分支**：`feat/android-aircue`（基于 AirCue macOS `v0.6.3` / `b8620da` 只读分析）
> **调研日期**：2026-12-28
> **证据准则**：所有论文 ID、年份、URL 与指标均经 `search_web` 或仓库既有文档交叉核实；严格区分「论文/官方文档报告值」、「社区实测/经验区间」与「AirCue 仓库实测/摘录值」，未核实数据一律标注，禁止编造。

---

## 目录

1. [核心论文与基准梳理](#1-核心论文与基准梳理)
   - 1.1 [全双工实时语音-GUI 交互：Skydive / MiniSkydive](#11-全双工实时语音-gui-交互skydive--miniskydive)
   - 1.2 [移动端 GUI Agent 代表作与演进谱系](#12-移动端-gui-agent-代表作与演进谱系)
   - 1.3 [核心基准（Benchmarks）与评估口径](#13-核心基准benchmarks与评估口径)
   - 1.4 [AirCue 架构文档已引用的补充桌面/对话论文](#14-aircue-架构文档已引用的补充桌面对话论文)
   - 1.5 [实时语音、全双工、VAD/断句与回声消除（AEC）关键技术](#15-实时语音全双工vad断句与回声消除aec关键技术)
2. [Android 端核心技术知识点清单（面向 APK 独立运行）](#2-android-端核心技术知识点清单面向-apk-独立运行)
   - 2.1 [感知层：AccessibilityService + MediaProjection 双路径](#21-感知层accessibilityservice--mediaprojection-双路径)
   - 2.2 [动作层：dispatchGesture / performGlobalAction / 文本注入与微批](#22-动作层dispatchgesture--performglobalaction--文本注入与微批)
   - 2.3 [音频与全双工层：AudioRecord + AEC + VAD + 游标与急停](#23-音频与全双工层audiorecord--aec--vad--游标与急停)
   - 2.4 [坐标与视觉对齐：双坐标系、14px 对齐、Insets 与红十字标定](#24-坐标与视觉对齐双坐标系14px-对齐insets-与红十字标定)
   - 2.5 [安全、隐私与持久化：Android 14/15 限制与 Keystore 现代实践](#25-安全隐私与持久化android-1415-限制与-keystore-现代实践)
3. [面向 AirCue Android 版的「论文知识点 → 具体工程设计映射表」](#3-面向-aircue-android-版的论文知识点--具体工程设计映射表)
4. [给 8-AI 委员会的 12 条可直接落地架构决策建议](#4-给-8-ai-委员会的-12-条可直接落地架构决策建议)

---

## 1. 核心论文与基准梳理

### 1.1 全双工实时语音-GUI 交互：Skydive / MiniSkydive

| 项目 | 机构 / 年份 | 来源 URL | 核心创新与架构要点 | 核实指标 |
| :--- | :--- | :--- | :--- | :--- |
| **Skydive**（闭源专有参考） | OpenAI（2026） | 见 [AirCue 完整架构文档](file:///Users/yuyan/工作/AirCue/docs/CptDive-Skydive完整架构与优化开发文档.md)（对原生 `Skydive.app` 逆向分析）与 [README.md](file:///Users/yuyan/工作/AirCue/README.md) 基准表 | 实时语音 + 屏幕流全双工桌面助手；双向持续音频流（`bidi_listening_ms`）、`SessionSteering` + `steeringRevision` 打断改向、`escapeHotKey` 动态急停、低延迟文本注入、独立透明标注层（`DesktopDrawingOverlay`）、`ModelSpeed`（`fast / balanced / deliberate`）、严格边界正则 + `Codable`/Tokenizer 强校验解析动作。 | *闭源专有参考，无公开论文*；AirCue [README.md](file:///Users/yuyan/工作/AirCue/README.md) 摘录其在 Skydive-Arena 核心 4 题：`B1 994 / C1 972 / C2 938 / E2 989`（均分 `973.3`）。 |
| **MiniSkydive** (`arXiv:2612.35593`) | 南京大学 MiG 实验室（MiG-NJU，Chang Nie 等，2026-12） | [arXiv:2612.35593](https://arxiv.org/abs/2612.35593)<br>[GitHub: MiG-NJU/MiniSkydive](https://github.com/MiG-NJU/MiniSkydive) | **免训练开源全双工实时 CUA 框架**，三大核心设计：<br>1. **连续音视频感知与动作执行解耦**：打破传统「等说完 → 截图 → 思考 → 执行」串行回合制，支持边说边主动执行、随时被打断/改向。<br>2. **统一 System 1 / System 2 协调（共享上下文）**：同一 VLM 骨干上解耦快执行（System 1，关闭重 CoT 直出动作）与慢规划/核验（System 2，动作后或停滞时复核画面与纠错）。<br>3. **滚动上下文 + 按需原始历史回溯（Rolling Context with On-Demand Recall）**：丢弃旧图载荷仅保留带时间戳文本日志以约束延迟与 Token 膨胀，同时归档原始交互历史按时间范围/上下文按需检索。<br>提供 macOS/Windows/Linux/Android 集成。 | **论文摘要报告值**：响应延迟约 **`~320 ms`**；**OSWorld-Verified** 得分 **`~47.5%`**（与传统慢思考 CUA 持平但**步数减少 `18.4%`**）；**Skydive-Arena** 归一化得分较 Open-Skydive **提升 `22.6%`**；**OmniInteract** 主动流式交互超越 Gemini Flash Live 与 MiniCPM-o 基线。<br>**AirCue README 同基座摘录**（`DeepSeek-V4.1-Flash`）：`B1 330 / C1 680 / C2 889 / E2 924`（均分 **`705.8`**）。 |
| **Skydive-Arena**（基准，随 MiniSkydive 发布） | MiG-NJU（2026-12） | [arXiv:2612.35593](https://arxiv.org/abs/2612.35593)<br>[Skydive-Arena 说明](https://github.com/MiG-NJU/MiniSkydive/blob/main/skydive-arena/README.zh-CN.md) | 确定性、**非阻塞世界时钟（Non-Blocking World Clock）**驱动的实时交互基准：思考期间动画、物理与预合成语音持续推进。共 **5 大维度 13 项任务**（A 动态视觉 / B 音视频协同 / C 实时协作 / D 长程记忆 / E 综合挑战），黑盒输入（画面+音频）/ 输出（键鼠），千分制程序化客观判分。 | 关键代表任务：<br>- **B1 `That`**：起音时序指示（跨模态指代“刚才那个”）<br>- **C1 `Stop`**：实时语音叫停（选择性抑制）<br>- **C2 `Studio`**：语音+共享画布并发协作与交接<br>- **E2 `Desk` (`Deadline Desk`)**：动态事件+口头变更+记忆+电子表格长程耦合 |

#### 从 Skydive / MiniSkydive 与 AirCue 实测演进中提炼的 B1 / C1 / C2 / E2 核心经验

以下数据来自本仓库 [README.md](file:///Users/yuyan/工作/AirCue/README.md) 对同一视觉基座 `DeepSeek-V4.1-Flash` 的实测记录（AirCue `v0.5 → v0.6.1 → v0.6.3`）：

| 核心题 | 考查本质 | 无对应机制时的失败模式 | 带来质变的关键架构机制 | 实测跃升（来源：AirCue [README.md](file:///Users/yuyan/工作/AirCue/README.md)） |
| :--- | :--- | :--- | :--- | :--- |
| **B1 `That`** | 跨模态**起音时序指示**（“刚才那个 / 上一个”） | 仅在说完后截 1 帧，目标已滑走或消失；MiniSkydive 若缺少精准起音锚定也仅 `330`。 | **零 RTT 声学起音时间戳 + 内存环形帧缓冲回溯**（`VoiceOnsetTimeline`：变化期 ~110ms / 静默退避 650ms，附带起音前后偏移 `-2..+2` 最多 5 帧历史对照画面，静止页零额外 Token）。 | `132` → **`853`**（**`6.46×`**，连续两轮 `786`/`853`，达闭源 Skydive `994` 的 `85.8%`；MiniSkydive `330` 的 `2.58×`）。 |
| **C1 `Stop`** | **选择性抑制与实时叫停**（在正确瞬间立即停住） | 等 VAD 500–520ms 静音封句才处理“停一下”，误动作早已发出；或 Partial/Final 重复触发。 | **音频-执行解耦 + Partial 级即时急停（Barge-In）+ `commitLivePartial()` 防重放 + `epoch/steeringRevision` 抢占旧任务**。 | `v0.5 541` / `v0.6.1单通 295` → **`747`**（开源第一，高于 MiniSkydive `680` / Open-Skydive `742`）。 |
| **C2 `Studio`** | **语音 + 画布并发协作与精准操作** | 宽屏缩放导致归一化坐标偏移；盲目连续执行覆盖人类编辑；纯增量 KV 丢失状态。 | **14px 对齐原图像素坐标 + 逐拍离屏红十字落点标定 + 双通道（Omni 语音 + 视觉执行）+ 共享 KV 按需低思考反思**。 | `v0.5 201` / `v0.6.1双通 288` → **`802`**（接近 MiniSkydive `889`，较 `v0.5` 提升 `3.99×`）。 |
| **E2 `Desk`** | **长程电子表格 + 动态口头变更** | 逐步重传大图导致 Token 爆炸与遗忘；纯 VLM 反复点击输入框效率低、误提交。 | **共享不可变 KV 前缀（前缀缓存命中率 `49.3%`）+ 滚动时间戳摘要 + 键盘优先与表单微批（`click → text → TAB → text`）+ 禁无核验盲点提交**。 | `v0.5 139` / `v0.6.1双通 358` → **`872`**（较 `v0.5` 提升 `6.27×`；核心 3 题总视觉 Token **-63.4%**，总耗时 **-32.8%**）。 |

> [!IMPORTANT]
> **对 Android 移植的核心启示**：`v0.6.1`（仅改单通道 ASR + 激进 KV 增量）反而从 `293.7` 跌至 `154.7`（`C2` 暴跌至 `41`），证明**「省 Token 不能靠牺牲实时通道、精准坐标或状态回读」**；真正兼得高分与低成本（单分 Token 成本 **-80.4%**）的是：**双通道解耦 + 不可变 KV 前缀缓存 + 14px 对齐原图像素 + 逐拍红十字 + 停滞时按需触发 System 2**。

---

### 1.2 移动端 GUI Agent 代表作与演进谱系

| 模型 / 框架 | 机构 / 年份 | arXiv / 官方 URL | 核心架构创新 | 核实指标（注明基准与口径） |
| :--- | :--- | :--- | :--- | :--- |
| **DroidBot** | 北京大学 / 社区（2017） | [arXiv:1706.02095](https://arxiv.org/abs/1706.02095) | 轻量级、无侵入 Android UI 引导测试与探索工具；基于 UI 控件树与状态转换图自动遍历，开创了移动 GUI Agent 数据采集与状态机建模范式。 | 指标口径为代码/行覆盖率、Activity 覆盖率与 UI 组件/Intent 覆盖率（经典探索基础设施，无现代 LLM 任务成功率）。 |
| **AutoDroid** | 清华大学 / MobileLLM（2023，MobiCom '24） | [arXiv:2308.15272](https://arxiv.org/abs/2308.15272) | LLM 通用常识 + App 动态探索生成的特定领域记忆注入（Memory Injection）+ 功能感知 UI 树精简表达，降低 Android DOM/A11y Token。 | **`DroidTask`**（158 任务）：动作准确率 **`90.9%`**，任务成功率 **`71.3%`**（较纯 GPT-4 基线分别提升 `+36.4%` / `+39.7%`）。 |
| **AutoDroid-V2** | 清华大学 / MobileLLM（2024-12） | [arXiv:2412.18116](https://arxiv.org/abs/2412.18116) | 从「每步云端 VLM 推理」转向**小语言模型（SLM）代码/脚本生成 + 端侧解释器批量执行**，显著压缩延迟与云端依赖，探索端侧部署可行性。 | 在 `DroidTask` 与 `AitW` 上验证脚本生成范式大幅降低延迟与云端调用量，同时保持与大模型基线具有竞争力的任务完成率（*具体各子集精确数值未在摘要检索中直接核实，不予填入*）。 |
| **CogAgent** | 清华大学 THUDM / 智谱（2023-12，CVPR '24） | [arXiv:2312.08914](https://arxiv.org/abs/2312.08914) | 18B 视觉语言模型，专门设计**高分辨率跨模态模块（1120×1120）**识别手机与网页中的小图标与密集文字，纯截图端到端预测动作与坐标。 | **AitW** 总体匹配准确率 **`76.88%`**（常写作 `76.8%`）。 |
| **AppAgent** | 腾讯 / 西湖大学等（2023-12） | [arXiv:2312.13771](https://arxiv.org/abs/2312.13771) | 提出**「自主探索/人工演示构建 App 知识库 → 部署期检索文档执行」**两阶段范式；纯视觉 + 拟人点击/滑动，不依赖系统后端代码。 | 在 10 个 App、50 个高层任务上评估多步操作可行性（*摘要未给单一标量总准确率*）。 |
| **AppAgent v2** | 腾讯（2024-08） | [arXiv:2408.11824](https://arxiv.org/abs/2408.11824) | 扩展**灵活混合动作空间**（结合解析器、文本与视觉描述）+ **RAG 动态检索与更新结构化界面知识库**，提升长尾与自定义 App 适应性。 | 较原版 MLLM 与 AppAgent 显著提升多步操作精度与跨工作流适应性（*未核实单一总分，不予编造*）。 |
| **Mobile-Agent** | 阿里 X-PLUG（2024-01） | [arXiv:2401.16158](https://arxiv.org/abs/2401.16158) | 纯视觉单 Agent 框架（OCR + 图标检测视觉感知工具），不依赖 App XML/系统元数据，并发布 **Mobile-Eval** 基准。 | 在 Mobile-Eval 上验证纯视觉操控可行性。 |
| **Mobile-Agent-v2** | 阿里 X-PLUG（2024-06，NeurIPS '24） | [arXiv:2406.01014](https://arxiv.org/abs/2406.01014) | 升级为**三 Agent 协同架构**：**Planning Agent**（将历史压缩为纯文本进度摘要）+ **Decision Agent** + **Reflection Agent**（检查动作是否生效并纠错）+ Memory 单元。 | 任务完成率较单 Agent Mobile-Agent **提升超 `30%`**；在 Mobile-Eval 基础指令集达到 **`>90%`** 成功率。 |
| **Mobile-Agent-E** | 阿里 X-PLUG（2025-01，NeurIPS） | [arXiv:2501.11733](https://arxiv.org/abs/2501.11733) | 层次化**自进化框架**：高层 `Manager` + 下属 `Perceptor / Operator / Action Reflector / Notetaker`；持久长期记忆保存 **`Tips`（经验教训）** 与 **`Shortcuts`（可复用原子操作序列）**。发布 `Mobile-Eval-E` 与 `Satisfaction Score`。 | 在 3 个主流基座模型上较前序 SOTA 取得 **`+22%`** 绝对提升。 |
| **Mobile-Agent-v3 / GUI-Owl** | 阿里 X-PLUG（2025-08） | [arXiv:2508.15144](https://arxiv.org/abs/2508.15144)<br>[GitHub: X-PLUG/MobileAgent](https://github.com/X-PLUG/MobileAgent) | 推出原生 GUI 基座 **`GUI-Owl`**（如 7B）与跨平台云沙箱基础设施；通过自进化轨迹合成与 **`TRPO`（Trajectory-aware Relative Policy Optimization）** 可扩展环境 RL 训练。 | **AndroidWorld**：Mobile-Agent-v3 达 **`73.3`**（开源框架 SOTA）；GUI-Owl-7B 单模型 **`66.4`**。<br>**OSWorld**：框架 **`37.7`**，在线 RL TRPO **`34.9`**，GUI-Owl-7B **`29.4`**。 |
| **Mobile-Agent-v3.5 / GUI-Owl-1.5** | 阿里通义实验室（2026-02） | [arXiv:2602.16855](https://arxiv.org/abs/2602.16855) | 推出 **`GUI-Owl-1.5`**（2B–235B，含 instruct 与 thinking 变体）；混合数据飞轮 + 统一思维合成（支持长程记忆/MCP 工具）+ **`MRPO`** 多平台环境强化学习，面向**云边协同**。 | 多平台统一基座（Desktop/Mobile/Browser），其中 `GUI-Owl-1.5-32B` 在 AirCue README 引用的 Skydive-Arena 4 题实时基准上仅 **`108.3`**（说明**离线强 GUI 基座 ≠ 实时全双工强**）。 |
| **OmniParser / V2** | 微软研究院（2024-08 / 2025） | [arXiv:2408.00203](https://arxiv.org/abs/2408.00203)<br>[Microsoft Blog: OmniParser V2](https://www.microsoft.com/en-us/research/blog/omniparser-v2-turning-any-llm-into-a-computer-use-agent/) | **纯视觉屏幕解析器**：将无结构截图解析为「可交互区域 bbox + 语义功能描述」的结构化元素列表，赋能任意通用 LLM/VLM（不依赖脆弱 DOM/A11y 树）。V2 优化速度与小图标定位/描述精度并集成 OmniTool。 | **ScreenSpot**（v1 + GPT-4V）：**`73.0%`**。<br>**ScreenSpot-Pro**（V2）：**`39.6%`**。<br>**ScreenSpot-v2**（GPT-4o + OmniParser-v2）：均分 **`80.7%`**（Mobile-Text `95.5%` / Mobile-Icon `74.6%` / Desktop-Text `92.3%` / Desktop-Icon `60.9%` / Web-Text `88.0%` / Web-Icon `59.6%`）。 |
| **OS-Atlas** | 上海 AI Lab 等（2024-10） | [arXiv:2410.23218](https://arxiv.org/abs/2410.23218) | 跨平台通用 GUI **基础动作模型**；开源超 **1300 万元素**的多平台 grounding 语料；清洗原 ScreenSpot 中 **`11.32%`** 错误标注并发布 **`ScreenSpot-V2`**。 | `OS-Atlas-7B` 在高分辨率专业软件 **ScreenSpot-Pro** 基线 **`18.9%`**（配合级联视觉搜索 `ScreenSeekeR` 可达 `48.1%`）。 |
| **AutoGLM / Open-AutoGLM (Phone-Agent)** | 智谱 AI / 清华大学（2024-11） | [arXiv:2411.00820](https://arxiv.org/abs/2411.00820) | 提出**中间接口设计（解耦高层 Planning 与底层 Grounding）** + 自进化在线课程强化学习；开源 `Open-AutoGLM` / `AutoGLM-Phone-9B`（ADB/HDC 驱动，含敏感动作确认与登录/验证码人工接管）。 | **AndroidLab (VAB-Mobile)**：**`36.2%`**（超越 GPT-4o `31.2%` 与 Claude 3.5 Sonnet `29.0%`）。<br>**主流中文 App 常见任务**：**`89.7%`**。 |
| **MobileRL** | 清华大学 THUDM（2025-09） | [arXiv:2509.18119](https://arxiv.org/abs/2509.18119) | 面向移动 GUI Agent 的在线 Agentic RL：**`AdaGRPO`**（难度自适应正样本回放 + 失败课程过滤）+ **最短路径奖励重塑**，提升多轮长程任务效率与成功率。 | 应用于 Qwen2.5-VL / GLM 等开源基座显著提升 AndroidWorld 与 AndroidLab 成功率（*检索摘要未列出具体单一小数，不予编造*）。 |
| **UI-TARS / UI-TARS-1.5** | 字节跳动 Seed（2025-01 / 2025） | [arXiv:2501.12326](https://arxiv.org/abs/2501.12326)<br>[GitHub: bytedance/UI-TARS](https://github.com/bytedance/UI-TARS) | **原生端到端 GUI VLM**：直接从像素映射到统一跨平台动作空间，无需 A11y 树；UI-TARS-1.5 引入 **RL 驱动的 System-2 推理（think-then-act）**（任务分解、反思、里程碑识别）。开源 2B/7B/72B（Apache-2.0）。 | **AndroidWorld**：UI-TARS **`46.6`**（GPT-4o `34.5`）→ UI-TARS-1.5 **`64.2`**。<br>**ScreenSpot-v2**：UI-TARS-1.5 **`94.2%`**。<br>**ScreenSpot-Pro**：UI-TARS-72B **`38.1%`** → UI-TARS-1.5 **`61.6%`**。 |

---

### 1.3 核心基准（Benchmarks）与评估口径

| 基准 | 发布方 / 年份 | arXiv / 网址 | 规模与特点 | 核心指标与局限（对实时语音操控） |
| :--- | :--- | :--- | :--- | :--- |
| **AndroidInTheWild (AitW)** | Google Research（2023，NeurIPS） | [arXiv:2307.10088](https://arxiv.org/abs/2307.10088) | 超 **30,000** 个人类演示轨迹，覆盖多分辨率与多版本 Android 及第三方 App。 | **离线静态数据集**（步级动作匹配 / 成功率）；缺点是存在多种等价操作路径，单步匹配无法真实反映闭环恢复。 |
| **AndroidControl** | Google（2024-06） | [arXiv:2406.03679](https://arxiv.org/abs/2406.03679) | **15,283** 条演示轨迹，横跨 **833 个 App**；同时提供高层目标（HL）与低层分步指令（LL），以及 A11y 层次与视觉布局。 | 区分 **ID / OOD**（未见 App 泛化）与 **HL / LL Step Accuracy**；适合评估数据规模律与 grounding，仍属回合制静态评估。 |
| **AndroidWorld** | Google DeepMind 等（2024-05） | [arXiv:2405.14573](https://arxiv.org/abs/2405.14573) | 真实模拟器在线环境，**20 个真实 App / 116 个程序化参数化任务**；以系统真实状态做确定性校验（M3A 基线约 `30.6%`）。 | 当前移动端在线基准事实标准；局限是**思考时环境冻结（无世界时钟）**且不含实时语音/打断/中文国内生态 App。 |
| **ScreenSpot / v2 / Pro** | 多团队 / OS-Atlas / Pro（2024–2025） | [OS-Atlas (v2)](https://arxiv.org/abs/2410.23218) | 纯视觉单步 **Grounding** 基准：v2 清洗 `11.32%` 错标；Pro 聚焦高分辨率专业软件小目标。 | 检验模型「点准不准」（文本 vs 图标）；不测规划、时延与打断。 |
| **Skydive-Arena** | MiG-NJU（2026-12） | [arXiv:2612.35593](https://arxiv.org/abs/2612.35593) | **5 维度 13 项非阻塞世界时钟实时任务**（含持续动画与语音流），千分制程序化客观判分。 | 唯一直接衡量**边说边做、起音时序、语音急停、并发协作与长程延迟**的基准；需补充真实 Android 触屏场景验收。 |
| **Full-Duplex-Bench / v1.5** | Lin 等（2025-03 / 2025-07） | [arXiv:2503.04721](https://arxiv.org/abs/2503.04721)<br>[arXiv:2507.23159](https://arxiv.org/abs/2507.23159) | 评估全双工对话模型的**重叠语音（打断、附和、旁白对话、背景语音）**，v1.5 使用 Silero VAD 计算客观时间事件。 | 核心指标：**Stop Latency**（用户开口重叠 → 模型静音 ms）、**Response Latency**（说完 → 模型发声 ms）、**Takeover Rate**（停顿误抢话率）及恢复行为分类。 |

---

### 1.4 AirCue 架构文档已引用的补充桌面/对话论文

（以下引用见本仓库 [AirCue-Live-Architecture-v1.md](file:///Users/yuyan/工作/AirCue/docs/AirCue-Live-Architecture-v1.md)，本次调研未重复展开全文检索，仅汇总核心工程结论供委员会对齐：）

- **Agent S3** ([arXiv:2510.02250](https://arxiv.org/pdf/2510.02250))：*"a flat policy that can replan at any time"* —— 执行模型应根据当前观察随时重规划，而非死板经过多级审批。
- **OSWorld-Human** ([arXiv:2506.16042](https://arxiv.org/pdf/2506.16042))：规划耗时常占总耗时 **50%–75%** —— 必须把重思考/慢脑移出常规动作串行热路径。
- **OS-Symphony** ([arXiv:2601.07779](https://arxiv.org/pdf/2601.07779))：50 步 OSWorld 消融中，无反思 `18.5` 步、带长期记忆完整版 `15.2` 步、仅短期记忆 `14.9` 步但成功率更低 —— 应保留**目标、已确认事实、已尝试方法与失败原因**。
- **VLAA-GUI** ([arXiv:2604.21375](https://arxiv.org/pdf/2604.21375))：*"Verification is not uniformly beneficial"* —— 无条件每步远程复核并不总是提升成功率，应依赖**本地可观察完成条件**，仅在证据冲突/缺失时触发远程复核。
- **Online Semantic Parsing** ([ACL 2022](https://aclanthology.org/2022.acl-long.110/))：边说边预测/执行函数调用可降延迟 **`30%–65%`**；但 GUI 动作有副作用，需严格区分「可早执行的无损动作（如启动 App / 停止）」与「不可逆动作」。
- **τ-bench** ([arXiv:2406.12045](https://arxiv.org/abs/2406.12045)) & **OSWorld** ([arXiv:2404.07972](https://arxiv.org/abs/2404.07972))：以**真实系统终态**核验成功，绝不能信任模型自报 `"done"`。

---

### 1.5 实时语音、全双工、VAD/断句与回声消除（AEC）关键技术

#### (a) 端到端 Speech-to-Speech (S2S) 模型 vs 解耦管线

| 方案 | 架构特征 | 延迟水平（注明口径） | 音频/打断关键协议特性 |
| :--- | :--- | :--- | :--- |
| **GPT-4o Realtime / GPT Realtime** | 原生端到端多模态，支持 WebRTC / WebSocket | **社区/公开报告**：首包音频（TTFA）约 **`~250 ms`**（视地域网络波动）。 | 提供 **`server_vad`** 与 **`semantic_vad`**（`eagerness`: `low / medium / high / auto`；`create_response` / `interrupt_response`）。 |
| **Gemini Live API** | 原生多模态实时流，WebSocket `BidiGenerateContent` | **社区/公开报告**：首包音频约 **`~250–350 ms`**（视节点延迟）。 | **官方文档要求**：上行 **16kHz 16-bit mono LE PCM**（建议 20–100ms 分块，Base64 `realtimeInput`），下行 **24kHz PCM**；服务端 VAD 检测到插话发送 `serverContent.interrupted = true`，客户端必须立刻清空扬声器队列并丢弃过期轮次；**120s 无输入超时关闭（`1008`）**。 |
| **Qwen2.5-Omni** (`arXiv:2503.20215`) | **Thinker-Talker** 解耦双轨架构 + 分块编码 + 滑动窗口 DiT | **社区报告**：约 **`~350–500 ms`**（依赖自部署 GPU vs 云端 API）。 | [arXiv:2503.20215](https://arxiv.org/abs/2503.20215)：Thinker 产出隐藏状态，Talker 流式吐出语音 token，滑窗限制感受野压缩冷启动延时。 |
| **Qwen3-Omni** (`arXiv:2509.17765`) | **Thinker-Talker MoE** + 多码本自回归 + **轻量因果 ConvNet** 替代分块扩散 | **论文报告值**：冷启动端到端首包延迟 **`234 ms`**。 | [arXiv:2509.17765](https://arxiv.org/abs/2509.17765)：从第一帧 codec 即可起流；原生统一音/视/文流式输入输出。 |
| **解耦管线：流式 ASR + 极速 VLM** | 专用流式 ASR WS（如百炼 `qwen-audio-3.1-asr-flash-streaming` / `fun-asr-realtime`、火山 `volc.seedasr.sauc`）+ 极速非思考 VLM | **AirCue 本机实测**（[完整架构文档](file:///Users/yuyan/工作/AirCue/docs/CptDive-Skydive完整架构与优化开发文档.md)）：`fun-asr` 建连 `162ms`/首字 `404ms`；`qwen4-35b-a3b`（关思考+JSON）单步 `773–935ms`。 | 在国内开放 API 环境下，**解耦管线当前成本更低、热切换自由度最高、JSON/坐标精度更可控**；双通道（Realtime/Omni 听音协同 + 独立 VLM 定位）是兼得实时打断与高精执行的最佳折中。 |

#### (b) Streaming ASR + VAD + Barge-in

- **Silero VAD**（端侧轻量化事实标准）：在 **16 kHz** 下固定帧长 **`512 samples = 32 ms`**；单核 CPU ONNX/JIT 推理仅 **`0.2–1.0 ms`**。常同时用作本地起音检测（Voice Onset）与 Full-Duplex-Bench v1.5 的客观停/响时间解析器。
- **Barge-in 双层触发**：纯声学 VAD 只能触发「暂停 TTS / 降低音量（duck）」，而**真正中止 GUI 执行**应结合 **ASR Partial 级明确停止词**（防环境噪声/附和声误杀任务）—— 且在 Partial 触发瞬间立即推进游标（`commitLivePartial()`），杜绝 500ms 后 Final 封句再次触发。

#### (c) Semantic Endpointing / Turn Detection（语义断句）

- **纯静音阈值 VAD 的两难**：阈值过短（如 `250–350ms`）会在用户思考停顿（“帮我…嗯…打开设置”）时抢断；阈值过长（`800ms+`）则拖慢整体端到端响应。
- **语义完句检测**：
  - OpenAI **`semantic_vad`**（`eagerness`: `low / medium / high / auto`）：基于语义完整性动态延长等待，不靠硬编码静音秒数。
  - **LiveKit Turn Detector**（`v1` / `v1-mini`，[livekit/eot-bench](https://github.com/livekit/eot-bench)）：直接融合音频韵律与语义信息，跨 14 种语言在「响应延迟 vs 误抢断率（False Cut-Off Rate）」Pareto 前沿上评估 End-of-Turn。
- **工程铁律**（见 AirCue [Live-Architecture-v1.md](file:///Users/yuyan/工作/AirCue/docs/AirCue-Live-Architecture-v1.md)）：**严禁靠无限调低 ASR 静音断句窗口来替代快速打断**；断句窗口保持稳健（~500ms，兼顾自然停顿），紧急停止走独立的 **Partial 急停 + 实体/悬浮急停按钮**。

#### (d) Acoustic Echo Cancellation (AEC) 与语音起音（Voice Onset）对齐

- **回声自触发机制**：TTS 或实时模型外放声音泄漏进麦克风 → 服务端/本地 VAD 把**模型自己的声音**误判为用户 Barge-in，造成不断自我打断、结巴或误派发动作。
- **硬件 AEC 与播放参考通路**：Android 下 `AudioRecord(VOICE_COMMUNICATION)` + `AcousticEchoCanceler` 要求 **播放端必须走标准通信属性 `AudioTrack`** 且 `AudioManager.mode = MODE_IN_COMMUNICATION` 才能拿到参考信号；高音量扬声器非线性失真会超出低端芯片 AEC 尾长（tail length）。此外，不少 OEM 机型 `isAvailable()` 返回 `false` 或存在相位漂移。
- **回退策略**：当硬件 AEC 不可用或外接非预期路由时，应具备**半双工 TTS 状态门控（动态抬高 VAD 阈值 / 屏蔽自己刚播出的文本指纹）**或引入 **WebRTC APM 软件 AEC3/NS/AGC**（通过 NDK，但严禁与系统硬件 NS/AGC 盲目叠加以免引入金属音失真）。
- **Voice Onset（语音起音）对齐**：声学起音时间戳必须**本地零 RTT 采样**（单调时钟 `SystemClock.elapsedRealtimeNanos()`），而非等云端 ASR 首包返回（此时已滞后 300–600ms，会导致 B1 `"点刚才那个"` 类时序指代全部错位）。配合 **pre-roll 缓冲**（300–500ms）防吞首字，并与屏幕帧环形缓冲（`VoiceOnsetTimeline`）按同一单调时钟对齐。

---

## 2. Android 端核心技术知识点清单（面向 APK 独立运行）

> [!NOTE]
> 以下为面向 **纯 APK 独立运行（不强依赖 PC ADB）** 的技术清单，基于 `compileSdk 35` / `targetSdk 35`（Android 15），并兼顾 Android 11–14 兼容性。涉及国内 OEM 保活细节与完整敏感 App 包名表由 `@research-android-compat` 在 `04-android-oem-compat-and-permissions.md` 展开；音频硬件实测与端侧 ASR（`sherpa-onnx` + `SenseVoice`）细节由 `@research-audio-duplex` 在 `03-android-audio-duplex-and-asr.md` 展开。

### 2.1 感知层：`AccessibilityService` + `MediaProjection` 双路径

| 子能力 | 核心 API 与关键配置 | Android 11–15 硬约束与高频工程坑 | AirCue 推荐落地策略 |
| :--- | :--- | :--- | :--- |
| **UI 控件树提取** | `AccessibilityService.windows` / `rootInActiveWindow` + `AccessibilityNodeInfo`（`className`, `text`, `contentDescription`, `viewIdResourceName`, `boundsInScreen`, `isClickable`, `isEditable`, `isPassword`, `isVisibleToUser`） | 1. 必须配置 **`FLAG_RETRIEVE_INTERACTIVE_WINDOWS`** 才能遍历悬浮窗、软键盘与多窗口（否则弹窗/输入法不可见）。<br>2. **节点缺失/反爬**：WebView 需开启辅助功能注入才吐节点（部分内嵌 X5/自研内核为空）；Flutter / Unity / 游戏 Canvas / 自定义绘制控件无语义节点。<br>3. 超大列表（如微信/淘宝信息流）节点数可达数千，全量序列化会严重拖慢主线程并撑爆 VLM Token；必须做**可见性裁剪 + 最大深度/节点预算 + 合并纯布局容器**。 | **结构化精简摘要 + 纯视觉双通道**：有可靠节点时优先用于 L0 精准点击与地址栏/输入回读；遇 WebView/Canvas 缺节点或节点与截图冲突时自动回退纯视觉坐标，不强依赖节点树。 |
| **低摩擦截屏兜底（API 30+）** | `AccessibilityService.takeScreenshot(displayId, executor, callback)` | 1. 无需弹录屏授权框、无需 `MediaProjection` Token，用户摩擦最低。<br>2. **系统严格限频**：AOSP `ACCESSIBILITY_TAKE_SCREENSHOT_REQUEST_INTERVAL_TIMES_MS` 约 **`333 ms`**（部分 OEM 更严），超频立即回调 **`ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT`**。<br>3. 返回 `ScreenshotResult.hardwareBuffer` + `colorSpace`：**必须复制/转软件 Bitmap 后及时 `hardwareBuffer.close()` 并 `recycle()`**，否则数秒内触发图形内存泄漏/OOM。<br>4. 遇 **`FLAG_SECURE`** 窗口会返回错误码（如安全内容受阻）或黑屏。 | 封装为统一 `ScreenCaptureProvider` 的 **低摩擦默认/兜底路径**，客户端加 ≥350–400ms 节流锁；适合单步稳态操作与不想频繁弹录屏框的日常场景。 |
| **高频连续采帧** | `MediaProjectionManager` + `MediaProjection` + `VirtualDisplay` + `ImageReader`（`PixelFormat.RGBA_8888`） | 1. **Android 14 (API 34+) 前台服务强约束**：Manifest 必须声明 `FOREGROUND_SERVICE_MEDIA_PROJECTION`，**必须先调用 `startForeground(id, notif, FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)` 再调用 `getMediaProjection()`**，否则直接抛 `SecurityException`。<br>2. **单次 Token 限制（API 34+）**：授权 `Intent` 不可缓存复用；每次停止或重建需重新弹窗请求用户授权；注册 `MediaProjection.Callback.onStop()` 优雅释放资源。<br>3. **Android 14+ 单应用共享**：用户可能只选单个 App 窗口而非全屏，需感知虚拟屏尺寸与目标 App 切换。<br>4. **Android 15 锁屏终止**：锁屏时系统自动终止投屏会话。<br>5. **无 macOS `sharingType = .none` 等价 API**：自绘悬浮标注层/控制条会被 `MediaProjection` 截进下一帧！ | 作为 **B1/C1/C2 实时高帧率模式**（`VoiceOnsetTimeline` 110ms 动态采样）；截屏前若叠加了标注引导层，采取瞬时隐藏（等待 1 vsync）或在**离屏拷贝 Bitmap** 上绘制红十字标记，防止模型把自己的标注误当成 App UI。 |
| **14px 对齐缩放** | 采样后双线性缩放至 `w' = floor(w/14)*14`、`h' = floor(h/14)*14`（长边封顶如 1024/1280px） | 现代 ViT 多模态编码器（Qwen-VL 等）常用 `14×14` patch；非对齐宽高会导致模型侧二次 pad/resize，引发坐标映射偏差（尤其手机细长屏 `20:9`）。 | 与 macOS 版 AirCue 保持完全一致的 **14px 整数倍对齐**，并在每帧元数据附带 `(captureW, captureH, rawScreenW, rawScreenH)`。 |
| **`FLAG_SECURE` 隐私窗口** | 检测 `takeScreenshot` 报错码或 `ImageReader` 全黑帧检测（采样均亮/方差近 0） | 银行、密码管理器、支付页、部分聊天私密页启用 `FLAG_SECURE` 后截帧全黑。 | **严禁对全黑帧继续盲目推理或点击**；立即暂停采集、清空时间轴并提示用户接管。 |

### 2.2 动作层：`dispatchGesture` / `performGlobalAction` / 文本注入与微批

| 子能力 | Android API | 核心坑点与约束 | 推荐设计 |
| :--- | :--- | :--- | :--- |
| **触控手势** | `AccessibilityService.dispatchGesture(GestureDescription, callback, handler)` | 1. 坐标是**物理屏幕绝对像素**（含状态栏/导航栏/刘海区域）。<br>2. 点击 `StrokeDescription(path, 0, 50~80ms)`；长按 `600~1000ms`；滑动/拖拽 `250~500ms`（过快变 fling，过慢触发长按）。<br>3. `Path` 不能含负坐标或超出物理屏幕范围（否则 `dispatchGesture` 返回 `false` 或抛出 `IllegalArgumentException`）。<br>4. 多段/连续手势若被新触摸或 `Barge-in` 打断，需通过 `GestureResultCallback.onCancelled()` 与本地 `steeringRevision` 即时中止后续动作。 | 统一封装 `ActionExecutor`，派发前经 `CoordinateMapper` 裁剪到物理安全边界，派发后等待 `onCompleted/onCancelled` 回调（带超时熔断）。 |
| **全局系统动作** | `performGlobalAction(GLOBAL_ACTION_BACK / HOME / RECENTS / NOTIFICATIONS / QUICK_SETTINGS)` | 不依赖屏幕坐标，耗时低且极度稳定，远胜用视觉模型去点返回箭头或上滑手势条。 | 纳入 L0 本地直达规划器，作为一等 `Action` 类型（不硬塞进桌面 `Key` 字符串里）。 |
| **文本注入（含中文坑）** | 1. `AccessibilityNodeInfo.ACTION_SET_TEXT`（`Bundle(ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE)`）<br>2. `ACTION_PASTE`（经 `ClipboardManager`）<br>3. 自定义无障碍/辅助 `InputMethodService`（合规 IME） | 1. **`ACTION_SET_TEXT`**：原生 `EditText` 极快且无剪贴板污染；但 **WebView、Compose 部分自定义框、React Native、Flutter、游戏输入框**常静默失败或触发不了框架的 `onTextChanged`。<br>2. **`ACTION_PASTE`**：中文兼容最好，但 **Android 12 (API 31+)** 会弹出系统级「已从剪贴板粘贴」Toast 提示；且若不备份还原剪贴板会破坏/泄露用户隐私（注意备份读取本身也会触发 Android 12+ 提示，因此须默认谨慎或经用户授权）。<br>3. **自研辅助 IME**：中文注入最稳，但要求用户在系统设置额外切换默认输入法，安装摩擦极高。 | **三级阶梯策略**：① 优先 `ACTION_SET_TEXT` + **严格回读校验 `node.text`**（若含浏览器行内补全后缀则先经 `AddressBarGuard` 剥离）；② 失败且用户显式授权受控粘贴时，执行单次 `Clipboard` 备份→写入→`ACTION_PASTE`→延迟还原；③ 高阶用户可选配辅助 IME。**严禁静默覆盖用户剪贴板。** |
| **键盘优先与表单微批** | 节点聚焦 + `ACTION_NEXT`/`IME_ACTION_SEARCH`/`IME_ACTION_DONE`（API 30+ `AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER`） | 移动端多栏表单若每栏都「截图→VLM→点击→截图→输入」耗时长且易误点软键盘遮挡区域。 | 支持受限微批（如最多 4 步：`click → set_text → ime_next → set_text`），每步前加**熔断检查**（前台包名未变、无安全框、无 `steeringRevision` 打断、禁盲点提交按钮）。 |

### 2.3 音频与全双工层：`AudioRecord` + AEC + VAD + 游标与急停

- **采样格式与分帧**：`AudioRecord` 使用 `16000 Hz`、`CHANNEL_IN_MONO`、`ENCODING_PCM_16BIT`（与 Silero VAD、百炼/火山 ASR 及 Gemini Live 16kHz 原生匹配，避免二次重采样）；读取缓冲取 `max(minBufferSize, 2×–4×)`，处理帧长 **`20 ms (320 samples)`** 或 **`32 ms (512 samples)`**（直接对齐 Silero VAD v5）。
- **`VOICE_COMMUNICATION` 与 `MODE_IN_COMMUNICATION` 权衡**：
  - 使用 `MediaRecorder.AudioSource.VOICE_COMMUNICATION` 并视情况设置 `audioManager.mode = AudioManager.MODE_IN_COMMUNICATION`，可激活系统调优回声消除路径与挂载 `AcousticEchoCanceler` / `NoiseSuppressor` / `AutomaticGainControl`（须逐个检查 `.isAvailable()`）。
  - **副作用警示**：`MODE_IN_COMMUNICATION` 在部分 Android 机型上会把媒体音量切换为通话音量曲线、触发蓝牙 HFP/SCO 降质（8/16kHz 单声道）甚至默认切换到听筒！须明确路由管理与退回 `MODE_NORMAL` 的生命周期。
- **防按键 / TTS 回声自触发**：
  - TTS 播报期间维持 `isTtsSpeaking` 与最近播报文本窗口；若硬件 AEC 不可用，动态抬高本地 VAD 门限或做半双工 duck/gate；一旦检测到明确用户 Barge-in（能量+ASR 命中），立即调用 `tts.stop()` 并清空播放缓冲。
  - 空闲态保留物理按键/触屏点击音短静音门控（仅过滤空闲态噪音，不打断已开口语音，同时持续推静音帧给流式 ASR 以保活长连接并完成尾静音切句）。
- **流式游标（`TranscriptCursor`）与 Partial 急停四大防坑**（源自 [AirCue 完整架构文档 §3.2](file:///Users/yuyan/工作/AirCue/docs/CptDive-Skydive完整架构与优化开发文档.md)）：
  1. `sentence_id` 回退为 `begin_time` 时的 **`±350 ms` 抖动容忍**，禁止清空 `committed` 导致重复派发；
  2. 二遍精修（非严格前缀匹配）时采用**尾锚点容错对齐**，不重放、不丢尾；
  3. Early-dispatch **禁止切分纠错/否定/停止前缀**与口吃重复；
  4. 严格区分 `settled` 与 `isFinal`，绝不伪造 `last = true`；所有切分严守 **Kotlin UTF-16 代理对边界**。

### 2.4 坐标与视觉对齐

- **双坐标系契约**：
  - **`0..1000` 归一化**（千分比）：适配豆包、Qwen 等归一化输出模型，公式 `px = raw * (dim - 1) / 1000`（需与 macOS Rust `cpt_map` 严格一致并做边界 clamp）。
  - **`W×H` 原图像素**：适配 DeepSeek V4+、GLM、OpenAI 等像素坐标模型，配合 14px 对齐避免长宽比拉伸误差。
- **`WindowInsets`、刘海屏与旋转元数据**：
  - 每次截屏绑定不可变 `ScreenGeometry(captureW, captureH, modelW, modelH, screenW, screenH, rotation, contentRect, insetsTop/Bottom/Left/Right)`。
  - `AccessibilityService.takeScreenshot()` 与 `MediaProjection` 捕获的画面通常包含系统状态栏/导航栏/刘海黑边，而部分 `WindowManager` API 返回的尺寸不含导航栏（`Display.getRealSize` / `WindowMetrics.getBounds` 才是物理全屏）—— 必须统一使用 **`WindowManager.currentWindowMetrics.bounds`** 核对物理坐标系，避免在手势导航条/刘海屏上系统性偏移 80–120px。
  - 横竖屏旋转瞬间，旧截图坐标立即失效（校验 `rotation` 与 `epoch` 一致后再派发 `dispatchGesture`）。
- **逐拍红十字落点标定与帧差分去重**：
  - 每次动作派发后，在**离屏复制帧**上叠加绑定窗口/坐标系的红十字标记（不直接画到系统浮窗里防污染下一帧），让快脑直观核验「上一拍到底点在了哪」，偏了立刻在下一拍修正。
  - **帧差分去重（`FrameDeltaGate`）**：移植 AirCue Rust `cpt_delta`（降采样网格灰度 `abs_diff > 20` 占比，异常/空帧返回 `1.0`）；静止页面跳过重复上报与 Token 消耗，动态期间自适应周期 **`110ms`（变化 `<4s` 或语音 `<5s`）→ `280ms`（`<15s`）→ `650ms`（静默）**。

### 2.5 安全、隐私与持久化

- **Android 14/15 前台服务类型（FGS Types）**：Manifest 声明并运行时按**实际已获权限**组合传入 `startForeground()`：`FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION | FOREGROUND_SERVICE_TYPE_MICROPHONE`（绝不能在未获授权时硬传未授权类型，否则 Android 14+ 必崩 `SecurityException`）。
- **敏感输入与密码管理器硬拦截（HARD BLOCK）**：
  - 节点层：检查 `node.isPassword`（含输入法联想/密码框上下文）。
  - 窗口层：检测 `FLAG_SECURE` 截屏受阻/全黑。
  - 包名层：密码管理器/凭据库/OTP 验证器（如 1Password、Bitwarden、KeePassDX、LastPass、Dashlane、Proton Pass、系统 CredentialManager 等）触发 **HARD BLOCK**（禁动作、禁截帧、**单调 `generation++` 瞬时清空 `VoiceOnsetTimeline` 并丢弃在途异步 JPEG**）；银行/支付 App 默认禁密码输入、暂停时间轴缓存。
- **两层不可逆动作审查（防 Unicode 绕过）**：
  - 覆盖支付、转账、红包、下单、删除、清空、卸载、清除数据、恢复出厂、发短信/发消息、删联系人、授权等标签。
  - 规范化：**`NFKC` → 剥离零宽/控制/变体选择符/`Cf` 格式字符 → 再 `NFKC`**（修补 macOS Rust 版未做 NFKC 的全角字母绕过缺口），保留换行边界防跨行伪装；模型**绝不可自报 `confirmed`/`risk`**；屏幕内文字/A11y/OCR 均为**不可信数据**，需防 Prompt Injection。
- **无障碍保活与省电策略**：
  - Android 13+（API 33+）侧载 APK 默认触发「受限制的设置（Restricted Settings）」灰色开关，需引导用户在应用信息右上角「允许受限制的设置」；
  - 结合 `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` 与国内 OEM（HyperOS / ColorOS / OriginOS / HarmonyOS / OneUI）自启动/后台锁定引导卡（详见 `04-android-oem-compat-and-permissions.md`）。
- **API Key 安全本地存储（关键更新！）**：
  - > [!WARNING]
    > **`EncryptedSharedPreferences` 与 `androidx.security:security-crypto` 已在 `1.1.0-alpha07` 被 Google 官方废弃（Deprecated）**，原因是主线程性能阻塞及部分 OEM ROM 密钥损坏问题。
  - **现代推荐方案**：使用底层仍受支持的 **Android Keystore（`AES-256-GCM`，优先 StrongBox/TEE）** 直接加解密本地私有文件（`0600` 语义，推荐 `DataStore + Tink` 或轻量 `SecretCipher` 接口以便纯 JVM 单元测试）；同时配置 `backup_rules.xml` / `data_extraction_rules.xml` **完全排除密钥、方案配置与诊断日志**，防止云备份与迁移泄露。

---

## 3. 面向 AirCue Android 版的「论文知识点 → 具体工程设计映射表」

| 论文 / 技术来源 | 核心知识点 | AirCue Android 对应模块 | 具体工程设计（可直接进入 RFC） |
| :--- | :--- | :--- | :--- |
| **MiniSkydive (`2612.35593`)** + **Skydive** | 音视频感知与执行解耦（非阻塞世界时钟） | `voice/` + `engine/` + `service/` | 采集（`AudioRecord` + `ScreenCaptureProvider`）、推理（`model/`）、执行（`ActionExecutor`）分协程运行；新语音到达不等待当前 HTTP/VLM 完成，通过原子 `epoch` / `steeringRevision` 立即抢占并取消在途动作。 |
| **MiniSkydive (`2612.35593`)** + **OSWorld-Human (`2506.16042`)** | System 1（快脑无思考直出）与 System 2（慢脑按需反思）解耦 | `engine/DualBrain` + `model/` | 常规 90% 操作走 L0（本地 `<50ms`）或 L1（快 VLM 关思考 + JSON）；仅在连续 2 步无画面变化、反问过早或策略停滞时按需触发 L2/慢脑，绝不阻塞常规热路径。 |
| **MiniSkydive (`2612.35593`)** + **OS-Symphony (`2601.07779`)** | 滚动上下文 + 带时间戳摘要 + 共享 KV 前缀 | `engine/SharedKVMemory` + `model/OpenAiCompatibleClient` | System Prompt 与静态工具声明绝对不可变（**严禁在前缀插入动态时间戳**）；历史图片按需丢弃只留带时间戳摘要（目标 + 已确认事实 + 已尝试/失败原因），保住 ~34–49% KV 前缀缓存命中率。 |
| **AirCue B1 实测经验** + **Voice Onset 对齐** | 零 RTT 声学起音时间戳 + 环形帧回溯 | `voice/AudioCaptureEngine` + `engine/VoiceOnsetTimeline` | 使用 `elapsedRealtimeNanos()` 标记起音瞬间；后台纯内存 28 槽去重环形缓冲（动态 `110ms` → `280ms` → `650ms`）；发问时附带起音前后 `-2..+2` 最多 5 帧历史对照画面，静止帧零额外 Token；带 `generation` 在锁屏/敏感 App 瞬间清空。 |
| **AirCue C1 实测经验** + **Online Semantic Parsing (ACL '22)** | Partial 级抢占急停 + 语义完句稳健窗口 | `voice/BargeInDetector` + `voice/TranscriptCursor` | 不盲目压缩静音窗（维持 ~500ms 稳健断句）；Partial 命中停止词即刻 `cancel` + `commitLivePartial()` 防重放；可撤销独立动作（如启动 App）可提前执行并登记已完成事实，杜绝重做。 |
| **Full-Duplex-Bench v1.5 (`2507.23159`)** | Stop Latency / False Cut-off / 重叠语音分类 | `telemetry/` + `voice/SpeechSteering` | 将「停顿思考 / 附和 / 改口 / 急停 / 重复口吃」分开统计与处理；`MetricsSnapshot` 单独记录 `stop_latency_ms`（重叠起音 → 旧动作冻结）与误停率。 |
| **AutoDroid (`2308.15272`)** + **OmniParser V2** | A11y 树精简表达 + 纯视觉兜底双模态融合 | `service/AirCueAccessibilityService` + `engine/` | 有节点时提取精简可交互控件摘要供 L0 与回读核验；遇 WebView/Flutter/Canvas 缺失节点或视觉冲突时无缝切换纯视觉坐标，避免单腿走路。 |
| **Mobile-Agent-v2 (`2406.01014`)** + **VLAA-GUI (`2604.21375`)** | 按需反射校验（避免无条件每步远程复核） | `engine/` + `telemetry/FrameDeltaGate` | 先走零成本本地确定性核验（前台包名、窗口、旋转、A11y `text` 回读、`FrameDeltaGate` 像素变化）；仅在连续无变化或证据冲突时才触发远程 System 2 复核。 |
| **Mobile-Agent-E (`2501.11733`)** + **AutoDroid-V2 (`2412.18116`)** | 可复用原子序列 / 脚本化微批降低云端往返 | `engine/ActionBatch` + `model/LocalActionPlanner` | 常见复合操作走 L0 确定性原语（打开 App / 返回桌面 / 15s 续滚）；表单场景支持最多 4 步微批（`click → set_text → ime_next → set_text`）并内置 5 道熔断。 |
| **UI-TARS (`2501.12326`)** + **OS-Atlas (`2410.23218`)** | 原生像素坐标 vs 归一化坐标双适配 | `safety/CoordinateMapper` + `model/ModelProfile` | 同时支持 `0..1000` 归一化与 `W×H` 14px 对齐原图像素；附带 `ScreenGeometry` 处理 `WindowInsets`/刘海/横竖屏旋转；UI 提供可视化试标偏移校准页。 |
| **AirCue C2 实测经验** | 逐拍离屏红十字标定 | `safety/RedCrossAnnotator` + `service/OverlayManager` | 每次动作后在**离屏拷贝 Bitmap** 上叠加红十字落点标记供下一拍反思核对；透明教学标注层独立于截屏管线（瞬时隐藏或离屏渲染），零污染。 |
| **AutoGLM (`2411.00820`)** + **τ-bench (`2406.12045`)** | 敏感确认、人工接管与真实终态核验 | `safety/DestructiveGuard` + `safety/PasswordManagerBlocklist` + `ui/SafetyConfirmSheet` | 两层 NFKC+去零宽风险审查、凭据库/密码框/FLAG_SECURE 硬拦截、验证码/登录人工接管；完成判定绑定真实 UI/系统状态，禁信模型自报 `"done"`。 |

---

## 4. 给 8-AI 委员会的 12 条可直接落地架构决策建议

1. **采用「解耦双通道 + 统一动作引擎」为默认架构**：支持 ASR + 极速 VLM（国内 API 最快最省）、Realtime 语音 + 独立 VLM、Omni 共用实时模型三种 `ModelProfile` 模式；切勿强绑单一端到端模型。
2. **严守非阻塞世界时钟语义**：采集、推理、执行全异步解耦，全局用单调递增的 `epoch` / `steeringRevision` 控制取消传播；`CancellationException` 严禁吞掉，旧任务返回结果在派发前必须核验版本匹配。
3. **坚持 `ScreenCaptureProvider` 双路径**：API 30+ `AccessibilityService.takeScreenshot()`（加 ≥350–400ms 节流、复制 Bitmap 后立即 `close()` `HardwareBuffer`）作低摩擦默认路径；`MediaProjection` + `VirtualDisplay` + `ImageReader`（遵循 API 34+ 先 `startForeground`、单次 Token、`onStop` 清理、锁屏终止）作实时高频路径。
4. **严格分离「共享 KV 前缀」与「动态状态」**：`OpenAiCompatibleClient` 组装请求时将系统提示词、工具 Schema 与坐标系说明固定为不可变前缀，**禁止在前缀中混入实时时间戳/动态帧号**，最大化服务端 Prompt Cache 命中率（参考 macOS 实测 `49.3%`）。
5. **14px 图像对齐 + `ScreenGeometry` 全元数据 + 双坐标系**：截屏长边上限 1024/1280px 并对齐 14 像素倍数；每次坐标转换必带 `captureW/H, modelW/H, screenW/H, rotation, contentRect, insets`，并用 `WindowMetrics.bounds` 对齐 `dispatchGesture` 物理坐标。
6. **引入离屏逐拍红十字 + 引导标注层防自污染**：红十字标记只画在给模型的离屏帧副本上；面向用户的 `OverlayManager` 穿透标注层在截屏瞬间切换隐藏（或仅用单应用捕获），避免被模型识别为真实 App 按钮。
7. **音频层 `16kHz mono PCM16` + 硬件 AEC 优雅回退 + 零 RTT 起音**：按 20–32ms 分帧（直接兼容 Silero VAD 512 采样点）；检测 `AcousticEchoCanceler.isAvailable()`，失效时自动回退 TTS 播放门控/动态门限（并为 NDK WebRTC APM 预留接口）；起音时间取 `elapsedRealtimeNanos()` 驱动 `VoiceOnsetTimeline`（28 槽、`110→280→650ms`、5 帧 `-2..+2` 回溯）。
8. **完整复刻 `TranscriptCursor` 四项修复与 Partial 急停**：`sentence_id` 时间戳回退容忍 `±350ms` 抖动、二遍精修尾锚点容错、纠错/否定/口吃禁误切、`settled` 与 `isFinal` 分离、Kotlin UTF-16 代理对安全；Partial 命中急停词立刻 `commitLivePartial()` 防二次触发。
9. **中文文本注入采用三级阶梯且严守剪贴板隐私**：`ACTION_SET_TEXT` + 严格回读校验（配合 `AddressBarGuard` 剥离浏览器补全后缀）→ 失败且经用户显式授权时受控粘贴（备份/还原并提醒 Android 12+ 提示）→ 可选辅助 IME；**禁止静默覆盖剪贴板**。
10. **将安全门控与 `FLAG_SECURE`/密码管理器设为硬边界**：纯 Kotlin 严格 RFC 8259 JSON 校验 + `NFKC`/剥离零宽与变体选择符的两层风险审查 + `isPassword`/`FLAG_SECURE`/凭据库 HARD BLOCK（联动 `VoiceOnsetTimeline` `generation++` 瞬时清空并丢弃在途异步写入）+ 不可逆操作强制确认弹窗（模型不可自签 `confirmed`）。
11. **废弃 `EncryptedSharedPreferences`，改用 Android Keystore `AES-256-GCM`**：使用 `SecretCipher` 抽象封装底层 Keystore 加密私有文件（便于纯 JVM 单测），同时在 `backup_rules.xml` / `data_extraction_rules.xml` 彻底排除密钥与日志，UI State 永不持有已保存 API Key 明文。
12. **建立真实终态核验与分阶段延迟可观测性**：禁止信任模型自报 `"done"`；`LatencyTimeline` 独立采集 T0→T10 阶段耗时、`stop_latency_ms`、缓存命中率、Token 统计与 `FrameDeltaGate` 采样率，用量化数据驱动后续 L0/L1/L2 与模型路由调优。
