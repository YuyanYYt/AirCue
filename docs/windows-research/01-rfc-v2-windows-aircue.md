# RFC-v2 FINAL — AirCue Windows Port Architecture (Read-Only Consensus Freeze)

> **Chair Disclosure (Input Truncation & Honesty):** In the prompt payload delivered to `14-chair-rfc-consensus`, `RFC-v1.key_findings[5]` was truncated mid-item 5 (items 5–8 of the UI list cut off), `10-critic-security.required_changes` was truncated inside item 7, and **Critics #2, #3, and #4 were completely truncated and not delivered**. No quotes, objections, or ballots are fabricated for undelivered critics. Every delivered objection from `10-critic-security` (7×P0, 5×P1) is explicitly resolved below, and every repo line reference was re-verified read-only inside `/Users/yuyan/工作/AirCue-windows` (`feat/windows-aircue` @ `9a9a08a`, v0.6.4). Existing macOS `Sources/` (72 files, 53,335 LOC) remain untouched.
>
> **Status:** `CONDITIONAL_FREEZE_PENDING_TRUNCATED_CRITIQUES` — Safe to begin Stage 4a/4b implementation once Board confirms no additional `BLOCK_UNTIL_FIXED` items exist in Critics #2–#4.

---

## 1. Frozen Repository & Directory Layout (`/Users/yuyan/工作/AirCue-windows`)

- **Unchanged macOS tree (FROZEN):** `Sources/` (72 files, 53,335 LOC), `Tests/` (55 entries), `Resources/`, `Scripts/`, `build.sh`, `docs/*.md` (outside `docs/windows-research/`).
- **`Core/` (shared Rust core — `edition = "2024"`, `rust-version = "1.85"`, deps: `serde`, `serde_json` only):**
  - `Core/Cargo.toml` (`crate-type = ["staticlib", "cdylib", "rlib"]`; default `/MD` dynamic CRT documented alongside opt-in `+crt-static` release profile/feature decision — see §3)
  - `Core/Cargo.lock`
  - `Core/cpt_core_ffi.h` (cross-platform C ABI: frozen 6 exports + 3 additive `*_platform` exports)
  - `Core/cpt_hid_mac.h` (`#ifdef __APPLE__` macOS IOKit HID helpers, `Core/CptCore.h:28-209`)
  - `Core/CptCore.h` (macOS umbrella: `#include "cpt_core_ffi.h"`, `#ifdef __APPLE__` zlib `cpt_gunzip` `lines 13-26`, `#include "cpt_hid_mac.h"`; zero changes to `build.sh:59`, `Scripts/test-core.sh:14`, `Scripts/build-vision-tests.sh:13`)
  - `Core/src/lib.rs`, `Core/src/tokenizer.rs`, `Core/src/platform_windows.rs` (new)
- **`windows/` (.NET 9 / C# 13 solution):**
  - `windows/global.json`, `windows/Directory.Build.props` (`RestorePackagesWithLockFile=true`, `TreatWarningsAsErrors=true`, `Nullable=enable`), `windows/Directory.Packages.props` (Central Package Management, pinned versions; _implementation note: scaffold uses explicit per-`.csproj` versions documented in `Directory.Build.props` with `ManagePackageVersionsCentrally=false`_), `windows/AirCue.Windows.sln`
  - `windows/src/AirCue.Core/` (`net9.0`, pure C#, `packages.lock.json`):
    - `Abstractions/` (exact 10 OS interfaces)
    - `Interop/` (`NativeCoreBridge.cs` via `[LibraryImport("cptdive_core")]`, `CoreStartupSelfTest.cs`)
    - `Security/` (`EnforcementDecision.cs`, `Redactor.cs`, `PromptSanitizer.cs`, `StrictJsonOptions.cs`, `UrlSecurityPolicy.cs`)
    - `Storage/` (`LocalFilesLayout.cs`, `RunStore.cs` SQLite WAL 7 tables, `TimelineWriter.cs`)
    - `Domain/` (Action, Observation, ReviewCard, ModelProfile, Preferences, Trace, DiveError)
    - `Protocol/` (`CoordinateSpaceProbe.cs`, `CanonicalJsonSerializer.cs`, `RequestBudgetGate.cs`, `EndpointPolicy.cs`, `HttpPlannerClient.cs`)
    - `Realtime/` (`DuplexOmniWSPeer.cs`, `NullWebRTCPeer.cs`, `RealtimeClient.cs`)
    - `Speech/` (cloud WS ASR protocol codecs, PCM16 silence/resampling framing helpers)
    - `Engine/` (`SessionEngine.cs`, `R2DraftState.cs`, `SendAttemptLedger.cs`, `OpaqueTaskContext.cs`, `StepFence.cs`, `ActionBatch.cs`, `ProgressGuard.cs`, `DestructiveGuard.cs`, `ActionFeedback.cs`, `LongHorizonEngine.cs`, `VoiceOnsetTimeline.cs`)
    - `Vision/` (`VisualCaretDetector.cs`, `HeaderVisualFingerprint.cs`, `KeyboardInputGuard.cs`, `ArithmeticVerificationGuard.cs`)
    - `Memory/` (`WorkingMemory.cs`, `LongTermMemory.cs`, `SharedKVMemory.cs`)
  - `windows/src/AirCue.Platform.Windows/` (`net9.0-windows10.0.22621.0`, `packages.lock.json`, `NativeMethods.txt`):
    - `Capture/`, `Imaging/`, `Accessibility/`, `Input/`, `Workspace/`, `Policy/`, `Shell/`, `Security/`, `Audio/`, `Interop/` (`NativeDllGuard.cs`)
  - `windows/src/AirCue.App/` (`net9.0-windows10.0.22621.0`, WinUI 3, `WindowsPackageType=None`, `packages.lock.json`):
    - Composition root, 8 Fluent 2 UI surfaces, `Direct2D`/`DirectComposition` overlay HWND, `WindowAffinityGuard.cs`
  - `windows/tests/AirCue.Core.Tests/` (`net9.0`, `packages.lock.json`, references `AirCue.Core` ONLY + fakes)
  - `windows/native/cptdive_webrtc/` (Phase 2 C ABI stub header `cpt_webrtc_ffi.h` + build doc; _scaffold path: `windows/native/cpt_webrtc_stub/`_)
  - `windows/packaging/` (`app.manifest` PerMonitorV2, `app.manifest.uiaccess` template, `sign-windows.ps1`)
  - `windows/scripts/` (`build-core-windows.sh`, `verify-static.py`)
- **`.github/workflows/windows.yml`** (new — no `.github/` exists today)
- **`docs/windows-research/`** (`RFC-v2-FINAL.md`, parity matrix, WebRTC/packaging/Win11 hardware validation runbook)

### Acyclic Dependency DAG

```text
Core (native Rust leaf: cptdive_core.dll)
  ▲
AirCue.Core (net9.0, P/Invoke only) ◄── AirCue.Core.Tests (net9.0, fakes only)
  ▲
AirCue.Platform.Windows (net9.0-windows10.0.22621.0)
  ▲
AirCue.App (composition root) ──► { AirCue.Core, AirCue.Platform.Windows }
```

---

## 2. Exact 10 OS Abstraction Interfaces (`AirCue.Core/Abstractions/`)

1. **`IScreenCapture`**: WGC `CreateForMonitor` + DXGI Desktop Duplication fallback (never `CreateForWindow`, so child popups/IME are captured), PerMonitorV2 virtual-screen rects, `DWMWA_EXTENDED_FRAME_BOUNDS` + `DWMWA_CLOAKED` filtering, native 1:1 RGBA ROI crop, meeting-app screen-share heuristic, fail-closed blank/protected frame detection.
2. **`IAccessibilityTree`**: MTA COM `IUIAutomation` + `CacheRequest` on dedicated MTA worker thread, Chromium/Electron warm-up, normalized `ControlRole`, `IsPassword`, `InvokePattern`, best-effort `ValuePattern`/`TextPattern` with OCR fallback.
3. **`IInputInjector`**: `SendInput` tagged with **per-process CSPRNG `dwExtraInfo` nonce**, virtual-screen coords, click/drag/scroll/Unicode text/clipboard fallback/keys; `WH_KEYBOARD_LL`/`WH_MOUSE_LL` physical-only tap timestamps filtering **both `LLKHF_INJECTED` and `LLKHF_LOWER_IL_INJECTED`** + hold-to-talk down/up + hotkey conflict scan. Must re-check focus, cancellation, `IsSecureDesktop`, and `HardBlock` **immediately before every multi-segment Unicode chunk**. Never claims zero `WM_MOUSEMOVE`/`WM_MOUSELEAVE` on cursor warp restore.
4. **`IAppWorkspace`**: `Shell:AppsFolder` + Start Menu `.lnk` + App Paths + `AssocQueryStringW` discovery, HWND/PID/title/AUMID snapshot, activate/close, `SHAppBarMessage` taskbar bounds, **`OpenProcessToken` (`TokenElevation` + `TokenIntegrityLevel`) UIPI elevation inspection**, and **self-PID/HWND exclusion** so AirCue can never automate its own UI.
5. **`IShellExecutor`**: `CreateProcessW` + Job Object (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, **forbid `BREAKAWAY_OK` / `SILENT_BREAKAWAY_OK`**, set `ACTIVE_PROCESS` cap and `JOB_OBJECT_UILIMIT_*` shatter-attack restrictions); `pwsh`/`powershell`/`cmd`; `30s`/`120s` timeouts; `16KB` head+tail ring (`32KB` total capture); `6144B` UTF-8 redacted output; `launchEpoch` race guard; **explicit env-var scrub denylist** (`*_KEY`, `*_TOKEN`, `*_SECRET`, `*_PASSWORD`, `AIRCUE_*`, `OPENAI_*`, `DASHSCOPE_*`, `ANTHROPIC_*`, `AWS_*`, `AZURE_*`, `GOOGLE_*`, `HTTP(S)_PROXY` override audit).
6. **`ISecretVaultAndPaths`**: DPAPI `ProtectedData.Protect` (`CurrentUser`) + **per-install `optionalEntropy` + `CRYPTPROTECT_UI_FORBIDDEN` + `CryptographicOperations.ZeroMemory` + strict NO plaintext fallback**; owner-only protected DACL; handle-based **`FILE_FLAG_OPEN_REPARSE_POINT` + `nNumberOfLinks == 1`** validation across **all ancestor dirs**, `credentials.json`, `preferences.json`, `history.sqlite3` (`-wal`/`-shm`), `Logs\`, and temp atomic-replace files; `/v1 <-> ""` and `"speech|<normEndpoint>"` keys; `%LOCALAPPDATA%\AirCue\` (and isolated `AirCue Dev` matching `Store.swift:75`); `WTSRegisterSessionNotification` **plus synchronous `OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS)` fail-closed to `secure=true`** on NULL/error/non-`"Default"` `UOI_NAME`, always `CloseDesktop`, plus canonical `QueryFullProcessImageNameW` denylist (`consent.exe`, `CredentialUIBroker.exe`, `LogonUI.exe`, `LockApp.exe`, `SecurityHealthHost.exe`); **clipboard privacy formats** (`ExcludeClipboardContentFromMonitorProcessing=0`, `CanIncludeInHistory=0`, `CanUploadToCloudClipboard=0`, `Clipboard Viewer Ignore`), `GetClipboardSequenceNumber()` guard, non-text format preservation; **single-instance mutex + current-user-SID named pipe (`PIPE_REJECT_REMOTE_CLIENTS`)**; `GetLastInputInfo` advisory.
7. **`IAudioCaptureAndGuard`**: WASAPI shared-mode capture + **even-byte PCM16 resampler** (never odd byte lengths), mic privacy status, Bluetooth HFP degradation warning, cloud WS ASR hook + optional Sherpa-ONNX (with SHA-256 weight pinning), `1.25s` physical-tap & secure-desktop guard, synchronous buffer purge hook called by `VoiceOnsetTimeline.reset()`.
8. **`IWebRTCPeer`**: Realtime stream events, frame/PCM16/data push, `IsAvailable`, URL-decoded query-secret validator; Phase 1 uses `DuplexOmniWSPeer` + `NullWebRTCPeer`; Phase 2 links `cptdive_webrtc.dll` (see §3).
9. **`IImageCodecAndOcr`**: WIC/managed PNG/JPEG/RGBA codec, `320×200`/`160×120`/`88×48` luma + `32×12` header fingerprint, RapidOCR PP-OCRv4 ONNX (pinned SHA-256 weights + `onnxruntime.dll` Authenticode check) w/ confidence + `Windows.Media.Ocr` fallback.
10. **`IPlatformPolicy`**: `os="windows"`, hotkey translation (`CMD -> CTRL`, `CMD+Q -> ALT+F4`, `CMD+[/] -> ALT+Left/Right`, `CMD+BACKSPACE -> DELETE | SHIFT+DELETE`) executed **strictly BEFORE** `cpt_validate_platform` + `cpt_review_platform`, protected/high-risk/opaque exe & AUMID lists, sensitive substrings, prompt hints.

*(Platform helper outside the 10 OS interfaces: `NativeDllGuard` calls `SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32 | LOAD_LIBRARY_SEARCH_APPLICATION_DIR)`, loads `cptdive_core.dll`, `onnxruntime.dll`, and Phase 2 `cptdive_webrtc.dll` by absolute path, and checks Authenticode signatures / pinned SHA-256 hashes.)*

---

## 3. Frozen `Core/` ABI, Header Split, Windows Security Rules & Phase 2 WebRTC Stub

### 3.1 C Exports (`Core/cpt_core_ffi.h`)

- **6 frozen macOS-compatible exports (ABI unchanged; default to `Platform::MacOS`):**
  - `char *cpt_validate(const uint8_t *bytes, size_t len);`
  - `char *cpt_review(const uint8_t *bytes, size_t len);`
  - `char *cpt_parse_dsl(const uint8_t *bytes, size_t len);`
  - `void cpt_free(char *value);`
  - `double cpt_map(uint16_t unit, double origin, double span);`
  - `double cpt_delta(const uint8_t *before, const uint8_t *after, size_t len);` — **wrapped in `std::panic::catch_unwind`** (fixes `Core/src/lib.rs:2035-2046`) + C# exact-length check.
- **3 additive platform-scoped exports (MANDATORY for Windows):**
  - `char *cpt_validate_platform(const uint8_t *bytes, size_t len, uint32_t platform_id);`
  - `char *cpt_review_platform(const uint8_t *bytes, size_t len, uint32_t platform_id);`
  - `char *cpt_parse_dsl_platform(const uint8_t *bytes, size_t len, uint32_t platform_id);`

> **Payload Truncation Note:** In the delivered prompt payload, the prose bullet for `cpt_parse_dsl_platform` and any subsequent subsections of §3 were truncated at `cpt_parse_dsl_p`. Nothing has been fabricated for the missing prose.

#### Approved Core FFI Declarations

```c
#define CPT_MAX_JSON_BYTES 65536u
#define CPT_PLATFORM_MACOS 1u
#define CPT_PLATFORM_WINDOWS 2u
#if defined(_WIN32)
#  define CPT_CALL __cdecl
#  if defined(CPT_CORE_STATIC)
#    define CPT_CORE_API
#  else
#    define CPT_CORE_API __declspec(dllimport)
#  endif
#else
#  define CPT_CALL
#  define CPT_CORE_API
#endif
CPT_CORE_API char *CPT_CALL cpt_validate(const uint8_t *bytes, size_t len);
CPT_CORE_API char *CPT_CALL cpt_review(const uint8_t *bytes, size_t len);
CPT_CORE_API char *CPT_CALL cpt_parse_dsl(const uint8_t *bytes, size_t len);
CPT_CORE_API char *CPT_CALL cpt_validate_platform(const uint8_t *bytes, size_t len, uint32_t platform_id);
CPT_CORE_API char *CPT_CALL cpt_review_platform(const uint8_t *bytes, size_t len, uint32_t platform_id);
CPT_CORE_API char *CPT_CALL cpt_parse_dsl_platform(const uint8_t *bytes, size_t len, uint32_t platform_id);
CPT_CORE_API void CPT_CALL cpt_free(char *value);
CPT_CORE_API double CPT_CALL cpt_map(uint16_t unit, double origin, double span);
CPT_CORE_API double CPT_CALL cpt_delta(const uint8_t *before, const uint8_t *after, size_t len);
```
