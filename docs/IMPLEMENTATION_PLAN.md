# AirCue (`com.aircue.mac`) Phased Implementation Plan

> **Workspace**: `/Users/yuyan/工作/AirCue` (Bundle ID: `com.aircue.mac`)  
> **Strict Isolation**: Never read, modify, or probe `/Users/yuyan/工作/CptDive` or `com.cptdive.mac` Keychain. Never write raw API keys or credentials into any source file, doc, test, or log.

---

## Phase 0 — Baseline Repair & Verification Gate
**Goal**: Fix existing type mismatches between `Connection.swift` and legacy callers/tests so the baseline compiles and passes offline tests cleanly before adding new features.
- **Squad 1**:
  - `Sources/Session.swift`: Fix line 1111 (`retry.activeProvider.useToolCalls.toggle()`); fix `Session.save(_:key:...)` Keychain target (`Vault.put(key, for: p.activeEndpoint)` instead of `p.endpoint`, which is `bailianSpeechEndpoint`).
- **Squad 2**:
  - `Sources/Application.swift`: Update `--configure-stdin` to match/create a `ProviderPreset` for the normalized endpoint, update `activeProviderID`, store `secret.trimmed` in `Vault` under `p.activeEndpoint` (comparing read-back against `secret.trimmed`), and sync `p.bailianSpeechEndpoint` when the endpoint is an Aliyun DashScope (`aliyuncs.com`) workspace.
  - `Sources/Panels.swift`: Replace legacy `Preferences` bindings (`arkVision`, `fast`/`balanced`/`precise`, `thinking`, `mini`, `$form.effectiveToolCalls`) with `ProviderPreset` / `APIProtocol` bindings.
- **Test Squad**:
  - `Tests/CoreTests.swift`: Update lines 57–82 and 360–365 to test `ProviderPreset`, `APIProtocol` (`.chat`/`.responses`), `ThinkingMode`, and `SpeechSource`.
  - Ensure `Preferences.init(from:)` lives in `extension Preferences` (or keep explicit `init() {}`) so `Preferences()` remains callable everywhere.
- **Gate**: `cd /Users/yuyan/工作/AirCue && Scripts/test-core.sh` compiles and passes; `./build.sh` succeeds.

---

## Phase 1 — P0 Stability, Emergency Stop, Launcher Steering & OS Lifecycle Guards
**Goal**: Complete all remaining P0 interruption, focus, and OS lifecycle guarantees.
- **Squad 1**:
  - `Sources/Hotkeys.swift`: Add `onEscape` callback and `setEscapeStop(enabled: Bool)` registering/unregistering `kVK_Escape` (id `2`) dynamically only when `busy || pending != nil`.
  - `Sources/Session.swift`:
    - Arm/disarm `keys.setEscapeStop(...)` in `begin`, `finish`, `stop`, disarm while Launcher is open (`setLauncherActive(true)` -> re-arm on close if active), and temporarily yield (`false` -> `defer true`) around model-dispatched `Action(kind: .key, keys: ["ESC"])`; track `escapeInterruptions` and `"escape.interrupt"` timeline events.
    - Add `steerFromLauncher(_ rawText: String)` so Launcher submission while `busy || pending != nil` atomically interrupts the in-flight run (`attempt = UUID()`, `scheduleNext: false`, `steering.interrupt()`), records the prior turn in `steering`, and injects `steering.context(for:)` into the new `performGoal` even when voice listening is off; ensure `steering.record` and `steering.remember` run for non-practice text tasks too.
    - Register & tear down all 6 macOS lifecycle observers (`willSleepNotification`, `screensDidSleepNotification`, `sessionDidResignActiveNotification`, `com.apple.screenIsLocked`, `com.apple.screensaver.didstart`, `activeSpaceDidChangeNotification`).
- **Squad 2**:
  - `Sources/Application.swift`: Remove `guard !state.busy` in `Controller.toggle()`; capture `priorApp` before activating Launcher, call `state.setLauncherActive(true/false)`, and restore `priorApp?.activate(options: [])` on cancel/close (`Esc` or close button via `Panel.cancelOperation` wired to the same cancel callback as `onExitCommand`); set Launcher Top Offset to `12pt` (`y = r.maxY - 12 - 46`).
  - `Sources/Panels.swift`: Wire `Launcher.submit()` to `state.steerFromLauncher(...)` when `busy || pending != nil || steering.hasContext()`.
- **Gate**: `Scripts/test-core.sh` passes T1–T8 + Esc/Launcher Steering/lifecycle tests.

---

## Phase 2 — P1 Escalation, Lightweight Pre-Verify, Dual-Mode Voice & Regex Cleanup
**Goal**: Cut per-step latency, add automatic L1 -> L2 model escalation, enable Push-to-Talk + Toggle dual-mode voice, and eliminate hot-path regex recompilation.
- **Squad 1**:
  - `Sources/Domain.swift`: Expose `private(set) var ineffective = 0` on `ProgressGuard`; precompile `String.redacted` regex as a `static let NSRegularExpression`.
  - `Sources/Desktop.swift` & `Sources/Session.swift`: Pass `quality: prefs.pace.jpegQuality` into `DesktopCapture.observe` -> `Picture(cg, quality: quality)`.
  - `Sources/Session.swift`:
    - Implement **L1 -> L2 automatic escalation**: when `config.autoEscalate && !config.fallbackModel.trimmed.isEmpty && config.fallbackModel.trimmed != config.model && policy.ineffective >= 2`, temporarily construct `Provider(provider.preferences.withModelOverride(config.fallbackModel.trimmed), token: provider.token)` (avoiding Keychain lookup in offline tests), log `"model.escalate"`, and automatically fall back to L1 once `ineffective` resets to `0`.
    - Implement **lightweight pre-execution verification** for non-`review` (`!review && !strictForRun`) actions: verify `DesktopCapture.ensure(frame)`, window title, focus protection/role, and `hitTest` (`AXItem.sameHit`) first; skip full SCK re-capture when unchanged, falling back to full `observe` on any anomaly.
    - Implement **dual-mode voice hotkey** (`handleVoiceKeyDown` / `handleVoiceKeyUp` on `Hotkeys.onVoiceUp`): >350ms hold triggers `voice.finishUtterance` Push-to-Talk (`endListeningAfterPTT()` stops mic/ASR while allowing any already-queued multi-clause `backlog` to drain cleanly via `pttDraining` without cancelling dispatched tasks); <=350ms toggles continuous listening.
  - **3-Tier Regex Governance**:
    - **A-Class (8 sites)**: Precompile `private static let NSRegularExpression` in `BailianSpeech.swift`, `Domain.swift`, `Accessibility.swift`, `Search.swift` (`searchIdentifier`, `plainQuery`), and `Connection.swift` (`DiscoveredModel.classify`, replacing `deepseek(?!...)` with plain Swift).
    - **B-Class (11–12 sites)**: Replace all 6 regexes in `DirectCommands.swift` and 5 L0 regexes in `Search.swift` with hand-written scanners (**0 regexes in `DirectCommands.swift`**); scalar-filter or precompile `VisualSearch.swift:20`.
    - **C-Class (13 sites / 14 patterns)**: Replace trivial rewrites (`Search.swift:115,116,274,281`, `CommandPlan.swift:17`) with prefix/quote-aware scanners; precompile remaining legacy splitters (`CommandPlan.swift:26`, `Search.swift:206,279,280`, `SpokenPrefix.swift`); **0 new colloquial regexes**; **0 regexes** in `Core/src/lib.rs`, `Voice.swift`, `SpeechCommands.swift`, `SpeechSteering.swift`.
- **Gate**: `Scripts/test-core.sh` passes all existing + P1 escalation, preflight, PTT, `jpegQuality`, and regex boundary tests, AND a `grep` audit confirms 0 inline runtime regex compilations in `Sources/` and 0 regexes in `Core/src/lib.rs`, `DirectCommands.swift`, `Voice.swift`, `SpeechCommands.swift`, and `SpeechSteering.swift`.

---

## Phase 3 — P2 `FrameSlot`, Risk Gating, DisplayLink Cursor & HUD Feedback
**Goal**: Add task-scoped `SCStream` frame reuse, multi-level risk protection, 60/120fps DisplayLink cursor motion, transient Steering HUD feedback, and display/accessibility observers.
- **Squad 1**:
  - `Sources/WindowFrames.swift` & `Sources/Desktop.swift`: Implement `FrameSlot` (`SCStream` single-window filter, `queueDepth = 3`, `latest-frame-wins`, `minTimestampNs`/`invalidateCachedFrame()` right after mutating `InputExecutor.perform` to prevent stale pre-action reads, graceful fallback to `WindowFrames.capture`), invalidated on task finish/stop/space-change/sleep; rename queue label to `com.aircue.mac.window-frame`.
  - `Core/src/lib.rs` & `Sources/Domain.swift` & `Sources/Session.swift`: Add `RiskLevel` (`low`/`medium`/`high`) to `review()` and `unverified_terminal: bool` to `LocalReview` (Rust + `Domain.swift`, set by `Session` before `RETURN` in terminal on unverified command); block/confirm credential-vault bundles, dangerous terminal `Text` commands / unverified terminal `RETURN`, system security panes, and irreversible payment/erase actions (cannot be bypassed by screen text, while keeping existing `direct_mode_needs_no_approval` Rust test green); log `safety.started`/`safety.finished`.
  - `Sources/Session.swift`: Add `@Published var hudBanner: String` (1.5s auto-clear on Steering/Barge-In/Esc), `@Published var reduceMotion` / `reduceTransparency`, and `onGlide` hook (`(CGPoint, CGPoint, Int, (@MainActor (CGPoint) throws -> Void)?) async throws -> Void`) for DisplayLink cursor interpolation.
- **Squad 2**:
  - `Sources/Application.swift`: `import QuartzCore` and implement `NSView.displayLink` 60/120fps cursor & click-ripple animator (0 CPU when idle, supporting `!prefs.privatePointer` system cursor interpolation via `stepSystem`, respecting `reduceMotion`); observe `didChangeScreenParametersNotification` and `accessibilityDisplayOptionsDidChangeNotification` to recompute HUD/Launcher/Overlay bounds and transparency.
  - `Sources/Panels.swift`: Display `state.hudBanner` inside `HUD` and `RiskLevel` badge inside `ReviewView`.
- **Gate**: Rust `cargo test` + Swift `Scripts/test-core.sh` pass all P2 tests.

---

## Phase 4 — P3 Screen Annotation Guide Mode, `Store` `tasks`/`notes` & Floating Notes Panel
**Goal**: Add read-only visual teaching guidance (`annotate` / `clear_annotations`) and persistent tasks/notes storage.
- **Squad 1**:
  - `Core/src/lib.rs`: Add `Annotate { x, y, w, h, shape, label }` and `ClearAnnotations` variants to `Action` with strict validation (`0..1000`, `shape ∈ {box, circle, arrow}`, `label <= 120`, no secrets) and `review()` -> `Allow` (`RiskLevel::Low`, `只读标注`). Add `("w", c.w)` and `("h", c.h)` to `CompatibleCall`'s integer loop and pass `shape`/`label`.
  - `Sources/Domain.swift` & `Sources/Connection.swift`: Add `.annotate` / `.clearAnnotations` to `Kind` and `Action` (`effect == false`), `AnnotationItem`, `Preferences.guideMode` / `highRiskConfirm` with backward-compatible `extension Preferences` `Codable` `decodeIfPresent`, and optional `w`/`h`/`shape`/`label` in `ModelClient.actionParameters` (zero regexes for action/annotation parsing).
  - `Sources/AnnotationOverlay.swift` (new): `.screenSaver`-level transparent click-through `NSPanel` (`ignoresMouseEvents = true`, `sharingType = .none`) exposing `init()`, `func show(_ items: [AnnotationItem], in windowBounds: CGRect)`, `func clear()`. Top-left `(x, y)` when `w > 0 || h > 0`, center `(x, y)` with `72×72` fallback when `w == 0 && h == 0`; Quartz -> AppKit conversion via primary screen height (`NSScreen.screens.first?.frame.height`).
  - `Sources/Store.swift`: Add `tasks`, `notes`, `state` tables + redacted CRUD (`upsertTask`, `listTasks`, `upsertNote`, `listNotes`, `deleteNote`, `saveSteeringState`, `loadSteeringState`); rename queue label to `com.aircue.mac.history`.
  - `Sources/Session.swift`: Wire Guide Mode toggle, bounded keyword/prefix Guide Mode/annotation triggers (zero new regexes), `onAnnotate` / `onClearAnnotations`, and Notes/Tasks persistence.
- **Squad 2**:
  - `Sources/Application.swift` & `Sources/Panels.swift`: Host `AnnotationOverlayController` and floating frosted-glass Notes `NSPanel` (`NotesPanelView`), plus `clearAnnotations` on Space/screen change.
- **Gate**: `Scripts/test-core.sh` passes Rust + Swift P3 annotation & `RunStore` tests.

---

## Phase 5 — R3 Pure Menu-Bar Frosted-Glass UI & Rounded Black Apple-Style Pointer
**Goal**: Deliver AirCue's final minimalist menu-bar `.accessory` identity, frosted-glass workbench, full provider/model/speech/safety UI, and rounded black virtual pointer.
- **Squad 2**:
  - `Sources/Design.swift`: Preserve `@ViewState`; replace teal theme with obsidian/graphite/silver-gray + restrained Apple blue (`#007AFF` / `#0A84FF`) + `FrostedGlassBackground` (`NSVisualEffectView` respecting `reduceTransparency`) + `AirCueMark`.
  - `Sources/Application.swift`: Set `NSApplication.shared.setActivationPolicy(.accessory)`; verify `Resources/Info.plist` (`LSUIElement = true`); load `Resources/AirCueMenuBar.svg` (`isTemplate = true`); left-click toggles frosted-glass `NSPopover` workbench, right-click shows quick `NSMenu`; replace `PointerArt` with rounded black Apple-style cursor + monochrome click ripple; rename `@main struct AirCueApp` and all `"CptDive"` strings to `"AirCue"`.
  - `Sources/Workspace.swift` & `Sources/Panels.swift` & `Sources/Practice.swift`:
    - Build frosted-glass workbench popover (Control / Guide / Practice / History / Notes / Permissions / Settings) + detachable/compact window option if desired.
    - Full Settings UI: editable `ProviderPreset` list (add/edit/delete), `APIProtocol` (Chat/Responses) switch, `ThinkingMode` & `useToolCalls`, Keychain save/clear (`com.aircue.mac.connection`), syncing `bailianSpeechEndpoint` alongside `activeProvider.baseURL` for Aliyun DashScope (`aliyuncs.com`) providers, `ModelCatalogClient.fetch` + real-time search + vision-only filter + capability badges + click-to-assign primary/fallback model, locate/test button, separate speech config (`.system`, `.qwen`, `.fun`, `.ark`, `bailianSpeechEndpoint`, separate speech/Ark keys, `narrate`), execution/safety/guide config (`pace`, `autoEscalate`, `guideMode`, `highRiskConfirm`, `privatePointer`, `showIndicator`, `strict`, `maxSteps`, `settle`, `keepHistory`).
- **Gate**: `./build.sh`, `codesign --verify --strict --verbose=2 dist/AirCue.app`, and `dist/AirCue.app/Contents/MacOS/AirCue --status` all pass cleanly.

---

## Phase 6 — R4 Offline Test Expansion, Live Self-Testing & Documentation
**Goal**: Expand hermetic automated tests, verify build/sign/`--status`, run live self-testing with isolated AirCue Keychain configuration, and ship `README.md`.
- **Test Squad**:
  - Expand `Tests/CoreTests.swift`, `Tests/SteeringTests.swift`, `Tests/SpeechCommandsTests.swift`, and `Scripts/test-core.sh` to verify all P0–P3 & R3 contracts offline using mocks/fixtures.
- **Squad 2**:
  - Write concise, accurate `/Users/yuyan/工作/AirCue/README.md` covering architecture, build/signing, provider/model/speech setup, Guide Mode, shortcuts, and privacy/isolation.
- **Final Verification**:
  1. `cd /Users/yuyan/工作/AirCue && Scripts/test-core.sh` (0 failures).
  2. `./build.sh && codesign --verify --strict --verbose=2 dist/AirCue.app`.
  3. `dist/AirCue.app/Contents/MacOS/AirCue --status`.
  4. Configure AirCue's isolated Keychain (`com.aircue.mac.connection`) via `--configure-stdin`, inspect `/models` on the configured endpoint to select optimal primary/fallback vision models & ASR, and run live locate/app self-tests (pausing immediately to request user TCC authorization if Accessibility / Screen Recording / Microphone are not yet granted).
