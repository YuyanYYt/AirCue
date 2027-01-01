<p align="center">
  <img src="docs/assets/aircue-logo.png" width="124" height="124" alt="AirCue Logo" />
</p>

<h1 align="center">AirCue</h1>

<p align="center">
  <strong>你开口说话，它看懂屏幕并替你操作</strong><br />
  面向 <strong>macOS 14+</strong> 与 <strong>Android 11–16</strong> 的开源实时语音视觉助手
</p>

<p align="center">
  <a href="https://github.com/YuyanYYt/AirCue/releases/latest">
    <img src="https://img.shields.io/badge/macOS-v0.7.1-007AFF?style=flat-square&logo=apple&logoColor=white" alt="macOS v0.7.1" />
  </a>
  <a href="https://github.com/YuyanYYt/AirCue/releases/tag/android-v0.1.1-preview.1">
    <img src="https://img.shields.io/badge/Android-v0.1.1--preview.1-22C55E?style=flat-square&logo=android&logoColor=white" alt="Android v0.1.1-preview.1" />
  </a>
  <a href="#基准测试skydive-arena">
    <img src="https://img.shields.io/badge/Skydive--Arena%20Core%205-855.2%20%231%20OSS-16A34A?style=flat-square" alt="Skydive-Arena Core 5 855.2 #1 OSS" />
  </a>
  <a href="#致谢与开源协议">
    <img src="https://img.shields.io/badge/License-Apache--2.0-0969DA?style=flat-square" alt="License: Apache-2.0" />
  </a>
</p>

<p align="center">
  <strong>简体中文</strong> | <a href="README.en.md">English</a>
  &nbsp;&nbsp;&nbsp;
  <a href="#快速上手">快速上手</a> /
  <a href="#基准测试skydive-arena">基准测试</a> /
  <a href="#架构与源码构建">架构与构建</a>
</p>

---

<a name="核心特性"></a>

**AirCue** 将实时语音与屏幕视觉结合，自主完成点击、输入、滑动、动态目标追踪与屏幕标注协作，全程可随时开口打断。双端开放模型接入，支持官方 GPT 订阅直连与任意 OpenAI 兼容视觉模型，所有凭据仅保存在本机。

<table>
  <tr>
    <td width="50%" valign="top">
      <strong>全双工语音与随时打断</strong><br />
      macOS 支持 <code>gpt-live-1.2</code>、WebRTC 与流式 ASR，开口即冻结旧动作，<kbd>Esc</kbd> 全局急停。
    </td>
    <td width="50%" valign="top">
      <strong>既可点也可圈</strong><br />
      macOS 普通模式直接组合桌面操控与透明屏幕标注，气泡自动反色避让，录屏可见。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <strong>开放多模型与 GPT 订阅直连</strong><br />
      原生 OAuth 订阅直连带 5 层配额保护，自由混搭豆包、百炼、DeepSeek 或 Ollama。
    </td>
    <td width="50%" valign="top">
      <strong>本地安全核与动态视觉</strong><br />
      macOS 本地 Rust 安全审查耗时 <code>&lt; 1 ms</code>，20Hz 移动追踪与 5 帧时间轴回溯，密钥纯本机隔离。
    </td>
  </tr>
</table>

[查看 macOS 与 Android 的完整功能说明](docs/FEATURES.md)

---

<a name="支持平台与快速下载"></a>

## 快速上手

| 平台 | 当前版本 | 系统要求 | 技术栈 | 下载与教程 |
| :--- | :--- | :--- | :--- | :--- |
| **macOS 桌面端**（正式版） | `v0.7.1`（`main`） | macOS 14+ · Apple Silicon | Swift 5 · AppKit · Rust | [GitHub Releases](https://github.com/YuyanYYt/AirCue/releases/latest) · [安装与配置](docs/MACOS.md) |
| **Android 移动端**（最新预览） | `android-v0.1.1-preview.1`（正式版 `android-v0.1.0`） | Android 11–16（兼容 HarmonyOS 4.x / EMUI，不支持 NEXT 5.0+） | Kotlin · Jetpack Compose · 无障碍服务 | [直链下载最新 APK](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.1-preview.1/AirCue-Android-v0.1.1-preview.1.apk) · [下载与配置](docs/ANDROID.md) |
| **Windows 桌面端** | 开发中 | Windows 11 x64 | WinUI 3 · .NET · Rust | [开发分支与构建说明](https://github.com/YuyanYYt/AirCue/blob/feat/windows-aircue/windows/README.md) |

<a name="macos-快速安装"></a><a name="快速安装"></a><a name="macos-模型配置"></a><a name="模型配置"></a>

### macOS

[安装与权限](docs/MACOS.md) · [模型配置与坐标校准](docs/MACOS.md#macos-模型配置)

1. 下载 `AirCue-v0.7.1-macos-arm64.dmg` 拖入 `Applications`（本地签名包首次拦截请在「隐私与安全性」点「仍要打开」）。
2. 点击顶部菜单栏图标 → **系统权限**，开启辅助功能、屏幕录制与麦克风。
3. 在 **模型方案** 中登录官方 `GPT 订阅` 或填写任意视觉模型 API；用 <kbd>⌥ 空格</kbd> 对话、<kbd>⌃⌥ 空格</kbd> 中途插话、<kbd>Esc</kbd> 急停。

<a name="方式二让-ai-助手帮你安装配置"></a>

<details>
<summary>让本机 AI 助手自动帮你安装配置与校准坐标系（展开提示词）</summary>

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

</details>

<a name="安卓版下载与配置"></a>

### Android

[安装校验、权限与保活](docs/ANDROID.md)

1. 安装最新预览版 [`android-v0.1.1-preview.1.apk`](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.1-preview.1/AirCue-Android-v0.1.1-preview.1.apk)（或稳定回退版 [`android-v0.1.0.apk`](https://github.com/YuyanYYt/AirCue/releases/download/android-v0.1.0/AirCue-Android-v0.1.0.apk)）。
2. 进入底部 **权限** 页开启无障碍服务（Android 13+ 侧载需先在应用信息右上角允许受限制的设置）、麦克风与电池无限制。
3. 进入 **模型方案** 页选择内置预设（DeepSeek / 千问 / 豆包 / 智谱 / OpenAI / Ollama），填入密钥保存即可。

---

## 基准测试（Skydive-Arena）

在 [Skydive-Arena](https://github.com/MiG-NJU/MiniSkydive/blob/main/skydive-arena/README.zh-CN.md) 的 13 项任务中，AirCue macOS v0.7.1 在 **B1、C1、C2、E2、E3 五项核心任务**上的平均分为 **855.2 / 1000**，在下图所列开源项目中排名第一。

AirCue、MiniSkydive、Baseline CUA、Open-Skydive 和 Freefall 使用同一视觉模型 `DeepSeek-V4.1-Flash`。其余项目使用各自的模型，分数仅供参考。

<p align="center">
  <img src="docs/assets/benchmark-evolution.png" width="100%" alt="AirCue 版本演进与 Token 减少率对比图" />
</p>

<p align="center">
  <img src="docs/assets/benchmark-leaderboard-v071.svg" width="100%" alt="AirCue v0.7.1 核心 5 题横向对比图" />
</p>

[查看版本回归、逐题得分、评测方法与 macOS 时延](docs/BENCHMARKS.md)

---

<a name="架构概览"></a>

## 架构与源码构建

[macOS 模块与构建环境](docs/MACOS.md#架构概览) · [Android 模块与构建环境](docs/ANDROID.md#架构概览)

<p align="center">
  <img src="docs/assets/architecture-overview.svg" width="100%" alt="AirCue 双端统一实时架构与本地安全边界" />
</p>

<a name="源码构建"></a>

<details>
<summary>macOS 源码构建与离线测试（Swift 5 / Rust >= 1.85）</summary>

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

</details>

<details>
<summary>Android 源码构建与签名校验（JDK 21 / Android SDK 35）</summary>

```bash
git checkout feat/android-aircue
cd android

# 自动运行单元测试、Kotlin 编译、lintDebug、assembleDebug 与 APK 签名校验
./verify.sh
```

</details>

---

<a name="致谢"></a><a name="开源协议"></a>

## 致谢与开源协议

感谢 **南京大学 MiG 实验室（[MiG-NJU / MiniSkydive](https://github.com/MiG-NJU/MiniSkydive)）** 开源 [**Skydive-Arena**](https://github.com/MiG-NJU/MiniSkydive/blob/main/skydive-arena/README.zh-CN.md) 实时交互基准与技术报告，为桌面智能体架构演进提供了客观的定量评测标尺。

AirCue 采用 [Apache License 2.0](LICENSE)。第三方组件遵循各自的许可证。
