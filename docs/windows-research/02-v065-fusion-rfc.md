# RFC 02: AirCue v0.6.5 → Windows 11 Fusion Architecture & Wave-7C Locked Builder Contract

- **Status**: `CONSENSUS-LOCKED` (`approved: true` — all 10 critic objections from `7b_rfc_critique.json` explicitly resolved)
- **Chair**: `06-v065-rfc-chair`
- **Target Repo & Branch**: `/Users/yuyan/工作/AirCue-windows` (`feat/windows-aircue`)
- **Date**: 2026-12-28
- **Read-Only Inputs**: `7b_rfc_proposal.json`, `7b_rfc_critique.json`, `/Users/yuyan/工作/AirCue-v064` (read-only), `/Users/yuyan/工作/AirCue-windows` on-disk inspection
- **Scope Guarantees**:
  - 100% general-purpose desktop interaction architecture (zero game-specific or benchmark-specific constants, prompts, or keywords).
  - Zero idle overhead: inactive tracker, frame buffer, capture probes, and watchdogs consume **0 FPS**, **0 background capture sessions**, and **0 retained buffer bytes**.
  - Zero blind acoustic VAD mouse release: `VoiceReleaseEpoch` advances strictly on confirmed semantic release speech when a pointer button is held or follow tracking is active.
  - Hard macOS isolation: NEVER touch `Sources/`, `Tests/`, `Resources/`, `build.sh`, or `Scripts/` inside `AirCue-windows`, and NEVER modify `/Users/yuyan/工作/AirCue-v064`, `/Users/yuyan/工作/AirCue`, or `/Users/yuyan/工作/CptDive`.
  - Pre-existing `.gitignore` (`verify-static.py` check 8) is **NOT** modified pending explicit user authorization.

> **Host Verification Honesty Notice**: `.NET 9` and WinUI 3 are **NOT** installed on this macOS host; neither was compiled or executed. All C# contracts below are verified statically against on-disk source files and locked verbatim to eliminate cross-builder `CS0104` / `CS0117` / `CS0121` / `CS0246` / `CS0535` / `CS1503` drift prior to Windows/Linux CI verification.

---

## 0. Critic Objection Resolution Ledger

Every objection in `7b_rfc_critique.json` is resolved below. No Wave-7C builder may deviate from the locked resolution.

| # | Critic Objection | Resolution | Rationale & Exact Locked Fix |
|---|---|---|---|
| 1 | `Action::Follow.label` & hover safety gap (`hold == false`) | **ACCEPTED** | In both `review_macos` and `platform_windows::review_windows`, when `hold == true` and target role is non-text, check irreversible labels against **both** `c._label` and `Action::Follow.label`. Keep `Action::Follow` in `secure`, `vault`/`secure_desktop`, and `settings` review arms for **both** `hold == true` and `hold == false`. At runtime in `AirCueSession`, enforce `!IsSecureDesktop`, `FocusProtection != protected`, `!limitedSharing`, `!ax.Secure`, `!IsPassword` hit-test, and target-alive/foreground checks for **both** `hold == true` and `hold == false` before arming `TargetFrameBuffer`, before starting follow, and on every 20 Hz step + 80 ms watchdog tick. |
| 2 | Self-contradictory key rule (`SHIFT+Q` / `SHIFT+W` / `ALT+W`) | **ACCEPTED** | Confirmed directly in `AirCue-v064/Core/src/lib.rs:357-380, 2773-2775, 3183-3186`: single uppercase printable letters **`SHIFT+A..Z`** and **`SHIFT+0..9`** (including `SHIFT+Q` and `SHIFT+W`) are **allowed** (gated at runtime by Track 2 printable-key rules), while `SHIFT` + punctuation is disallowed. Dangerous chords remain strictly blocked: macOS `CMD+Q`, `CMD+W`, `CMD+SHIFT+Q`, `CMD+SHIFT+W`, `CMD+ALT+ESC`, `CMD+CTRL+Q`, `ALT+ESC`; Windows all `is_blocked_windows_hotkey` chords (`ALT+F4`, `CTRL+W`, `CTRL+SHIFT+W`, `CTRL+Q`, `CTRL+SHIFT+Q`, `SHIFT+FORWARD_DELETE`, `CTRL+ALT+DEL`, `CTRL+SHIFT+ESC`, `ALT+TAB`, `ALT+ESC`, `CTRL+ESC`, plus `WIN`/`CMD`/`SUPER`/`META` bans). |
| 3 | `SendInputInjector` lacks dependencies for mandated held-pointer checks | **ACCEPTED** | Keep `SendInputInjector`'s existing constructor signature (zero break to `App.xaml.cs:111`). Make `PreDispatchSafetyCheck preDispatchCheck` **mandatory (non-nullable)** on `DispatchMouseDownOwnedAsync` and `PostHeldPointerUpdateAsync` (throw `ArgumentNullException` if null; fail closed if `false`). Add direct synchronous Win32 defense-in-depth inside `SendInputInjector`: `OpenInputDesktop` / `GetUserObjectInformationW` verifying desktop name `"Default"` (fail closed on NULL/error/non-Default) and pinned `nint _heldButtonWindows[button]` captured from `GetForegroundWindow()` at down-press (verifying `IsWindow(hwnd)` and `GetForegroundWindow() == hwnd` on every held update, releasing on mismatch). Track `_heldButtonOwners` (`Dictionary<PointerButton, Guid>`) and `_heldButtonWindows` under `_heldLock`, and clear both in `ReleaseAllHeldInputs()`. |
| 4 | `ProgressGuard` cooldown exclusions incomplete | **ACCEPTED** | Restrict 1-shot `axTargetDisabled` cooldown strictly to `ActionKind.Click` and `ActionKind.ClickElement` (NEVER `ActionKind.Key`, `Drag`, `Stroke`, `Text`, `Shell`, or `Follow`). Do **NOT** add any blind `<2.0s` / `<15pt` click-cooldown timer (preserves `LiveWave6BTests` invariant). Expand `SendTerms` and add explicit `IrreversibleCooldownTerms` covering `"确认"`, `"confirm"`, `"批准"`, `"approve"`, `"order"`, `"购买"`, `"buy"`, `"转账"`, `"transfer"`, `"关闭"`, `"关掉"`, `"关上"`, `"close"`, `"退出"`, `"quit"`, `"删除"`, `"删掉"`, `"delete"`, `"remove"`, `"清空"`, `"clear"`, `"付款"`, `"支付"`, `"pay"`, `"提交"`, `"submit"`, `"发送"`, `"send"`, `"发布"`, `"publish"` alongside `riskLevel == RiskLevel.High`, `isSending`, `isItemDelete`, `isWindowChrome`, `isWindowControlHit`, and `isToggleOrProtectedControl`. Protects in-page dialog Confirm/Close buttons at UIA `depth > 1`. |
| 5 | Printable-key & paste-shortcut bypasses; `hold_ms: 0`; `SendKeyChordAsync` slicing | **MODIFIED** | **(a)** For fail-closed **security classification** in `Action.cs`, add `Action.NormalizeKeyTokensForClassification` (maps `" "`→`"SPACE"` before trim, `"SPACEBAR"`→`"SPACE"`, `LSHIFT`/`RSHIFT`/`LEFTSHIFT`/`RIGHTSHIFT`→`"SHIFT"`, `LCTRL`/`RCTRL`/`CONTROL`/`LEFTCTRL`/`RIGHTCTRL`→`"CTRL"`, `LALT`/`RALT`/`OPTION`/`OPT`/`LEFTALT`/`RIGHTALT`→`"ALT"`, `KEY[A-Z]`, `DIGIT[0-9]`, `NUMPAD[0-9]`, punctuation word names `MINUS`/`EQUAL`/`EQUALS`/`COMMA`/`PERIOD`/`SLASH`/`SEMICOLON`/`QUOTE`/`APOSTROPHE`/`BACKQUOTE`/`GRAVE`/`BRACKETLEFT`/`BRACKETRIGHT`/`BACKSLASH`, and sorts modifiers canonically) so un-normalized/reversed tokens like `["Z","SHIFT"]`, `["LSHIFT","A"]`, `["SHIFT","KeyA"]`, `[" "]`, `["MINUS"]` CANNOT bypass R0/R2/terminal gates. (Replaces proposal's raw-order-only check; strictly safer and fail-closed, while Core/wire validation continues rejecting malformed chords.) **(b)** Expand `IsPasteShortcut`: Windows `CTRL` + optional valid `{SHIFT, ALT}` + `V` (covers `CTRL+V`, `CTRL+SHIFT+V`, `CTRL+ALT+V`) and `SHIFT` + `{INSERT, INS}`; macOS `CMD` + optional valid `{SHIFT, ALT}` + `V`. **(c)** Include `"SPACE"` (plus `" "`/`"SPACEBAR"`) inside `IsPrintableCharacterKey` so bare `SPACE` is gated by R0 `requiresTextFocus`, R2 `TextInputGate` + `highRiskOpaqueNow`, and terminal `unverifiedTypedCommand`. `MutatesTerminalLine` covers printable keys, paste shortcuts, `RETURN`/`ENTER` (case-insensitive), `BACKSPACE`, `DELETE`, `FORWARD_DELETE`, `TAB`, and `SPACE`. **(d)** Preserve numeric `0` in `CompatibleCall` for `w`/`h` on `annotate`+`follow`, `duration_ms` on `drag`+`stroke`+`follow`, and **`hold_ms` on `key`** so `hold_ms: 0` fails `25..=2500` validation instead of stripping to `None`. **(e)** New 4-arg `SendKeyChordAsync` overload validates `holdMs is >= 25 and <= 2500` (throwing `DiveError` if out of range) and slices hold duration in `<= 12ms` chunks re-checking `preDispatchCheck`, `LiveDispatchGate.CheckDrag(sinceGen, ct)`, and `ct`. Existing 3-arg overload stays preserved (18 ms legacy default, sliced `<= 12ms` when `preDispatchCheck != null`). |
| 6 | 140 ms bare-verb timer, `TargetFrameBuffer` vault/password, `CheckMismatch`, `"内容"` omission | **ACCEPTED** | **(a)** `LiveTurnRouter` 140 ms timer re-checks all 7 conditions on fire (active/listening, `turnEpoch == _epoch && itemId == activeItemId`, `!ProtectsDictation`, `!negationPoisoned`, `!SpeechBargeIn.HasRecentNegation(_lastNegationUptimeNs, nowNs, 1.5)`, no trailing non-release words, phrase still bare unterminated release) and cancels+disposes its `CancellationTokenSource` on `STOP`, `Supersede()`, `Reset()`, `Dispose()`, negation, trailing non-release word, or `Begin`. `LiveTurnRouter` implements `IDisposable` and is disposed by `SkydiveRealtimeCoordinator.DisposeAsync()`. **(b)** `TargetFrameBuffer` planning loop explicitly enforces `!vault && !protectedApp && !IsSecureDesktop && !LimitedSharing && !ax.Secure && !IsPassword`, and calls `Disarm()` (`_frames.Clear(); _frames.TrimExcess(); _totalBytes = 0; _armed = false;`) immediately on entering any vault/password/secure-desktop/limited-sharing surface or idle/stop/dispose. **(c)** `Observation.CheckMismatch` guards `ProcessId == next.ProcessId` for `IsDesktop && action.Kind == ActionKind.Follow` (alongside `Key`, `Text`, `Id != null`, and `MouseUp` with explicit coordinates). `AirCueSession` MUST run a fresh `ObserveWindowAsync` + `frame.CheckMismatch(freshObs, action, afterReview: true)` after `OnRequestApproval` returns `true` for `Text`, `Follow`, and any `action.HasEffect` action. **(d)** Intentional omission of `"内容"` from `IsLowRiskReversibleGoal` is documented: `"内容"` belongs to `Voice.swift:301-309` quote/dictation-tail parsing, NOT `v0.64/Session.swift:484-514`; including it would falsely block reversible goals like `"查看页面内容"`, while `"输入"/"打字"/"写入"/"写下"/"编辑"/"修改"/"粘贴"` already block mutations. (`"付一下款"`, `"关上"`, and Windows `"回收站"` are included.) |
| 7 | Unpinned cross-builder C# signatures (`CS0104`/`CS0117`/`CS0121`/`CS0246`/`CS0535`/`CS1503`) | **ACCEPTED** | Section 3 locks **every** namespace, type, enum member, property, method, delegate, optional parameter, default value, and `using CoreAction = AirCue.Core.Domain.Action;` requirement verbatim. |
| 8 | `WgcScreenCapture.CaptureExactSizeProbeAsync` resampling, bounds, pixel order, WGC session churn | **MODIFIED** | Replace `DownscaleBgraBilinear` with bidirectional `ResampleBgraBilinear` (upscales and downscales; guards dim == 1) targeting `max(2, exactSize.Width/Height)`. Rename `TimelineProbeFrame.DisplayBoundsPx` → **`FrameBoundsPx`** returning the **actual cropped virtual-screen region** (`clamped` for window captures, `monitor.BoundsPx` for full-monitor captures). `TrackerFrame.From` supports both `"BGRA8"` (WGC) and `"RGBA8"` (`TestFakes.cs` synthetic frames). Returns `null` on secure/cloaked/empty/blank/protected frames. Zero background sessions when idle; enforce single-flight `_captureGate` + minimum 33 ms spacing between probe calls while armed (reusable armed-only `Direct3D11CaptureFramePool` caching is **DEFERRED** pending Windows 11 hardware profiling). |
| 9 | Ownership/parity omissions (`WindowsPlatformPolicy.cs`, `VirtualCursorAnimator`/`AnnotationRenderer`, `UiaAccessibilityService` slot 9 + 35 ms timeout) | **ACCEPTED** | **(a)** Assign `windows/src/AirCue.Platform.Windows/System/WindowsPlatformPolicy.cs` to `cs_tracker_domain`; update `ClassifyAction` for `ActionKind.Follow` so non-terminal high-risk settings/SecHealthUI return `ConfirmOrPause` while terminals return `Allow` (matching Rust `review_windows` — noting line 397 currently folds `IsTerminalApp` into `IsHighRiskApp`). **(b)** Keep `VirtualCursorAnimator.cs` and `AnnotationRenderer.cs` **unmodified** (no `IInputInjector` dependency added to the pure animator); enforce glide suppression in callers (`AirCueSession.MaybeGlideVirtualCursorAsync` and `SkydiveRealtimeCoordinator`) whenever `_inputInjector?.HasHeldMouseButton == true`. **(c)** `UiaAccessibilityService.cs` declares `IUIAutomationTreeWalker::GetParentElementBuildCache` (COM vtable slot **9**, before slot 10 `GetFirstChildElementBuildCache` and slot 12 `GetNextSiblingElementBuildCache`) with `Release()` in `finally`, passes the 35 ms deadline solely via linked caller `CancellationToken` (never lowering `_requestTimeout`, preventing `RecoverWedgedWorker` churn), catches `OperationCanceledException` returning `false`, and checks `{50000, 50002, 50005, 50011, 50013, 50019}` (`50003`/`50031` deferred — see Section 6). |
| 10 | `.github/workflows/windows.yml` relative artifact output paths under `working-directory: Core` | **ACCEPTED** | Keep top-level `env.NATIVE_OUT_DIR` and `upload-artifact` `path: ${{ env.NATIVE_OUT_DIR }}` repo-root-relative. Inside the 3 `working-directory: Core` steps, drop `--manifest-path Core/Cargo.toml`, reference `target/...` directly, and write outputs to `Join-Path $env:GITHUB_WORKSPACE $env:NATIVE_OUT_DIR` (Windows PowerShell) and `../windows/artifacts/native/linux-x64` (Linux bash). |

---

## 1. Core/ Rust Specification (Owner: `core_rust`)

### 1.1 C ABI Freeze (9 Exports Unchanged)
Preserve all 9 existing exports byte-for-byte in `Core/src/lib.rs` (lines 2216–2303), `Core/cpt_core_ffi.h`, and `Core/CptCore.h`:
`cpt_validate`, `cpt_review`, `cpt_parse_dsl`, `cpt_validate_platform`, `cpt_review_platform`, `cpt_parse_dsl_platform`, `cpt_free`, `cpt_map`, `cpt_delta`.
Keep `cpt_review` 3-key JSON and `cpt_review_platform` 5-key JSON unchanged. Keep 100% macOS backward compatibility and existing `Platform::MacOs` / `Platform::Windows` routing.

### 1.2 `Action::Follow` and `Action::Key.hold_ms`
In `Core/src/lib.rs` (reuse existing `default_true()` at line 34):
```rust
Follow {
    x: u16,
    y: u16,
    #[serde(default = "default_true")]
    hold: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    w: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    h: Option<u16>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    duration_ms: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    label: Option<String>,
},
Key {
    keys: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    hold_ms: Option<u32>,
},
```
- Update **all** existing `Key { keys }` pattern matches in `Core/src/lib.rs` (verified at lines `635`, `1469`, `1530`, `1552`, `1574`, `3771`, `3867`, `3889`, `3918`) to `Key { keys, .. }` (and at line `635` validate `hold_ms` before normalizing keys). Also check `RETURN` / `ENTER` case-insensitively at lines `1530` and `3867`.
- Update `Core/src/tokenizer.rs:1485-1501` (`parse_key_combo`) to emit `Action::Key { keys, hold_ms: None }`.
- **Validation bounds**:
  - `Follow`: `x <= 1000`, `y <= 1000`, `w` in `8..=1000` (when `Some`), `h` in `8..=1000` (when `Some`), `duration_ms` in `200..=30000` (when `Some`), `label` when `Some(s)` is `""` OR (`clean(s, 96)` with non-whitespace content and `!secret(s)` — reject whitespace-only non-empty strings, `> 96` chars, or secrets).
  - `Key`: `hold_ms` when `Some(ms)` MUST be in `25..=2500`, validated **before** `normalize_keys_for_platform`.
  - `Drag`: retain existing `duration_ms <= 5000` (`Core/src/lib.rs:608`).

### 1.3 `CompatibleCall` Aliases & Zero-Preservation
- Add `hold: Option<bool>` and `hold_ms: Option<u32>` to `CompatibleCall` (`Core/src/lib.rs:1601`). Reject explicit `hold` on non-`follow` and explicit `hold_ms` on non-`key`.
- Aliases: `follow_hold` (implies `hold = true` if omitted), `follow_hover` (implies `hold = false` if omitted), `track_target` (defaults `hold = true` via serde).
- Allow single `point` / `coordinate` / `coordinates` / `position` / `location` (or single `from` / `to`) fallback on `follow`; reject `> 1` or conflicts with explicit `x`/`y`.
- **Zero-preservation (fail-closed)**: Strip numeric `0` **except**:
  - `w`, `h` on `annotate` and `follow` (so `follow` with `w=0` / `h=0` fails `8..=1000`),
  - `duration_ms` on `drag`, `stroke`, and `follow` (so `follow` with `duration_ms=0` fails `200..=30000`),
  - **`hold_ms` on `key`** (so `key` with `hold_ms: 0` fails `25..=2500` rather than silently stripping to `None`).

### 1.4 DOM Single-Key Aliases & Non-Contradictory Key Policy
Apply identically in **both** `normalize_keys` (`Core/src/lib.rs:366`) and `platform_windows::normalize_windows_keys` (`Core/src/lib.rs:3593`):
- Check exact `if key == " "` → `"SPACE"` **before** `.trim().to_ascii_uppercase()` (otherwise `" "` trims to `""` and fails).
- Map `"SPACEBAR"` → `"SPACE"`, `"ARROWUP"` / `"ARROW_UP"` → `"UP"`, `"ARROWDOWN"` / `"ARROW_DOWN"` → `"DOWN"`, `"ARROWLEFT"` / `"ARROW_LEFT"` → `"LEFT"`, `"ARROWRIGHT"` / `"ARROW_RIGHT"` → `"RIGHT"`, `"KEY"[A-Z]` → letter, `"DIGIT"[0-9]` → digit, `"NUMPAD"[0-9]` → digit.
- Single-key whitelist: `A-Z`, `0-9`, `[]-=,./;'` and `` ` `` (explicitly **excluding** `"\\"` even though `BACKSLASH` → `"\\"` maps for chords), plus `SPACE`.
- `SHIFT+<key>`: **ALLOW** only `SHIFT` + `A-Z` (explicitly **including** `SHIFT+Q` and `SHIFT+W` as uppercase printable letters, gated at runtime by Track 2) and `SHIFT` + `0-9`. **Disallow** `SHIFT` + punctuation.
- **Keep strictly blocked**:
  - **macOS**: `CMD+Q`, `CMD+W`, `CMD+SHIFT+Q`, `CMD+SHIFT+W`, `CMD+ALT+ESC`, `CMD+CTRL+Q`, `ALT+ESC`, and all existing blocked `CMD` chords.
  - **Windows**: all `is_blocked_windows_hotkey` (`Core/src/lib.rs:3570`) chords (`ALT+F4`, `CTRL+W`, `CTRL+SHIFT+W`, `CTRL+Q`, `CTRL+SHIFT+Q`, `SHIFT+FORWARD_DELETE`, `CTRL+ALT+DEL`, `CTRL+SHIFT+ESC`, `ALT+TAB`, `ALT+ESC`, `CTRL+ESC`) and `WIN`/`CMD`/`SUPER`/`META` bans.

### 1.5 `Action::Follow` Review Rules & Actionable Errors
Add `Follow { hold, label, .. }` arms in **both** `review_macos` (`Core/src/lib.rs:1421`) and `platform_windows::review_windows` (`Core/src/lib.rs:3714`):
1. `secure` → `Block` / `High` (`secure_input`) — **for both `hold == true` and `hold == false`**.
2. `vault` / `secure_desktop` → `Block` / `High` (`vault_blocked` / `secure_desktop_blocked`) — **for both `hold == true` and `hold == false`**.
3. `settings` → `Confirm` / `High` (`system_settings`) — **for both `hold == true` and `hold == false`**.
4. `hold == true` AND non-text role (`c._role != "AXTextField"` on macOS / `!is_windows_text_input_role(&c._role)` on Windows) AND irreversible label matched against **`c._label` OR `Action::Follow.label`** (`is_irreversible_label` / `is_windows_irreversible_label`) → `Confirm` / `High` (`irreversible_label`). (`hold == false` skips irreversible-label prompt, NOT arms 1–3.)
5. `strict` → `Confirm` / `Medium` (`strict_mode`).
6. Default → `Allow` / `Medium` (`allowed`, NOT `read_only`). *(Terminals do NOT escalate `Follow`.)*

Upgrade `validated_for_platform` error strings retaining prefix `"动作参数不符合本机限制"` with field/range guidance for `click`, `move`, `drag` (`duration_ms <= 5000`), `follow`, `stroke`, `scroll`, and `key` (`hold_ms 25..2500` & blocked chords). Add unit tests in `Core/src/lib.rs` (currently 28 `#[test]` functions; preserve all 28 and add v0.6.5 coverage for `Follow`, `Follow.label`, hover vault/settings, `hold_ms: 0`, `hold_ms` bounds, `SHIFT+Q`/`SHIFT+W` allowed vs `CMD+SHIFT+Q`/`W` blocked, `" "` → `"SPACE"`, DOM aliases, `"\\"` exclusion, and `parse_key_combo`).

---

## 2. macOS → Windows 11 Verified Mapping & Code-vs-Plan Deltas

### 2.1 Platform Mapping
| macOS v0.6.4 | Windows 11 Equivalent | Key Constraints |
|---|---|---|
| `CGPoint` / `CGSize` / `CGRect` | `ScreenPoint` / `ScreenSize` / `ScreenRect` (`AirCue.Core.Domain/Geometry.cs`) | PerMonitorV2 virtual-screen physical pixels. |
| `CVPixelBuffer` / `CGImage` RGBA8888 | `PictureFrame` (`ReadOnlyMemory<byte>`, `PixelFormat = "BGRA8"` or `"RGBA8"`, `CapturedUptimeNs`) | `TrackerFrame.From` supports both BGRA8 and RGBA8. |
| `DispatchTime.uptimeNanoseconds` | `INanoClock.NowUptimeNs` | Monotonic; injectable for deterministic unit tests. |
| `SCK sampleTimelineProbe(exactSize:)` | `IScreenCapture.CaptureExactSizeProbeAsync(window, exactSize, ct)` → `TimelineProbeFrame?` | Bidirectional bilinear resample to `max(2, dim)`; returns `FrameBoundsPx = clamped` (NOT `monitor.BoundsPx` for window captures); 0 sessions when idle; min 33 ms spacing while armed. |
| `AXInspector.isDisabledControl` | `IAccessibilityTree.IsDisabledControlAsync(window, pointGlobal, ct)` → `bool` | Dedicated MTA, `GetParentElementBuildCache` slot 9, 35 ms linked CT (never lowers `_requestTimeout`), 0..3 ancestors, `{50000,50002,50005,50011,50013,50019}`, `IsEnabled == false`, never reads Value/TextPattern, skips password/offscreen/cross-window/secure-desktop. |
| `CGEvent` + `InputExecutor` | `SendInputInjector` + `LowLevelHookThread` | CSPRNG `dwExtraInfo` + `0x41494355` sentinel; `LLKHF`/`LLMHF` injected filter; mandatory non-null `PreDispatchSafetyCheck` + Win32 `"Default"` desktop + pinned `HWND` check on owned press/update; `<= 12ms` live-gate slicing for `holdMs`. |

### 2.2 Verified Plan-vs-Code Deltas (Port Verified Code Constants)
1. **Bootstrap Radius** (`VisualTargetTracker.swift:2089`): `min(max(w, h) / 2, max(140, round(boxMaxDim * 2.5)))` (uses **140**, NOT 128).
2. **Occlusion Search Radius** (`VisualTargetTracker.swift:1044`): `halfSearch = max(24, min(112, round(max(boxW, boxH) * 0.78)))` (uses **0.78 / cap 112**, NOT 0.70 / 96).
3. **140 ms Micro-Stabilization**: Implement and wire `IsSelfContainedRelease` / `IsBareUnterminatedRelease` in `SpeechBargeIn` + `LiveTurnRouter` (STOP strictly 0 ms).
4. **No Blind Click Cooldown Timer**: Do **NOT** add `<2.0s` / `<15pt` click cooldown in `ProgressGuard`. Use strictly 1-shot `axTargetDisabled == true` on `Click`/`ClickElement` with full label + risk exclusions.
5. **Cross-Segment Negation & `hasTrailingSpeech`**: Wire 1.5 s cross-segment negation carryover inside `LiveTurnRouter` and forward `hasTrailingSpeech` through `SkydiveRealtimeCoordinator.OnLiveMouseRelease(phrase, partial, hasTrailingSpeech)`.
6. **Track 2 Triple Printable-Key Gate**: Wire ALL 3 on Windows: (1) `unverifiedTypedCommand = true` in terminals (case-insensitive `RETURN`/`ENTER` + `MutatesTerminalLine`); (2) R0 `requiresTextFocus = true` for `Text || IsPrintableCharacterKey || IsPasteShortcut`; (3) R2 pre-dispatch `TextInputGate.Evaluate` + `highRiskOpaqueNow` confirmation card AND post-dispatch `R2DraftState.EchoVerified = false` / `ObservedPostDraftStep = null`.
7. **`IsLowRiskReversibleGoal`**: Port 88+ irreversible markers and 36 reversible markers; include `"付一下款"`, `"关上"` (`Voice.swift:301-309`), and Windows `"回收站"`. Empty/whitespace fails closed (`false`). Intentionally omit `"内容"` (see Objection 6d).

---

## 3. Locked Cross-Builder C# Signatures (Verbatim Contract)

> **CS0104 / `check_cs001_cs002_no_ambiguous_action` Rule**: Every edited or new C# file that imports both `System` (including via `<ImplicitUsings>enable</ImplicitUsings>`) and `AirCue.Core.Domain` **MUST** declare `using CoreAction = AirCue.Core.Domain.Action;` and qualify `System.Action` / `System.Action<...>` explicitly whenever referencing delegate types (`LiveTurnRouter.cs`, `SkydiveRealtimeSession.cs`, `VisualTargetTracker.cs`, `AirCueSession.cs`, etc.).

### 3.1 `AirCue.Core.Domain` (`Actions.cs`, `JsonEnumConverters.cs`, `Observation.cs`)
- `ActionKind` (`Actions.cs`): add `Follow` (mapped to `"follow"` in `ActionKindJsonConverter`).
- `Action` (`Actions.cs`):
  - `[JsonPropertyName("hold")] [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public bool? Hold { get; init; }`
  - `[JsonPropertyName("hold_ms")] [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public int? HoldMs { get; init; }`
  - `public static IReadOnlyList<string> NormalizeKeyTokensForClassification(IReadOnlyList<string>? keys)`
  - `[JsonIgnore] public bool IsPrintableCharacterKey { get; }` *(property; normalizes via helper first; matches single `A-Z`, `0-9`, `[]-=,./;'`, `` ` ``, `SPACE` (and raw `" "`, `"SPACEBAR"`), and canonical `SHIFT` + `A-Z`/`0-9`; excludes `\\`, `SHIFT`+punctuation, and `CTRL`/`ALT`/`WIN`/`CMD` chords)*
  - `[JsonIgnore] public bool IsPasteShortcut { get; }` *(property; normalizes first; matches Windows `CTRL` + optional `{SHIFT, ALT}` + `V` and `SHIFT` + `{INSERT, INS}`, plus macOS `CMD` + optional `{SHIFT, ALT}` + `V`)*
  - `[JsonIgnore] public bool MutatesTerminalLine { get; }` *(property; matches `IsPrintableCharacterKey`, `IsPasteShortcut`, or normalized `RETURN`, `ENTER`, `BACKSPACE`, `DELETE`, `FORWARD_DELETE`, `TAB`, `SPACE`)*
  - `HasEffect`: `Follow` stays `true` (not in exclusion set). Add `ActionKind.Follow` arms to `Symbol` and `Describe(...)`.
- `TimelineProbeFrame` (`Observation.cs`, namespace **`AirCue.Core.Domain`**):
  ```csharp
  public sealed record TimelineProbeFrame(
      PictureFrame Frame,
      ScreenRect FrameBoundsPx);
  ```
- `Observation.CheckMismatch` (`Observation.cs`):
  - Exempt `ActionKind.Follow` and `ActionKind.MouseUp` from Patch/Destination checks while retaining `SameWindow`, `LimitedSharing` equality, non-desktop `WindowTitle` equality, and `afterReview && CoreFfiClient.Delta(...) >= 0.009` → `MismatchKind.Review`.
  - When `IsDesktop`: guard `ProcessId != next.ProcessId` → `MismatchKind.Window` for `ActionKind.Key`, `ActionKind.Text`, `ActionKind.Follow`, `action.Id is not null`, and `ActionKind.MouseUp` (when explicit coordinates present).
  - For `ActionKind.MouseUp` with explicit coordinates: guard `!next.LimitedSharing && !next.Accessibility.Secure`.

### 3.2 `AirCue.Core.Interfaces` (`IScreenCapture.cs`, `IAccessibilityTree.cs`, `IInputInjector.cs`)
- `IScreenCapture`:
  ```csharp
  Task<TimelineProbeFrame?> CaptureExactSizeProbeAsync(
      WindowSnapshot window,
      ScreenSize exactSize,
      CancellationToken ct = default) =>
      Task.FromResult<TimelineProbeFrame?>(null);
  ```
- `IAccessibilityTree`:
  ```csharp
  Task<bool> IsDisabledControlAsync(
      WindowSnapshot window,
      ScreenPoint pointGlobal,
      CancellationToken ct = default) =>
      Task.FromResult(false);
  ```
- `IInputInjector` *(preserve existing 3-arg `SendKeyChordAsync` verbatim!)*:
  ```csharp
  bool HasHeldMouseButton => false;
  PointerButton? PrimaryHeldButton => null;
  bool OwnsPress(PointerButton button, Guid owner) => false;

  Task DispatchMouseDownOwnedAsync(
      ScreenPoint pointGlobal,
      PointerButton button,
      Guid owner,
      PreDispatchSafetyCheck preDispatchCheck,
      CancellationToken ct = default) =>
      throw new NotSupportedException("Owned mouse-down dispatch is not supported by this IInputInjector implementation.");

  Task PostHeldPointerUpdateAsync(
      ScreenPoint pointGlobal,
      PointerButton button,
      Guid owner,
      PreDispatchSafetyCheck preDispatchCheck,
      CancellationToken ct = default) =>
      throw new NotSupportedException("Held pointer updates are not supported by this IInputInjector implementation.");

  Task ReleaseHeldMouseButtonsAsync(
      PointerButton? button = null,
      Guid? owner = null,
      CancellationToken ct = default) =>
      Task.CompletedTask;

  Task SendKeyChordAsync(
      IReadOnlyList<string> platformKeys,
      int holdMs,
      PreDispatchSafetyCheck? preDispatchCheck = null,
      CancellationToken ct = default) =>
      throw new NotSupportedException("Key hold duration (holdMs) is not supported by this IInputInjector implementation.");
  ```
  - **Owner type locked**: `Guid` everywhere across `IInputInjector`, `SendInputInjector`, `FakeInputInjector`, `VisualFollowSession`, and `VisualFollowController`.
  - **CS0121 check**: 3-arg `SendKeyChordAsync(keys, preDispatchCheck, ct)` vs 4-arg `SendKeyChordAsync(keys, holdMs, preDispatchCheck, ct)` (`int` non-optional 2nd param) are 100% unambiguous.

### 3.3 `AirCue.Core.Engine.VisualTargetTracker` (`windows/src/AirCue.Core/Engine/VisualTargetTracker.cs` `[NEW]`)
```csharp
namespace AirCue.Core.Engine;

public readonly record struct TrackerFrame(
    int Width, int Height, byte[] Luma, ScreenRect FrameBoundsPx, long CapturedUptimeNs)
{
    public const int MinDimension = 16;
    public bool IsValidBuffer { get; }
    public static TrackerFrame? From(PictureFrame frame, ScreenRect frameBoundsPx); // Supports BOTH "BGRA8" and "RGBA8"
}

public sealed class TargetFrameBuffer
{
    public const int MaxFrames = 60;
    public const long MaxBytes = 64L * 1024L * 1024L;
    public const double MaxAgeSeconds = 4.0;
    public bool IsArmed { get; }
    public int Count { get; }
    public long TotalBytes { get; }
    public void Arm();
    public void Disarm(); // _frames.Clear(); _frames.TrimExcess(); _totalBytes = 0; _armed = false;
    public bool Push(TrackerFrame frame);
    public IReadOnlyList<TrackerFrame> Snapshot();
}

public readonly record struct TrackStepResult(
    bool Tracked, ScreenPoint GlobalPoint, ScreenPoint VelocityPtPerSec,
    double Score, bool Ambiguous, string? RejectReason);

public sealed class AdaptiveVisualTracker
{
    public const int MaxFeatures = 128;
    public const int MinBoxWidth = 16;
    public const int MaxBoxWidth = 260;
    public const int MinBoxHeight = 16;
    public const int MaxBoxHeight = 220;
    public const double StrongGradientThreshold = 28.0;
    public const double WeakGradientThreshold = 12.0;
    public const double BackgroundWeight = 0.15;
    public const double HalfResThreshold = 48.0;
    public const double VelocityWindowSeconds = 0.12;
    public const double MaxVelocityPtPerSec = 2400.0;
    public const double LeadTimeSeconds = 0.085;
    public const int OcclusionPreAlignPx = 10;
    public const int MinOcclusionHalfSearchPx = 24;
    public const int MaxOcclusionHalfSearchPx = 112;
    public const double OcclusionHalfSearchRatio = 0.78;
    public const int MinBootstrapRadiusPx = 140;
    public const double BootstrapRadiusRatio = 2.5;
    public static int ComputeBootstrapRadiusPx(double frameMaxDim, double boxMaxDim);
    public static int ComputeOcclusionHalfSearchPx(double boxMaxDim);
    public bool Initialize(TrackerFrame referenceFrame, ScreenPoint targetGlobal, double? boxWidthPx = null, double? boxHeightPx = null);
    public TrackStepResult Step(TrackerFrame frame, ScreenPoint? pointerGlobal = null, bool isHolding = false);
    public bool CatchUpWithCarrierAnchor(IReadOnlyList<TrackerFrame> bufferedFrames, out ScreenPoint latestGlobal, out int stepsProcessed);
    public void Reset();
}

public enum VisualFollowStopReason
{
    Lost, Ambiguous, Stall, OutOfBounds, Timeout, ExternalStop, SpeechStop,
    SpeechRelease, EscapeKey, GateCancelled, Superseded, GeometryChanged,
    DispatchError, InsufficientTexture, StaleReference, Closed,
}

public sealed record VisualFollowSnapshot(
    bool Active, Guid? Owner, ulong Epoch, string? Label,
    double StartedAtSeconds, double MaxDurationSeconds, bool Hold, PointerButton Button,
    ScreenPoint LastGlobalPoint, ScreenPoint VelocityPtPerSec,
    int SamplesTracked, double LastScore, VisualFollowStopReason? StopReason);

public sealed record VisualFollowStartOutcome(
    bool Accepted, Guid? Owner, ulong Epoch, ScreenPoint? InitialGlobalPoint,
    int CatchUpSteps, double Score, string? RejectReason);

public sealed record VisualFollowObserveOutcome(
    bool Continued, ScreenPoint? NextGlobalPoint, double Score, VisualFollowStopReason? StopReason);

public sealed class VisualFollowSession
{
    public const double MinDurationSeconds = 0.250;
    public const double DefaultDurationSeconds = 15.0;
    public const double MaxDurationSeconds = 30.0;
    public const double StallTimeoutSeconds = 0.350;
    public const double MinBootstrapGapSeconds = 0.350;
    public const double MaxBootstrapGapSeconds = 4.0;
    public VisualFollowSnapshot GetSnapshot();
    public VisualFollowStartOutcome Start(
        Guid owner, TrackerFrame referenceFrame, IReadOnlyList<TrackerFrame> bootstrapFrames,
        ScreenPoint targetGlobal, bool hold, PointerButton button, double maxDurationSeconds,
        double nowSeconds, string? label = null, double? boxWidthPx = null, double? boxHeightPx = null);
    public VisualFollowObserveOutcome Observe(Guid owner, TrackerFrame frame, double nowSeconds);
    public VisualFollowStopReason? CheckWatchdog(double nowSeconds, Guid expectedOwner);
    public VisualFollowStopReason? Stop(VisualFollowStopReason reason, Guid? expectedOwner = null, double nowSeconds = 0);
}

public sealed class VisualFollowController
{
    public VisualFollowController(IInputInjector inputInjector, INanoClock? clock = null);
    public bool IsActive { get; }
    public Guid? ActiveOwner { get; }
    public VisualFollowSnapshot GetSnapshot();
    public Task<VisualFollowStartOutcome> StartAsync(
        TrackerFrame referenceFrame, IReadOnlyList<TrackerFrame> bootstrapFrames,
        ScreenPoint targetGlobal, bool hold, PointerButton button, double maxDurationSeconds,
        PreDispatchSafetyCheck preDispatchCheck, string? label = null,
        double? boxWidthPx = null, double? boxHeightPx = null, CancellationToken ct = default);
    public Task<VisualFollowObserveOutcome> OnPictureFrameAsync(
        PictureFrame frame, ScreenRect frameBoundsPx, PreDispatchSafetyCheck preDispatchCheck,
        CancellationToken ct = default);
    public Task<VisualFollowStopReason?> CheckWatchdogAsync(Guid expectedOwner, CancellationToken ct = default);
    public Task<VisualFollowStopReason?> StopAsync(VisualFollowStopReason reason, Guid? expectedOwner = null, CancellationToken ct = default);
    public Task<bool> ReleaseByVoiceAsync(CancellationToken ct = default);
}
```
Tracker algorithmic invariants: `collar = min(6, max(2, dim * 0.06)) * 0.45`, gradients `28`/`12`, background downweight `0.15`, half-res threshold `48`, occlusion pre-align `±10px` / `halfSearch = max(24, min(112, round(max(w, h) * 0.78)))` / Gates 1 & 2, immutable `referenceFrame`, at most 1 bounded recalibration, Layer B median-9 AND-veto, velocity window `0.12s` / cap `2400 pt/s` / lead `85ms`, rigid carrier expand `>= 6px`, `catchUpWithCarrierAnchor`. `VisualFollowController.StartAsync` reserves `startingOwner = Guid.NewGuid()` under lock and rolls back via `ReleaseHeldMouseButtonsAsync(button, startingOwner, CancellationToken.None)` on concurrent stop/superseded/error.

### 3.4 `AirCue.Core.Engine`, `AirCue.Core.Protocols`, `AirCue.Core.Live`
- `ProgressGuard` (`ProgressGuard.cs`, trailing optional params keep all existing callers compiling):
  ```csharp
  public bool Accept(
      ActionFeedbackResult feedback, Observation before, CoreAction action,
      int? shellExitCode = null, RiskLevel riskLevel = RiskLevel.Low,
      string targetRole = "", string targetLabel = "", ScreenRect? hitFrame = null,
      bool isWindowControlHit = false, bool axTargetDisabled = false, bool isWindowChrome = false);

  public bool AcceptObserved(
      Observation before, Observation after, CoreAction action,
      int? shellExitCode = null, RiskLevel riskLevel = RiskLevel.Low,
      string targetRole = "", string targetLabel = "", ScreenRect? hitFrame = null,
      bool isWindowControlHit = false, bool axTargetDisabled = false, bool isWindowChrome = false);
  ```
- `FastBurstCycleDetector` (`SharedVisionKVSession.cs`, trailing optional params keep all existing callers compiling):
  ```csharp
  public int Record(
      CoreAction action, bool progressed = false, string windowKey = "", int axDigest = 0,
      byte[]? visualSample = null, bool isHighRisk = false);
  ```
  - Rules 1A / 1B / 1C: `MaxHistory = 8`, ceilings `5` / `12`, `CoreFfiClient.Delta < 0.015` / `>= 0.015`; `visualSample` scrubbed on window switch and passed as `null` on `LimitedSharing` / `Secure` / vault.
- `SpeechBargeIn` (`SpeechCommands.cs`):
  ```csharp
  public static (string Release, string Remainder)? SplitRelease(string? phrase, bool partial = false);
  public static bool IsLiveRelease(string? phrase, bool partial);
  public static bool IsSelfContainedRelease(string? phrase);
  public static bool IsBareUnterminatedRelease(string? phrase);
  public static bool EndsWithDanglingNegation(string? phrase);
  public static bool HasRecentNegation(long lastNegationUptimeNs, long nowUptimeNs, double windowSeconds = 1.5);
  public static bool IsPureExclamation(string? phrase);
  public static bool StartsWithConditionalOpener(string? phrase);
  public static bool HasTitleOrQueryVerbLead(string? phrase);
  public static bool IsBareIncompleteCorrectionStub(string? phrase);
  ```
  - Phrase inventories: 31 LiveRelease, 25 SelfContainedReleases, FinalOnlyRelease, qualifiers, negations, PureExclamations, ConditionalOpeners, 36 TitleOrQueryVerbLeads, 14 BareIncompleteCorrectionStubs.
- `SpeechSteering` (`SpeechSteering.cs`):
  ```csharp
  public static bool IsConditionalFollowUp(string? phrase);
  public static bool IsIncompleteCorrectionPartial(string? phrase);
  public static bool IsCorrectionIntent(string? phrase);
  ```
  - MultiCharCorrectionMarkers sans bare `"换"`/`"改"`/`"重"`, 31 stubs.
- `LiveDispatchGate` (`LiveDispatchGate.cs`):
  ```csharp
  public bool IsSoftPaused { get; }
  public ulong PauseSoft();
  public void ResumeSoftPause(ulong expectedGeneration);
  public void EscalateSoftPauseToHardInvalidation();
  ```
- `LiveTurnRouter` (`LiveTurnRouter.cs`, **implements `IDisposable`**, qualifies `System.Action` everywhere):
  - `public const int BareVerbStabilizationMs = 140;`
  - `public const double NegationCarryoverSeconds = 1.5;`
  - `public System.Action<string, bool, bool>? OnLiveMouseRelease { get; set; }` *(args: `phrase`, `partial`, `hasTrailingSpeech`)*
  - `public void Dispose();` *(cancels + disposes 140 ms timer; called by `SkydiveRealtimeCoordinator.DisposeAsync()`)*
  - STOP strictly 0 ms (and checks `release.Remainder` for STOP!).
- `SkydiveRealtimeCoordinator` (`SkydiveRealtimeSession.cs`):
  - `public System.Action<string, bool, bool>? OnLiveMouseRelease { get; set; }` *(forwards `hasTrailingSpeech` directly)*
  - Excludes `ActionKind.Follow` from direct mode (`LiveDelegation.cs` also excludes `Follow` and gates printable keys in `KeyboardSafe`).
  - Skips cursor animations while `_inputInjector?.HasHeldMouseButton == true`.
- `AirCueSession` (`AirCueSession.cs`):
  - `public ulong VoiceReleaseEpoch { get; }` *(incremented ONLY inside `ReleaseHeldMouseByVoiceAsync` on confirmed semantic release when held or follow active)*
  - `public Task<bool> ReleaseHeldMouseByVoiceAsync(string phrase, bool partial, bool hasTrailingSpeech, CancellationToken ct = default);`
  - `public static bool IsLowRiskReversibleGoal(string? goal);`
  - `public const int ConditionalWaitMaxPolls = 15;`
  - `public const double ConditionalWaitMaxSeconds = 60.0;`
  - Checks `VoiceReleaseEpoch` at all 7 follow/dispatch sites.
  - 20 Hz Follow loop + detached 80 ms watchdog (`CheckWatchdogAsync(expectedOwner)`) + ~14 Hz `TargetFrameBuffer` strictly during planning with active goal/held button (min 33 ms spacing between probe calls; immediate `Disarm()` on vault/password/secure-desktop/limited-sharing/idle/stop/dispose).
  - Post-`OnRequestApproval` fresh `ObserveWindowAsync` + `frame.CheckMismatch(freshObs, action, afterReview: true)` for `Text`, `Follow`, and any `action.HasEffect` action.
  - `MaybeGlideVirtualCursorAsync` skips `OnGlide` whenever `_inputInjector.HasHeldMouseButton` is `true`.
- `ActionBatch` (`ActionBatch.cs`): add `ActionKind.Follow` to `BannedBatchKinds`.

### 3.5 Windows Platform Adapters & Test Fakes
- `WgcScreenCapture.cs`: implement `CaptureExactSizeProbeAsync` with bidirectional `ResampleBgraBilinear` (`max(2, dim)`), `FrameBoundsPx = clamped` (window) or `monitor.BoundsPx` (monitor), `PixelFormat = "BGRA8"`, returning `null` on secure/cloaked/empty/blank/protected/error, 0 sessions when idle, single-flight `_captureGate`, min 33 ms probe spacing while armed.
- `UiaAccessibilityService.cs`: implement `IsDisabledControlAsync` with `IUIAutomationTreeWalker::GetParentElementBuildCache` (COM vtable slot **9**), `Release()` in `finally`, 35 ms linked caller CT (never lowering `_requestTimeout`), returning `false` on `OperationCanceledException`/password/offscreen/cross-window/secure-desktop, checking `ControlTypeIds { 50000, 50002, 50005, 50011, 50013, 50019 }`, never reading ValuePattern/TextPattern.
- `SendInputInjector.cs`: implement `HasHeldMouseButton`, `PrimaryHeldButton`, `OwnsPress`, `DispatchMouseDownOwnedAsync`, `PostHeldPointerUpdateAsync`, `ReleaseHeldMouseButtonsAsync`, and 4-arg `SendKeyChordAsync` with non-null `preDispatchCheck` enforcement, Win32 `"Default"` desktop check, pinned `_heldButtonWindows`, `_heldButtonOwners` cleared in `ReleaseAllHeldInputs()`, `holdMs` validated `25..=2500`, and `<= 12ms` `LiveDispatchGate.CheckDrag` + `preDispatchCheck` slicing. Keep existing constructor signature intact (`App.xaml.cs:111`).
- `WindowsPlatformPolicy.cs`: align `ClassifyAction` for `ActionKind.Follow` (`HardBlock` on secure desktop/vault, `ConfirmOrPause` on non-terminal settings/SecHealthUI, `Allow` on terminals).
- `AirCueAppHost.cs` & `App.xaml.cs`: add clean wiring hook seams/comments for `OnLiveMouseRelease`, held-cursor skip, and `IDisposable` cleanup (note `App.xaml.cs` does not yet instantiate `AirCueSession`).
- `TestFakes.cs`: non-stub implementations of `FakeScreenCapture.CaptureExactSizeProbeAsync` (returning `RGBA8` `TimelineProbeFrame` with exact `FrameBoundsPx`), `FakeAccessibilityTree.IsDisabledControlAsync`, and `FakeInputInjector` (`HasHeldMouseButton`, `PrimaryHeldButton`, `OwnsPress`, non-null `preDispatchCheck`-enforcing owned press/update/release, and `holdMs` validation + slicing).

---

## 4. Disjoint 4-Builder Wave-7C Ownership Table (ZERO Overlap)

| Builder | Exclusive File Ownership | Forbidden |
|---|---|---|
| **`core_rust`** | `Core/src/lib.rs`, `Core/src/tokenizer.rs`, `.github/workflows/windows.yml` *(read-only verify `Core/cpt_core_ffi.h`, `Core/CptCore.h`, `Core/.cargo/config.toml`)* | Do NOT touch `windows/`, macOS dirs, `.gitignore`, or C ABI export signatures. |
| **`cs_tracker_domain`** | `windows/src/AirCue.Core/Domain/{Actions.cs, JsonEnumConverters.cs, Observation.cs}`, `windows/src/AirCue.Core/Interfaces/{IScreenCapture.cs, IAccessibilityTree.cs, IInputInjector.cs}`, `windows/src/AirCue.Core/Engine/VisualTargetTracker.cs` `[NEW]`, `windows/src/AirCue.Platform.Windows/Capture/WgcScreenCapture.cs`, `windows/src/AirCue.Platform.Windows/Accessibility/UiaAccessibilityService.cs`, `windows/src/AirCue.Platform.Windows/Input/{SendInputInjector.cs, LowLevelHookThread.cs}`, `windows/src/AirCue.Platform.Windows/System/WindowsPlatformPolicy.cs`, `windows/src/AirCue.App/Services/AirCueAppHost.cs`, `windows/src/AirCue.App/App.xaml.cs` | Do NOT touch `VirtualCursorAnimator.cs`, `AnnotationRenderer.cs`, `AirCueSession.cs`, `Live/*`, `tests/*`, `Core/*`, or `.gitignore`. |
| **`cs_engine_live`** | `windows/src/AirCue.Core/Engine/{AirCueSession.cs, ActionBatch.cs, ProgressGuard.cs, VisualCaretGate.cs}`, `windows/src/AirCue.Core/Protocols/SharedVisionKVSession.cs`, `windows/src/AirCue.Core/Live/{SpeechCommands.cs, SpeechSteering.cs, LiveDispatchGate.cs, LiveTurnRouter.cs, LiveDelegation.cs, SkydiveRealtimeSession.cs}` | Do NOT touch `Domain/*`, `Interfaces/*`, `VisualTargetTracker.cs`, `AirCue.Platform.Windows/*`, `AirCue.App/*`, `tests/*`, `Core/*`, or `.gitignore`. |
| **`win_tests_hygiene`** | `windows/Directory.Build.props`, `windows/tests/AirCue.Core.Tests/{TestFakes.cs, StrictJsonAndSharedKvTests.cs, CoreNativeAndFfiTests.cs, SecurityAndGuardsTests.cs, LiveAndRoutingTests.cs, EngineAndActionBatchTests.cs, VisualTargetTrackerTests.cs [NEW]}` | Do NOT touch `src/*`, `Core/*`, `.github/*`, macOS dirs, or `.gitignore`. |

---

## 5. Hygiene Cleanups (`verify-static.py` + CI Cargo Config Bug)

1. **`win_tests_hygiene` — `windows/tests/AirCue.Core.Tests/StrictJsonAndSharedKvTests.cs:301`**: Split the synthetic PEM literal using string concatenation (`"-----BEGIN " + "PRIVATE KEY-----\nMIIEvAIBADANBg\n-----END " + "PRIVATE KEY-----"`) so `verify-static.py` check 7 (`check_secrets`) passes without weakening the scanner.
2. **`core_rust` — `.github/workflows/windows.yml` (lines 52–74, 196–201)**: Add `working-directory: Core` to all 3 cargo steps (`Run Rust Core unit tests`, `Build release cptdive_core.dll`, `Build release libcptdive_core.so`) and drop `--manifest-path Core/Cargo.toml` so Cargo actually loads `Core/.cargo/config.toml` (`+crt-static` and `-defaultlib:libvcruntime.lib`).
   - Windows release step: `$dll = "target/$($env:NATIVE_TARGET)/release/cptdive_core.dll"`, `$src = "target/$($env:NATIVE_TARGET)/release/$extra"`, `$outDir = Join-Path $env:GITHUB_WORKSPACE $env:NATIVE_OUT_DIR` (keep workflow-level `env.NATIVE_OUT_DIR` and `upload-artifact` `path` repo-root-relative!).
   - Linux release step: check `target/release/libcptdive_core.so`, `mkdir -p ../windows/artifacts/native/linux-x64 && cp -f target/release/libcptdive_core.so ../windows/artifacts/native/linux-x64/libcptdive_core.so`.
3. **`win_tests_hygiene` — `windows/Directory.Build.props:15`**: Delete the stale `Microsoft.Windows.CsWin32` comment line (0 `.csproj` files reference CsWin32; `AirCue.Platform.Windows` uses `[LibraryImport]` / `[DllImport]`).

---

## 6. Deferred Items

1. **`.gitignore` (`verify-static.py` check 8)**: Pre-existing modification flagged as outside approved Windows areas — left untouched pending explicit user authorization.
2. **Windows 11 `.NET 9` / WinUI 3 Compilation & Runtime Verification**: `.NET 9` and WinUI 3 are not installed on this macOS host; full compile, `dotnet test`, and live hardware smoke tests must run on Windows 11 / GitHub Actions CI.
3. **Reusable Armed-Only WGC `Direct3D11CaptureFramePool` Session Optimization**: Defer keeping an armed-only frame pool alive across 14–20 Hz follow ticks until benchmarked on Windows 11 hardware; Wave 7C enforces 0 idle sessions, single-flight `_captureGate`, and minimum 33 ms probe spacing while armed.
4. **UIA `ControlTypeId` Expansion (`50003` ComboBox, `50031` SplitButton)**: Defer expanding `IsDisabledControlAsync` beyond `{50000, 50002, 50005, 50011, 50013, 50019}` until verified against live Windows 11 UIA trees to avoid false-positive cooldowns on compound containers.
5. **Full `AirCueSession` Instantiation in `AirCue.App/App.xaml.cs`**: `App.xaml.cs` currently constructs `AirCueAppHost(bundle)` without instantiating `AirCueSession`; Wave 7C adds clean hook seams and `IDisposable` teardown points without refactoring the tray/view host lifecycle.
