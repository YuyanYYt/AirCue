# Install and configure AirCue with an AI agent

[简体中文](INSTALL_AGENT.md) · [Copy the prompt](../README.en.md#install-with-an-ai-agent) · [Manual installation](../README.en.md#installation)

**Tell your assistant which language you speak and whether you already use a model provider.** For example, “I speak English and have a vision API, but I need help choosing speech recognition.” You can also ask it to install the app now and finish configuration later.

You handle macOS approvals, provider sign-in and secret entry. The assistant handles downloads, verification, non-secret fields and troubleshooting. The Chinese labels below match the app.

## Instructions for the assistant

Check what you can do on this Mac. Complete the steps you can perform directly. With chat alone, walk the user through one action at a time and wait for the expected result. With terminal access alone, complete local checks and installation, then give the user the exact fields and values to enter. Report only what you could verify.

### 1. Check the Mac and install the app

1. Open **About This Mac** and check for **Apple silicon and macOS 14 or later**. Alternatively, run `sw_vers -productVersion` and `sysctl -n hw.optional.arm64` (expect `1` on Apple silicon). Use the UI if shell access is restricted. This build cannot run on Intel Macs or other operating systems.
2. Check Applications and any running copy of AirCue. Reuse a suitable installation. Before upgrading, explain the version change, obtain approval, quit the old copy and keep a recoverable backup. Preserve profiles, credentials, history and unsaved work.
3. Open the [latest official release](https://github.com/YuyanYYt/AirCue/releases/latest) and record its tag. Download `AirCue-v*-macos-arm64.zip` and `SHA256SUMS.txt` from that same release into a new empty directory. Skip the automatic source archives. No compiler or developer tools are needed.
4. Run the following in that directory. It checks just the ZIP, so there is no need to download the DMG. Stop if the checksum file is missing, the archive is ambiguous or the hash differs.

```sh
(
  set -eu
  set -- AirCue-v*-macos-arm64.zip
  test "$#" -eq 1 && test -f "$1" || exit 1
  expected=$(awk -v name="$1" '$2 == name {print $1}' SHA256SUMS.txt)
  actual=$(shasum -a 256 "$1" | awk '{print $1}')
  test -n "$actual"
  test "$actual" = "$expected"
  ditto -x -k "$1" unpacked
  plist=unpacked/AirCue.app/Contents/Info.plist
  test "$(plutil -extract CFBundleIdentifier raw "$plist")" = com.aircue.mac
  plutil -extract CFBundleShortVersionString raw "$plist"
)
```

5. Check for success and match the printed version to the selected tag. Copy `unpacked/AirCue.app` to `/Applications`. Let the user handle any administrator prompt. Open the installed copy. Check for the AirCue icon in the menu bar at the top of the screen. There is no Dock icon.
6. v0.6.2 is locally signed without Apple notarization. A checksum only confirms that the file matches the release manifest. If macOS cannot verify the developer, explain the risk. A user who trusts the source can follow [Apple’s instructions](https://support.apple.com/en-us/102445) to choose **System Settings → Privacy & Security → Open Anyway**. Stop if macOS reports damage or malware. Keep Gatekeeper, quarantine and device management protections in place.

### 2. Choose a setup

Ask “What language will you speak? Do you already use a model provider?” Use the user’s existing provider where possible. Choose one path based on the answer.

| User’s needs | Select in 模型方案 (Model Profiles) | Check before proceeding |
| --- | --- | --- |
| Streaming speech or a language other than Mandarin | **ASR + 视觉 → 语音识别 → WebSocket** and a separate vision model | Confirm streaming transcription events and language support. WebRTC may also work. Verify recognition with a live test. |
| Chinese HTTP transcription | **ASR + 视觉 → 语音识别 → HTTP** and a separate vision model | Requires a compatible `/audio/transcriptions` API (defaults to `language=zh`). |
| Mandarin with a single vision API | **ASR + 视觉 → 语音识别 → 系统听写**, return via **方案**, then open **视觉模型** | AirCue uses `zh-CN` for macOS dictation. Speech needs no separate key. Vision still requires an image-capable API. |
| Live conversation and interruption during actions | **WebRTC → 实时模型**, then **视觉模型 → 共用实时模型** (shared) or **独立视觉模型** (separate) | Confirm SDP negotiation and live transcription. For a shared model check real-time image input and vision WebSocket support. Pair voice-only services with a separate vision model. |

**No API access yet?** Ask if the user wants to set it up now. Offer an official provider link, the relevant pricing and the capabilities needed for their language and region. Let them sign in, activate access and create their own key. Do not purchase credits or enable paid plans. If they defer, continue local checks and list what is missing.

**Example for an existing Alibaba Cloud Model Studio account** · Consult the provider’s [API key guide](https://www.alibabacloud.com/help/en/model-studio/get-api-key) and [vision examples](https://www.alibabacloud.com/help/en/model-studio/qwen-vl-compatible-with-openai). In **视觉模型**, choose **Chat**, use the workspace and region’s `base_url` including `/compatible-mode/v1`, and enter a vision model ID such as `qwen3-vl-plus` if available to that account. Check current availability. For other providers use their official documentation.

### 3. Configure models and API access

1. Open **AirCue → 模型方案 → 空白导入** (new blank profile) from the menu bar. Enter a unique name in **方案名称**. To start from an existing profile choose **复制** (duplicate). Select the mode above. Use **方案** to return to the profile overview.
2. Check the provider’s official documentation and account access. Show the user the purpose, provider, protocol, base URL and model ID for each service. Explain who receives audio, transcripts or screen images and what may incur charges. Fetching models, saving a profile that warms a connection and testing can all contact providers. Obtain consent before those steps.
3. Check speech and vision settings independently. Select the protocol and fill in the URL and model before key entry. Changing endpoints can clear unsaved key input.

| Field | What to enter |
| --- | --- |
| 视觉协议 · Vision protocol | Choose `Chat` for `/chat/completions` or `Responses` for `/responses`. Check image input, streaming and support for the selected tool calls or JSON output. |
| 服务地址 · Service URL | Use the API base URL with any required version and provider path. Use HTTPS for cloud services. Avoid dashboard URLs, credentials in URLs and unresolved placeholders. |
| Speech WebSocket | Use the HTTPS base URL in **服务地址**. Supply a custom `wss://` URL in **直连地址** or leave it blank for automatic discovery. Use **转写模型** if a separate transcription model is required. |
| 模型 ID · Model ID | Enter the exact API identifier. **获取** (Fetch) queries the model list. Type the ID manually if `/models` is unavailable. A listing alone cannot verify vision or WebRTC support. |
| 坐标系 · Coordinate space | Automatically pick the matching option for the vision model so the user does not have to guess: choose **`0..1000 归一化`** for normalized-coordinate models (e.g., `Doubao-Seed`, `Qwen-VL`), or **`原图像素 W×H`** for native image-pixel models (e.g., `DeepSeek`, `GLM`, `OpenAI`)—also set it in the **视觉定位** card if a dedicated grounding provider is used. If unsure, verify and adjust during the Calculator annotation test below. |
| API 密钥 · API key | Pause observation and control while the user enters the key in AirCue’s secure field. If a key is already saved, leave it blank to keep it. Profiles with the same endpoint can share a key. Confirm the impact before replacing one. |

4. The WebRTC **信令地址** (signaling URL) can usually stay blank. Check **允许实时模型看画面** before saving. It may be on by default. Turn it off unless the user consents to sharing the screen with that real-time provider. The vision model can still receive screenshots. Skip the screen test if the user declines all image sharing. See [model configuration](../README.en.md#model-configuration) for advanced options.
5. Once listening and any task have stopped, click **保存并启用** (Save & Enable). Check for **方案已生效** (profile active). **已保存，请补充…密钥** means the indicated service still needs a key.

Keep keys out of chat, scripts, command history, screenshots and logs. Do not read credential files or the clipboard. Use the UI for onboarding. `--configure-stdin` can replace a shared key and leaves the model ID empty for a new endpoint.

### 4. Confirm permissions

Open **AirCue → 系统权限 → 去授权** (Permissions → Grant). Explain each permission and let the user approve the installed copy of AirCue. Accessibility allows keyboard and mouse control. Screen Recording allows visual input. Microphone enables voice. System dictation also needs **系统语音识别** (Speech Recognition). Reopen the app if prompted, then click **重新检查** (Recheck).

## Verify the setup

- **Local checks** · Confirm the installed path, version, menu-bar icon and **系统权限**. Optionally run `/Applications/AirCue.app/Contents/MacOS/AirCue --status` for the primary model and credential flags. `Model: (unset)` means the primary model is missing. With system dictation, check Speech Recognition separately even if `VoiceKey: true`.
- **Live test & coordinate calibration** · With consent, hide credentials and private windows, then open Calculator in basic mode. Note the current **引导标注** (Guide Mode) setting, turn it on in **控制台** (Console) and return to Calculator. Use the voice shortcut shown in **系统权限** or the microphone button. Ask the user to say “Circle the number 7 without clicking it” in their configured language. For Mandarin, try “帮我圈出数字七，不要点击”. Check the transcript, the marker position and that the displayed number stayed the same. **If the box lands visibly off-target from key 7**, switch **坐标系** (`0..1000 归一化` ↔ `原图像素 W×H`) under **模型方案 → 视觉模型**, save, and re-test once until the highlight lands cleanly on 7. Stop listening and restore the original setting. This verifies speech, screen annotation, and coordinate-space alignment without performing live clicks.
- **Troubleshooting** · For missing speech check the mic, language and permissions. For authentication errors verify endpoint, region, key and model access. For a missing route check API protocol and path. If transcription works but marking fails, check screen permission, image input and output format. If markers land systematically off-target, switch the **坐标系** option. Redact errors and avoid repeated billable retries.
- **Handoff** · Report version and path, permissions, active profile and coordinate space, actual inference and the voice-to-screen calibration result. Mark each as passed, failed or untested and give the next step. If you only saw local status or a model list, mark inference as untested.
