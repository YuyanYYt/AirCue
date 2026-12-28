# AirCue Windows 11 — 40-Agent Swarm Audit Log (`40-auditor-final-signoff`; Updated Through 61 Runs)

**Audit Date:** 2026-12-28 (UTC+8)
**Auditor Agent:** `40-auditor-final-signoff` (Agent #40 of 40) *(§10 updated by `#47` `s3b`; §11 appended by `#61` `14-v065-final-auditor` — **61 distinct agent runs total**: `#01`–`#40` original + `#41`–`#47` supplemental + `#48`–`#61` Wave 7 v0.6.5 fusion)*
**Target Worktree:** `/Users/yuyan/工作/AirCue-windows` (branch `feat/windows-aircue`, branched cleanly from `main` v0.6.4 commit `9a9a08a`)
**Final Verdict:** **`GO_FOR_WINDOWS_CI`** *(Re-confirmed post-§11 Wave 7 v0.6.5 Fusion Port; supersedes Wave 6c `CONDITIONAL_GO` and updates §10. NOT `SHIPPED` — `.NET 9` / WinUI 3 compilation, xUnit execution, and Windows 11 hardware validation have NOT been run on this macOS host. `verify-static.py` is now **`20/20` PASS** (exit `0`). See §11.4 for one local-artifact honesty finding: `cptdive_core.dll` on disk is stale from `s2a` (`18:19:08`) because Wave-7 agents ran `cargo xwin build` without `--lib --crate-type cdylib`; `.github/workflows/windows.yml:62` uses `cargo rustc ... --lib --crate-type cdylib` so CI builds a fresh Wave-7 DLL.)*

> **Honesty & Non-Fabrication Notice:** Records in §§1–9 are drawn from `/Users/yuyan/.gemini/antigravity/brain/97d5e2ae-4867-40c3-8fb4-e94f4a553270/scratch/swarm_state/`, §10 from `supplemental_state/`, and §11 from `v065_fusion_state/` (`7a`–`7e`) plus read-only checks inside `/Users/yuyan/工作/AirCue-windows`. Three upstream **prompt-truncation incidents** occurred during Waves 2–5 (Chair #14, Core Gate #18, Board #34); each is disclosed explicitly rather than fabricated. Waves 1–6 never read or touched sibling repos (`/Users/yuyan/工作/AirCue`, `/Users/yuyan/工作/AirCue-v064`, `/Users/yuyan/工作/CptDive`); Wave 7 consulted `/Users/yuyan/工作/AirCue-v064` and `aircue_v065_4model_fusion_plan.md` **strictly read-only** and never modified a single byte in any sibling repo. On this macOS host, `.NET 9` SDK is **not installed** and WinUI 3 XAML requires Windows, so zero C# compilation, XAML compilation, or xUnit execution is claimed.

---

## 1. Full 40-Agent Roster Table (`#01`–`#40`)

Every agent operated under strict isolation inside `/Users/yuyan/工作/AirCue-windows` (or read-only against swarm state).

| # | Swarm ID | Internal `agent_id` | Wave | Role | Access / Scope | Recorded Outcome |
|---|---|---|---|---|---|---|
| 01 | `01-scout-core-rust` | `core-readonly-audit` | Wave 1 | Rust core & C ABI scout | Read-only: `Core/` | Completed; documented 6 Rust exports + 6 header-only inline helpers |
| 02 | `02-scout-session-engine` | `aircue-v064-core-audit` | Wave 1 | v0.6.4 session/engine scout | Read-only: `Domain`, `ActionBatch`, `ActionFeedback`, `DestructiveGuard`, `LongHorizonEngine`, `VisualCaretDetector`, `Session.swift` | Completed; extracted v0.6.4 state machines & invariants |
| 03 | `03-scout-protocols-probe` | `aircue-windows-readonly-audit` | Wave 1 | Protocols & `CoordinateSpaceProbe` scout | Read-only: `SharedKVMemory`, `ModelProfiles`, `DuplexOmniWSTransport`, `RealtimeClient`, `Connection.swift` | Completed; mapped probe spec & protocol contracts |
| 04 | `04-scout-live-voice` | `aircue-windows-voice-live-audit` | Wave 1 | Live voice & safety scout | Read-only: 12 voice/live Swift files (`LiveTurnRouter`..`VoiceOnsetTimeline`) | Completed; audited live routing & onset timeline |
| 05 | `05-scout-memory-search` | `aircue-windows-sources-audit` | Wave 1 | Memory & search scout | Read-only: 12 memory/routing Swift files | Completed; flagged 2 regex exceptions in `WorkingMemory.swift` |
| 06 | `06-scout-os-win-io` | `aircue-windows-os-audit` | Wave 1 | OS integration scout | Read-only: 9 macOS OS-integration Swift files | Completed; mapped onto 10 Windows OS interfaces + API hazards |
| 07 | `07-scout-ui-storage` | `aircue-windows-ui-store-audit` | Wave 1 | UI, overlay & SQLite scout | Read-only: 9 UI/store/diag Swift files | Completed; extracted exact 7-table SQLite schema |
| 08 | `08-scout-base-plan-gaps` | `1063b254-f2ec-4c40-9b9b-c2d8fb32f368` | Wave 1 | Base-plan drift scout | Read-only: research doc vs v0.6.4 `9a9a08a` | Completed; flagged base plan reflected v0.6.2 (`81beecd`/`41970b6`) |
| 09 | `09-architect-proposer` | `09-architect-proposer` | Wave 2 | RFC-v1 architect proposer | Read-only: repo & Wave-1 outputs | Submitted RFC-v1 (8 key findings, 5 contracts/risks); Chair-recorded ballot `CONDITIONAL_ACCEPT` |
| 10 | `10-critic-security` | `10-critic-security` | Wave 2 | Security critic | Read-only: RFC-v1 & repo | `BLOCK_UNTIL_FIXED` (12 objections: 7×P0, 5×P1; 11 required changes); delivered to Chair #14 (items 8+ truncated in prompt) |
| 11 | `11-critic-windows-os` | `11-critic-windows-os` | Wave 2 | Windows OS critic | Read-only: RFC-v1 & Win32/WinAppSDK contracts | `BLOCK_UNTIL_FIXED` (10 objections, 7 required changes) saved in `wave2_critiques.json`; **NOT delivered to Chair #14** (prompt truncation) |
| 12 | `12-critic-parity-v064` | `12-critic-parity-v064` | Wave 2 | v0.6.4 parity critic | Read-only: RFC-v1 vs v0.6.4 Swift | `BLOCK_UNTIL_FIXED` (10 objections, 10 required changes) saved in `wave2_critiques.json`; **NOT delivered to Chair #14** (prompt truncation) |
| 13 | `13-critic-perf-build` | `13-critic-perf-build` | Wave 2 | Perf & build critic | Read-only: RFC-v1 & toolchain | `BLOCK_UNTIL_FIXED` (7 objections, 6 required changes) saved in `wave2_critiques.json`; **NOT delivered to Chair #14** (prompt truncation) |
| 14 | `14-chair-rfc-consensus` | `14-chair-rfc-consensus` | Wave 2 | RFC consensus chair | Read-only: RFC-v1 + delivered critiques | Issued `RFC-v2 FINAL` (`CONDITIONAL_FREEZE_PENDING_TRUNCATED_CRITIQUES`; 14 decision records; 11 ownership slots) |
| 15 | `15-core-change-proposer` | `15-core-change-proposer` | Wave 3 | `Core/` change-order proposer | Read-only: `Core/` | Submitted surgical change order (12 key findings, 9 risks; truncated at item 6 in Chair #18 prompt) |
| 16 | `16-core-reviewer-security` | `16-core-reviewer-security` | Wave 3 | `Core/` security reviewer | Read-only: change order & `Core/` | `BLOCK_UNTIL_FIXED` (8 objections, 8 required changes; truncated inside `required_changes` in Chair #18 prompt) |
| 17 | `17-core-reviewer-compat` | `17-core-reviewer-compat` | Wave 3 | `Core/` macOS compat reviewer | Read-only: change order & `Core/` | `BLOCK_UNTIL_FIXED` (6 objections, 6 required changes) saved in `wave3_core_reviews.json`; **omitted from Chair #18 prompt** |
| 18 | `18-core-chair-gate` | `18-core-chair-gate` | Wave 3 | `Core/` change-order gate chair | Read-only: `Core/` | `approved: True` for chair-authored Change Order (13 FFI macro/sig entries, 9 rejected/deferred items; mandated post-impl review) |
| 19 | `19-builder-core-rust` | `builder-core-rust` | Wave 4a | Rust core & DLL builder | Owner: 6 `Core/` files (`Cargo.toml`, `CptCore.h`, `cpt_core_ffi.h`, `cpt_hid_mac.h`, `src/lib.rs`, `src/tokenizer.rs`) | Built `cptdive_core.dll` (1,213,440 B baseline), macOS libs, 21/21 `cargo test` passed (`platform_windows` inline in `lib.rs` to stay inside 6-file whitelist) |
| 20 | `20-builder-sln-and-docs` | `windows-scaffold-ci-docs-builder` | Wave 4a | Solution, CI, WebRTC stub & docs builder | Owner: 9 files (`.sln`, `Directory.Build.props`, `README.md`, `build-core-windows.sh`, `cpt_webrtc_stub/*`, `windows.yml`, `docs/windows-research/00..01`) | Completed; `bash -n`, PyYAML, and UUID/sln checks exited 0 |
| 21 | `21-builder-cs-domain-ffi` | `aircue-core-foundation` | Wave 4a | `AirCue.Core` domain, interfaces & FFI builder | Owner: 28 files (`AirCue.Core.csproj`, `Domain/*`, `Interfaces/*`, `Interop/*`) | Completed; static brace/XML-doc checks passed (not `dotnet` compiled) |
| 22 | `22-builder-cs-protocols-probe` | `wave-4b-protocols` | Wave 4b | `AirCue.Core` protocols & probe builder | Owner: 8 files (`Protocols/*`) | Completed; static checks passed (not `dotnet` compiled) |
| 23 | `23-builder-cs-engine-memory` | `wave-4b-engine-memory` | Wave 4b | `AirCue.Core` engine & memory builder | Owner: 12 files (`Engine/*`, `Memory/*`) | Completed; static checks passed (not `dotnet` compiled) |
| 24 | `24-builder-cs-live-routing` | `aircue-core-live-routing-storage` | Wave 4b | `AirCue.Core` live, routing & storage builder | Owner: 20 files (`Live/*`, `Routing/*`, `Storage/*`) | Completed; static checks passed (not `dotnet` compiled) |
| 25 | `25-builder-win-platform-capture` | `windows-platform-capture-uia-overlay` | Wave 4b | Win32 capture, OCR, UIA & overlay builder | Owner: 12 files (`AirCue.Platform.Windows.csproj`, `Capture/*`, `Accessibility/*`, `Overlay/*`) | Completed; static checks passed (not `dotnet` compiled) |
| 26 | `26-builder-win-platform-input` | `wave4b-input-audio-system` | Wave 4b | Win32 input, audio, shell & vault builder | Owner: 14 files (`Input/*`, `Audio/*`, `System/*`) | Completed; static checks passed (not `dotnet` compiled) |
| 27 | `27-builder-win-ui` | `aircue-app-wave4b` | Wave 4b | WinUI 3 app & Fluent surfaces builder | Owner: 38 files (`windows/src/AirCue.App/**`) | Completed; 14 XML/XAML parsed, 9 XAML pairs matched (not compiled) |
| 28 | `28-builder-cs-tests` | `aircue-core-tests-author` | Wave 4b | xUnit test suite builder | Owner: 8 files (`windows/tests/AirCue.Core.Tests/**`) | Completed; static checks passed (11 `[Fact(Skip=...)]` placeholders; not run) |
| 29 | `29-reviewer-rust-ffi` | `reviewer-ffi-abi` | Wave 5 | Rust & C ABI reviewer | Read-only: `Core/`, `CoreNative.cs`, `cptdive_core.dll`, `cpt_webrtc_ffi.h` | `CHANGES_REQUESTED` — 7 findings (1 HIGH, 3 MEDIUM, 3 LOW); 9/9 ABI match |
| 30 | `30-reviewer-security` | `red-team-security-reviewer` | Wave 5 | Red-team security reviewer | Read-only: `Core/` & `windows/` | `BLOCK` — 18 findings (3 CRITICAL, 5 HIGH, 8 MEDIUM, 2 LOW); truncated at `SEC-009` in Board #34 prompt |
| 31 | `31-reviewer-win32-ui` | `windows-readonly-audit` | Wave 5 | Win32 / WinUI 3 / CI reviewer | Read-only: `AirCue.Platform.Windows/`, `AirCue.App/`, `.github/` | `CHANGES_REQUESTED` — 18 findings (3 CRITICAL, 7 HIGH, 6 MEDIUM, 2 LOW); **omitted from Board #34 prompt** |
| 32 | `32-reviewer-protocol-probe` | `protocols-reviewer` | Wave 5 | Protocols & probe reviewer | Read-only: `AirCue.Core/Protocols/` | `CHANGES_REQUESTED` — 13 findings (3 HIGH, 5 MEDIUM, 5 LOW); **omitted from Board #34 prompt** |
| 33 | `33-reviewer-parity-session` | `aircue-windows-core-reviewer` | Wave 5 | v0.6.4 parity & session reviewer | Read-only: `AirCue.Core/{Engine,Memory,Live,Routing,Storage}/`, tests | `CHANGES_REQUESTED` — 15 findings (3 CRITICAL, 4 HIGH, 7 MEDIUM, 1 LOW); **omitted from Board #34 prompt** |
| 34 | `34-board-remediation` | *(key: `wave5_board_decision.json`)* | Wave 5 | Remediation board chair | Read-only: delivered reviews (`#29`, `#30` up to `SEC-009`) | Approved 14 fixes (`core=7`, `cs_core=2`, `win_ui=5`); rejected/deferred/corrected 7 items; flagged `#31`–`#33` need supplemental board pass |
| 35 | `35-fixer-core-rust` | `core-windows-fixer` | Wave 6a | `Core/` remediation fixer | Owner: `Core/src/lib.rs`, `Core/cpt_core_ffi.h`, `Core/.cargo/config.toml`, `cptdive_core.dll` | All 7 fixes applied; `cargo test` 25/25 pass; static-CRT DLL rebuilt (1,326,592 B) |
| 36 | `36-fixer-cs-core` | `aircue-core-fixes-06e3f8e5` | Wave 6a | `AirCue.Core` remediation fixer | Owner: `AirCueSession.cs`, `CoreFfiClient.cs`, `SecurityAndGuardsTests.cs` | Both fixes applied + `[LiveCoreFact]` regression test added; static readback OK (not `dotnet` compiled) |
| 37 | `37-fixer-win-platform-ui` | `41e47403-523e-4c21-bac3-911480a8ad6a` | Wave 6a | Win32 platform & UI remediation fixer | Owner: 10 files (`SettingsWindow`, `JobObjectShellExecutor`, `SendInputInjector`, `DpapiVault`, `RiskConfirmDialog`, `RiskConfirmViewModel`, `AppModels`, `MainTrayController`) | All 5 fix bundles applied; XML + brace + static assertions exit 0 (not `dotnet` compiled) |
| 38 | `38-verifier-static-ci` | `verify-static-agent` | Wave 6b | Static & CI verifier | Owner: `windows/scripts/verify-static.py` | **PASS** — `8/8` checks exit 0 (after fixing 2 false positives in scanner itself) |
| 39 | `39-verifier-macos-regression` | `macos-regression-verifier` | Wave 6b | macOS regression verifier | Read-only: `/Users/yuyan/工作/AirCue-windows` | **PASS** — 0 edits to `Sources/`/`Tests/`/`Resources/`/`build.sh`/`Scripts/`, 6/6 clang syntax checks exit 0, `swiftc` minimal bridging exit 0, 25/25 `cargo test` pass |
| 40 | `40-auditor-final-signoff` | `40-auditor-final-signoff` | Wave 6c | Final swarm auditor | Owner: `docs/windows-research/05-40agent-swarm-audit-log.md` | **COMPLETE** — Audit record written; verdict **`CONDITIONAL_GO`** |

---

## 2. Git Branch & Isolation Record

Directly confirmed via `git -C /Users/yuyan/工作/AirCue-windows worktree list`, `branch -vv`, `log -n 3 --oneline`, `diff --stat main`, and `status -s`:

```text
"/Users/yuyan/工作/AirCue"         93cb507 [feat/android-aircue]   (UNTOUCHED — dirty sibling worktree)
"/Users/yuyan/工作/AirCue-v064"    9a9a08a [main]                  (UNTOUCHED — dirty sibling worktree)
"/Users/yuyan/工作/AirCue-windows" 9a9a08a [feat/windows-aircue]   (ACTIVE ISOLATED WORKTREE)
```

- **Base Commit:** `9a9a08a` (`feat(mac): v0.6.4 opaque zero-AX visual caret gate, strict R2 draft/send separation, and cross-turn ledger`).
- **Tracked Modifications (`git diff --stat main` — 4 files total, all under `Core/`):**
  - `Core/Cargo.toml` (`+1 / -1`)
  - `Core/CptCore.h` (`+4 / -207`; umbrella splitting out `cpt_core_ffi.h` + `cpt_hid_mac.h`)
  - `Core/src/lib.rs` (`+2500` total diff lines; includes inline `pub(crate) mod platform_windows` + tests)
  - `Core/src/tokenizer.rs` (`+159` diff lines)
  - Combined: **`4 files changed, 2533 insertions(+), 339 deletions(-)`**.
- **Protected macOS Paths (`git diff --name-only main -- Sources/ Tests/ Resources/ build.sh Scripts/`):** **0 files changed** (completely untouched).
- **Untracked Additions (`git status -s`):** `.github/`, `Core/.cargo/`, `Core/cpt_core_ffi.h`, `Core/cpt_hid_mac.h`, `Core/target/`, `docs/windows-research/`, `windows/`.
- **Siblings Never Touched:** `/Users/yuyan/工作/AirCue` (Android branch `feat/android-aircue`), `/Users/yuyan/工作/AirCue-v064` (`main`), and `/Users/yuyan/工作/CptDive` were never read or modified by this auditor or predecessor swarm agents.

---

## 3. Wave 2 RFC Debate Summary (`09` Proposer + `10`–`13` Critics + `14` Chair)

### Verbatim Chair Vote Tally (`wave2_rfc_v2.json` — `14-chair-rfc-consensus`)

```text
Total seats: 5 (1 proposer + 4 critics) | Delivered ballots: 2 | Truncated/Undelivered: 3
- 09-architect-proposer: CONDITIONAL_ACCEPT (submitted RFC-v1; superseded by RFC-v2 FINAL technical resolutions pending confirmation on Windows Action::Shell Confirm default and HardBlock tier)
- 10-critic-security: BLOCK_UNTIL_FIXED (12/12 delivered objections — 7×P0, 5×P1 — resolved in RFC-v2 FINAL; re-ballot/verification pending Wave-4 implementation of Core/src/platform_windows.rs + C# security gates; required_changes items 8+ were truncated in prompt)
- Critic #2 (ID truncated in prompt): NOT_RECEIVED_TRUNCATED (no ballot recorded; Chair refused to fabricate)
- Critic #3 (ID truncated in prompt): NOT_RECEIVED_TRUNCATED (no ballot recorded; Chair refused to fabricate)
- Critic #4 (ID truncated in prompt): NOT_RECEIVED_TRUNCATED (no ballot recorded; Chair refused to fabricate)
Quorum rule: Every DELIVERED BLOCK_UNTIL_FIXED item has an explicit consensus-ready resolution in RFC-v2 FINAL. Full 5/5 ratification requires re-delivering Critics #2–#4 without truncation.
```

> **Cross-Check Note (Auditor Discovery from `wave2_critiques.json`):** Although Chair #14's prompt truncated Critics #2–#4, all four critics' full ballots **are** persisted in `wave2_critiques.json`:
> - `10-critic-security`: `BLOCK_UNTIL_FIXED` (12 objections, 11 required changes) — delivered to Chair #14 (items 8+ of `required_changes` truncated).
> - `11-critic-windows-os`: `BLOCK_UNTIL_FIXED` (10 objections, 7 required changes) — **unprocessed by Chair #14** (includes WGC borderless vs `WindowsPackageType=None`, D2D/DComp + `WS_EX_LAYERED` + `WDA_EXCLUDEFROMCAPTURE` conflict, `LowLevelHooksTimeout` unhooking, COM UIA MTA lifecycle, `CreateProcessW`+Job Object race, WASAPI loopback/HFP, `ABM_GETTASKBARPOS` primary-only).
> - `12-critic-parity-v064`: `BLOCK_UNTIL_FIXED` (10 objections, 10 required changes) — **unprocessed by Chair #14** (includes `VoiceOnsetSceneTimeline`, `LiveTurnRouter`/`LiveEarlyClauseGate`, `SharedVisionKVSession` parity).
> - `13-critic-perf-build`: `BLOCK_UNTIL_FIXED` (7 objections, 6 required changes) — **unprocessed by Chair #14**.
>
> Formal 5/5 ratification remains **open** until Critics #11–#13 are re-evaluated against the shipped code (see §9).

### Key RFC-v2 FINAL Decisions (`docs/windows-research/01-rfc-v2-windows-aircue.md` & `wave2_rfc_v2.json`)

- **Accepted (11 items from `10-critic-security` + line-number audit):**
  - Mandatory additive `cpt_validate_platform`, `cpt_review_platform`, and `cpt_parse_dsl_platform` (`CPT_PLATFORM_MACOS = 1u`, `CPT_PLATFORM_WINDOWS = 2u`); legacy 6 exports remain macOS-default.
  - Immutable 3-tier `EnforcementDecision` (`Allow` / `Confirm` / `HardBlock`) — `userConfirmed` / `highRiskConfirm` / `strict` cannot override `HardBlock`.
  - Pre-rule Windows path canonicalizer (backslash, UNC, device paths `\\.\`/`\\?\`, ADS, trailing dots/spaces).
  - Windows hotkey fix (`DELETE`/`DEL` maps to Forward Delete on Windows, not `BACKSPACE` as in macOS `lib.rs:275`); shortcut translation (`CMD -> CTRL`, `CMD+Q -> ALT+F4`, etc.) executes strictly **before** Rust review.
  - UIPI elevation checks (`TokenElevation` + `TokenIntegrityLevel`), self-PID/HWND exclusion, `NativeDllGuard` (`SetDefaultDllDirectories` + absolute-path loading).
  - `VoiceOnsetTimeline` privacy purge fix (`isBlockedTarget` returns `purgeAll: true` on secure desktop); R2 nil-header fail-closed (`false`); `SendInput` CSPRNG `dwExtraInfo` tag filtering both `LLKHF_INJECTED` and `LLKHF_LOWER_IL_INJECTED`.
  - DPAPI `CurrentUser` + per-install `optionalEntropy` + `CRYPTPROTECT_UI_FORBIDDEN` + `ZeroMemory` + no plaintext fallback; reparse-point & `nNumberOfLinks == 1` handle validation; clipboard privacy formats; single-instance mutex + user-SID named pipe (`PIPE_REJECT_REMOTE_CLIENTS`).
  - `RiskConfirmDialog` 400–600 ms arm cooldown, cancel default, reject bare Enter & bare Space on high-risk, `Ctrl+Enter` non-injected confirmation.
  - URL-decoded query-secret denylist; `cpt_delta` wrapped in `std::panic::catch_unwind`.
- **Accepted with Modification (2 items):** PowerShell/CMD obfuscation & destructive command rules (P0 #4), and Redactor/PromptSanitizer fixes (P1 #4).
- **Not Received / Deferred (1 item):** Critics #2–#4 (`NOT_RECEIVED_TRUNCATED`) + tail of `RFC-v1.key_findings[5]` and `10-critic-security.required_changes[7..]`; Phase 2 LiveKit `libwebrtc` (`cptdive_webrtc.dll`) deferred behind `NullWebRTCPeer` + `DuplexOmniWSPeer` and `cpt_webrtc_ffi.h` stub.

---

## 4. Wave 3 `Core/` Change-Order Board Ruling (`15`–`18`)

- **Proposal (`15-core-change-proposer`):** Surgical `Core/` change order preserving 100% macOS ABI compatibility (truncated after `key_findings[6]` in Chair #18's prompt).
- **Reviews (`wave3_core_reviews.json`):**
  - `16-core-reviewer-security`: `BLOCK_UNTIL_FIXED` (8 objections — truncated proposal, false `serde_json` duplicate-key claim, `strip_shell_quotes_and_escapes` backslash-stripping bug, `review_windows` target hardening, hotkey/close coverage, `userConfirmed` contract, `clean_shell` control chars, `MAX_JSON_BYTES`/`tokenizer.rs`).
  - `17-core-reviewer-compat`: `BLOCK_UNTIL_FIXED` (6 objections — `cdylib` vs macOS static link risk, `tests::ctx()` struct literal break, truncated proposal, macOS error `reason` byte-compat drift, `CPT_CORE_API` coverage, unverified build). **Omitted from Chair #18's prompt; not fabricated.**
- **Chair Gate Ruling (`18-core-chair-gate`, `wave3_core_gate.json`):**
  - **`approved: True`** — approved implementing the **chair-authored Section 1–6 Change Order** (NOT the truncated draft), mandating independent post-implementation diff review (fulfilled by Wave 5 `#29` & `#30`).
  - Frozen C ABI (13 macro/signature items): `CPT_MAX_JSON_BYTES 65536u`, `CPT_PLATFORM_MACOS 1u`, `CPT_PLATFORM_WINDOWS 2u`, `CPT_CALL __cdecl` / `CPT_CORE_API` DLL import-export macro, and 9 exports (`cpt_validate`, `cpt_review`, `cpt_parse_dsl`, `cpt_validate_platform`, `cpt_review_platform`, `cpt_parse_dsl_platform`, `cpt_free`, `cpt_map`, `cpt_delta`).
  - **9 Rejected / Deferred Items:** truncated proposal §8; absent 2nd reviewer critique (not fabricated); false `serde_json` duplicate-key guarantee (mandated `tokenizer::validate_no_duplicate_json_keys`); reusing macOS `strip_shell_quotes_and_escapes`/`split_shell_segments` on Windows; exact-name-only `ALT+F4` matching; silent `"platform": null` acceptance & ambiguous invalid `platform_id` return; claim that `catch_unwind` on `cpt_delta` breaks C ABI; hardcoded `65_536` cap & unfixed `tokenizer.rs:196` O(N²) UTF-8 scan; narrow read-only `Action::Shell` allowlist (`DEFERRED_PHASE2`) and host-side Windows protections (out of scope for `Core/`).

---

## 5. Wave 4 Build Deliverables Summary (`#19`–`#28`, 155 Builder File Writes)

| Area | Builders | Disk File Count | Notes |
|---|---|---|---|
| **Native Rust `Core/` + `cptdive_core.dll`** | `#19` (`builder-core-rust`) | 4 modified + 2 new headers + `Core/.cargo/config.toml` (Wave 6a) | `Core/src/lib.rs` (5,315 lines incl. `pub(crate) mod platform_windows`), `tokenizer.rs` (1,904 lines), `cpt_core_ffi.h` (82 lines), `cpt_hid_mac.h` (209 lines), `CptCore.h` (7 lines). Zero new Cargo dependencies (`Core/Cargo.lock` unchanged). Wave 4a baseline DLL: 1,213,440 B (SHA-256 `49128549233c8dee561ee6f947e55ae61d5ac7883e402d4933a559ec05e12d43`). |
| **`AirCue.Core` (`net9.0` pure C#)** | `#21` (28), `#22` (8), `#23` (12), `#24` (20) | **68 files** (67 `.cs`) | Zero Windows SDK/WinUI/AppKit leaks; covers Domain, Interfaces, Interop (`[LibraryImport("cptdive_core")]`), Protocols (`CoordinateSpaceProbe`, `StrictJson`, `EndpointValidator`, `DuplexOmniWSPeer`), Engine (`AirCueSession`, `R2DraftState`, `DestructiveGuard`, `ProgressGuard`, `VisualCaretGate`, `VoiceOnsetTimeline`, `CrossTurnLedger`), Memory, Live, Routing, Storage. |
| **`AirCue.Platform.Windows` (`net9.0-windows10.0.22621.0`)** | `#25` (12), `#26` (14) | **26 files** (25 `.cs`) | WGC/DXGI capture, WIC/OCR, MTA UIA, Direct2D overlay host, `SendInputInjector`, `LowLevelHookThread`, `WasapiAudioCapture`, `JobObjectShellExecutor`, `DpapiVault`, `WindowsDoctor`, `WindowsPlatformPolicy`. |
| **`AirCue.App` (WinUI 3, `WindowsPackageType=None`)** | `#27` (38) | **38 files** (23 `.cs`, 9 `.xaml`) | Solution composition root, `app.manifest`, `Package.appxmanifest`, `MainTrayController`, `SettingsWindow`, `RiskConfirmDialog`, `OnboardingWindow`, `Direct2DOverlayHost` (note duplicate with `Platform.Windows`), Fluent 2 views & ViewModels. |
| **`AirCue.Core.Tests` (xUnit, `net9.0`)** | `#28` (8) | **8 files** (7 `.cs`) | `TestFakes.cs`, `CoreNativeAndFfiTests.cs`, `CoordinateSpaceProbeTests.cs`, `StrictJsonAndSharedKvTests.cs`, `SecurityAndGuardsTests.cs`, `EngineAndActionBatchTests.cs`, `LiveAndRoutingTests.cs` (11 `[Fact(Skip=...)]` placeholders for modules absent mid-Wave-4b). |
| **Scaffold, Stub, Scripts, CI & Docs** | `#20` (9) + `#38` (`verify-static.py`) | 3 root + 2 `native/` + 2 `scripts/` + 1 `.github/` + 2 `docs/windows-research/` | `windows/AirCue.Windows.sln`, `Directory.Build.props` (`ManagePackageVersionsCentrally=false`, `TreatWarningsAsErrors=true`, `Nullable=enable`), `windows/README.md`, `windows/native/cpt_webrtc_stub/{cpt_webrtc_ffi.h,README.md}`, `windows/scripts/{build-core-windows.sh,verify-static.py}`, `.github/workflows/windows.yml`, `docs/windows-research/00..01`. |

Total under `windows/` (excluding `Core/`, `.github/`, `docs/`): **147 files** (**122 `.cs`**, **9 `.xaml`**) verified on disk.

---

## 6. Wave 5 Code Review Findings & Wave 6a Remediation Board Rulings

### Wave 5 Independent Reviews (`wave5_reviews.json`)

| Reviewer | Verdict | Findings | Severity Breakdown | Delivered to Board #34? |
|---|---|---|---|---|
| `29-reviewer-rust-ffi` | `CHANGES_REQUESTED` | 7 | 1 HIGH, 3 MEDIUM, 3 LOW | Yes (all 7) |
| `30-reviewer-security` | `BLOCK` | 18 | 3 CRITICAL, 5 HIGH, 8 MEDIUM, 2 LOW | Partial — truncated inside `SEC-009.proposed_fix` (`SEC-010`..`SEC-018` undelivered) |
| `31-reviewer-win32-ui` | `CHANGES_REQUESTED` | 18 | 3 CRITICAL, 7 HIGH, 6 MEDIUM, 2 LOW | **NO** (prompt truncation) |
| `32-reviewer-protocol-probe` | `CHANGES_REQUESTED` | 13 | 3 HIGH, 5 MEDIUM, 5 LOW | **NO** (prompt truncation) |
| `33-reviewer-parity-session` | `CHANGES_REQUESTED` | 15 | 3 CRITICAL, 4 HIGH, 7 MEDIUM, 1 LOW | **NO** (prompt truncation) |

### Wave 5 Remediation Board Rulings (`wave5_board_decision.json`) — 14 Approved, 7 Rejected/Deferred/Corrected

**Approved & Fixed in Wave 6a:**
- **`Core/` Rust — 7 fixes (`35-fixer-core-rust`):**
  1. `[CRITICAL][SEC-001]` Check raw stripped prefixes (`\\.\`, `\\?\`, `\??\`, `\\?\GLOBALROOT\`, UNC `\\`) **before** `collapse_backslashes()` in `is_catastrophic_windows_path`.
  2. `[CRITICAL][SEC-003]` PowerShell/CMD obfuscation & `Action::Shell` gating (Unicode dashes `U+2013..U+2015`, trailing `:value` strip, etc.).
  3. `[HIGH][FFI-WIN-001 + SEC-004]` Run `expand_attached_cmd_flags` after wrapper stripping (`cmd /c`, `call`, `powershell -c`); split combined slash switches; handle `Remove-Item -Recurse:$true` and PS `{`/`}` delimiters.
  4. `[HIGH][FFI-WIN-003 + SEC-005]` `normalize_target_name` trims trailing `[' ', '.']` before and after stripping `.exe`/`.msc`/etc.
  5. `[MEDIUM][FFI-WIN-002]` Add `"SHIFT+F3"` to `normalize_windows_keys` allowlist (parity with `MenuIntent.FindPrevious`).
  6. `[MEDIUM][FFI-DLL-001]` Configure static CRT in `Core/.cargo/config.toml` and rebuild `cptdive_core.dll` removing `VCRUNTIME140.dll` & `api-ms-win-crt-*.dll`.
  7. `[LOW][FFI-HDR-001]` Add `#elif defined(CPT_CORE_EXPORTS)` `__declspec(dllexport)` branch + host comment in `Core/cpt_core_ffi.h`.
- **`AirCue.Core` C# — 2 fixes (`36-fixer-cs-core`):**
  1. `[CRITICAL][SEC-002]` Fix inverted confirmation gate at `AirCueSession.cs:919-920` (now unconditional `if (needsConfirm)` regardless of `HighRiskConfirm=false && Strict=false`). Added `[LiveCoreFact] LiveHighRiskConfirmStillRequestsApprovalWhenPrefsDisableConfirm` in `SecurityAndGuardsTests.cs:422+`.
  2. `[MEDIUM][FFI-CS-001]` Extend `CoreFfiClient.Review()` (line 183) and `RunSelfTest()` (line 328) catch filters for `BadImageFormatException`, `UnauthorizedAccessException`, and `InvalidOperationException`.
- **`AirCue.Platform.Windows` + `AirCue.App` — 5 fix bundles (`37-fixer-win-platform-ui`, 10 files):**
  1. `[CRITICAL][SEC-002 UI]` Lock/disable `HighRiskConfirmSwitch` as always-on in `SettingsWindow.xaml:83` / `.xaml.cs:86,167`.
  2. `[HIGH][SEC-006 + SEC-005 cwd]` `JobObjectShellExecutor.cs`: replace `inheritHandles: true` with `STARTUPINFOEXW` + `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`, PATH/memory/env scrubbing, `SecretRedactor`, and `GetFinalPathNameByHandleW` cwd canonicalization.
  3. `[HIGH][SEC-007]` `SendInputInjector.cs`: check every privacy-format `SetClipboardBytes` return value; widen paste fallback window to 300 ms; zero plaintext on `SetClipboardData == 0`.
  4. `[HIGH][SEC-008]` `DpapiVault.cs`: replace ineffective `SetNamedPipeHandleState(..., PIPE_REJECT_REMOTE_CLIENTS)` with `CreateNamedPipe` flag; harden DPAPI vault path/IPC/clipboard handling.
  5. `[HIGH][SEC-009]` `RiskConfirmDialog.xaml(.cs)`, `RiskConfirmViewModel.cs`, `AppModels.cs`, `MainTrayController.cs`: reject auto-repeat Enter and tighten confirmation input guards.

**Rejected / Deferred / Corrected (7 items in `rejected_or_deferred`):**
1. *Note:* `FFI-WRTC-001` (`cpt_webrtc_ffi.h`) and items 1–3 of `rejected_or_deferred` cover deferred Phase 2 stub items and `explorer.exe` window/tab close gating (`Close(app)` remains blocked; secure-desktop `VAULT_PROCESSES` remain blocked).
2. `[DEFERRED][SEC-006 partial]` Full LowIL/AppContainer/restricted-token DPAPI isolation for `JobObjectShellExecutor` child processes (deferred to Phase 2 to avoid breaking `git`/`dotnet`/`winget`).
3. `[DEFERRED][SEC-005 partial]` Static 8.3 short-name resolution (`APPDAT~1`, `CREDEN~1.JSO`) inside pure Rust `Core/` (unresolvable cross-platform without Windows FS; handled at runtime by `GetFinalPathNameByHandleW` in `JobObjectShellExecutor.cs`).
4. `[REJECTED][SEC-007 partial]` Mixing CSPRNG nonce into 32-bit `GenerateExtraInfoNonce()` on x86 (breaks `IsSentinelTagged` exact 32-bit check; Windows targets x64 where upper 32 bits carry tag and lower 32 bits carry nonce).
5. `[CORRECTION][SEC-003/005/007 minor overclaims]` Verified `'stop windefend'` was already blocked at `lib.rs:2941`; `'\appdata\local\aircue'` already substring-matches `'AirCue Dev'`/`'AirCue.'`; `GlobalFree` after `GlobalLock` failure runs on `GMEM_ZEROINIT` before `Marshal.Copy` (zeroing only required on `SetClipboardData == 0`).

### Unadjudicated Wave-5 Findings Requiring Supplemental Board Pass

Because prompt truncation dropped `SEC-010`..`SEC-018` (`30`) and **all** findings from `#31`, `#32`, and `#33`, the following **known build blockers and HIGH/CRITICAL defects remain OPEN** in the repository right now:

- **Guaranteed C# / WinUI 3 / CI Blockers (`#31` & `#33`):**
  - `WIN-001` [CRITICAL]: `CS0234` namespace shadowing — child namespace `AirCue.Platform.Windows.System` shadows `global::System` across `AirCue.Platform.Windows.*`.
  - `WIN-002` [CRITICAL]: `CS0117` — `new DesktopAcrylicBackdrop { Kind = kind }` in `AppThemeHelper.cs:44` (invalid in `Microsoft.WindowsAppSDK 1.6.250108002`).
  - `WIN-003` [CRITICAL]: Missing `windows/packaging/app.manifest.uiaccess` referenced by `AirCue.App.csproj:45` when `AirCueEnableUiAccess=true`.
  - `CS-001` / `CS-002` [CRITICAL]: `CS0104` ambiguous `Action?` (`System.Action` vs `AirCue.Core.Domain.Action`) in `LiveTurnRouter.cs:404-418,458` and `SkydiveRealtimeSession.cs:287-307`.
  - `CS-003` [CRITICAL]: `CS0103` missing `using AirCue.Core.Interfaces;` in `SpeechCommands.cs:1-3`.
  - `WIN-007` [HIGH]: `.github/workflows/windows.yml:121-126` sets `AIRCUE_NATIVE_CORE_DIR` instead of what `NativeCoreProbe` expects.
  - `WIN-008` [HIGH]: `Microsoft.Windows.CsWin32` (`0.3.106`) referenced without any `NativeMethods.txt`.
- **Unadjudicated HIGH Architecture / Security / Parity Defects (`#31`–`#33`):**
  - `WIN-004` / `WIN-005`: Duplicate `Direct2DOverlayHost` (`App/Views` vs `Platform.Windows/Overlay`, 120 Hz idle burn) and unwired `AirCueAppHost()` (`App.xaml.cs:29` leaves all 12 `PlatformServicesBundle` members null).
  - `WIN-006` (`SafeJobHandle` race/double-dispose), `WIN-009` (non-memory GDI clipboard backup skip), `WIN-010` (`WasapiAudioCapture` hardcoded `speechActive: false`).
  - `#32` (`F1` duplicate incompatible `CoordinateSpaceCacheEntry`; `F2` `ProbeHttpException` catch mismatch; `F3` `cts.Cancel()` before `socket.CloseAsync`).
  - `#33` (`PAR-001` unconditional ledger/guard reset on `StopImmediateAsync`; `PAR-002` R2 `editorBand` mismatch; `SEC-001` `VoiceOnsetTimeline.BuildWindow` lock release race; `DUP-001` duplicate cross-namespace `DestructiveGuard`/`CoordinateSpaceCacheEntry`).
  - `#30` `SEC-010`..`SEC-018` (MEDIUM/LOW: `WDA_EXCLUDEFROMCAPTURE` on `SettingsWindow`/`OnboardingWindow`, `RunStore`/`JsonlLogger` redaction, `StrictJson` `TryGetDuplicateKey`, `EndpointValidator`, `DestructiveGuard` macOS-only roles, `VisualCaretGate`, `review_windows` irreversible labels, `CrossTurnLedger` plaintext scope key, `VoiceOnsetTimeline` `CheckPrivacyGate`).

---

## 7. Wave 6b Verification Evidence

All outputs below are verbatim from `35-fixer-core-rust`, `38-verifier-static-ci`, and `39-verifier-macos-regression`, plus direct read-only confirmation by `40-auditor-final-signoff` (`ls -la`, `shasum -a 256`, `git diff --stat main`, `git worktree list`, file counts).

1. **Rust Unit Tests (`cargo test --locked --offline --manifest-path Core/Cargo.toml`):**
   - Exit code `0`: **`25 passed; 0 failed; 0 ignored; 0 doc-tests; 0.01s`** (increased from 21 in Wave 4a after 4 Wave 6a security regression tests).
2. **macOS Release Build (`cargo build --release --locked --offline --manifest-path Core/Cargo.toml`, run by `#35`):**
   - Exit code `0` (macOS `staticlib`, `cdylib`, `rlib` preserved in `Core/Cargo.toml:10`).
3. **Windows Cross-Compile (`cd /Users/yuyan/工作/AirCue-windows/Core && cargo xwin build --release --target x86_64-pc-windows-msvc --locked --offline --xwin-cache-dir /Users/yuyan/工作/知识库/dynakb-rs/.tools/xwin`, run by `#35`):**
   - Exit code `0`. *(Note: must invoke from CWD `Core/` so Cargo discovers `Core/.cargo/config.toml`; invoking with `--manifest-path` from outside `Core/` leaves `VCRUNTIME140.dll` dynamically imported.)*
   - Final artifact on disk (re-hashed by `#40`):
     - Path: `Core/target/x86_64-pc-windows-msvc/release/cptdive_core.dll`
     - Size: **`1,326,592` bytes** (baseline Wave 4a: `1,213,440` bytes)
     - SHA-256: **`5e2c744779a0df54cbf237e6d20bffe62c372b1d67abc3da8a7cd51c3c214d40`**
     - Machine / Format: PE32+ (`0x020b`), `x86_64` (`0x8664`)
     - PE32+ Imports (reduced via static CRT): **`[KERNEL32.dll, api-ms-win-core-synch-l1-2-0.dll, ntdll.dll, bcryptprimitives.dll]`** — **`VCRUNTIME140.dll` and all `api-ms-win-crt-*.dll` removed** (benign `lld-link LNK4099` warnings for cached CRT PDBs).
4. **PE DLL / Header / P/Invoke Export Parity (`38-verifier-static-ci` Check 6):**
   - Exact **`9 = 9 = 9`** symbol & arity parity across `Core/cpt_core_ffi.h`, `CoreNative.cs`, and `cptdive_core.dll`:
     `cpt_delta`, `cpt_free`, `cpt_map`, `cpt_parse_dsl`, `cpt_parse_dsl_platform`, `cpt_review`, `cpt_review_platform`, `cpt_validate`, `cpt_validate_platform`.
5. **Static & CI Suite (`python3 /Users/yuyan/工作/AirCue-windows/windows/scripts/verify-static.py`, run by `#38`, Python 3.13.14, PyYAML 6.0.3):**
   - Exit code `0`, **`8/8` checks passed**:
     - (1) XML/XAML/project/manifest: `16/16` valid.
     - (2) Workflow YAML (`.github/workflows/windows.yml`): `1/1` valid via PyYAML + stdlib fallback.
     - (3) `.sln` project paths (`windows/AirCue.Windows.sln`): `4/4` exist, unique GUIDs.
     - (4) XAML `x:Class` ↔ `.xaml.cs` partial class & namespace: `9/9` matched.
     - (5) C# delimiter balance & `AirCue.Core` isolation: `122/122` `.cs` balanced (`67` in `AirCue.Core`), zero `System.Drawing`/`AppKit`/`CoreGraphics`/`IOKit`/`NSWindow`/`CGEvent`/`Microsoft.UI`/`Windows.*` leaks, `TargetFramework=net9.0`.
     - (6) P/Invoke ↔ `Core/cpt_core_ffi.h` ↔ PE DLL: `9=9=9` parity.
     - (7) Secret scan: `157` text files scanned (`1,949` build/binary artifacts skipped), **`0` real secrets** (13 audited intentional unit-test fixtures excluded).
     - (8) Isolation: branch `feat/windows-aircue`, toplevel `AirCue-windows`, `2,106` touched paths vs `9a9a08a`, zero `Sources/`/`Tests/` edits.
   - *(Two initial false positives in `verify-static.py` — `#if/#else` dual parens and synthetic test markers — were fixed in the script before re-running to exit 0.)*
6. **macOS Header & Regression Check (`39-verifier-macos-regression`, Apple clang 21.0.0, Swift 6.4.4):**
   - **PASS** (read-only). `diff -u <(git show main:Core/CptCore.h) Core/cpt_hid_mac.h` confirmed all 6 macOS helper bodies (`cpt_gunzip`, `cpt_iokit_handle`, `cpt_validate_iog_coord`, `CptHIDHasAccess`, `cpt_hid_open_connection`, `CptHIDPostEvent`) preserved identically under `#ifdef __APPLE__`.
   - All **6/6** syntax checks exited `0` with zero warnings (`-Wall -Wextra`): Objective-C & C on `Core/CptCore.h`; Objective-C, C, C++, and C `-D_WIN32 -DCPT_CORE_STATIC` on `Core/cpt_core_ffi.h`.
   - `swiftc -swift-version 5 -typecheck -import-objc-header Core/CptCore.h` exited `0` on a minimal 2-line snippet calling `cpt_map`, `cpt_gunzip`, and `CptHIDHasAccess` (full macOS app target could not compile because `.build/frameworks/LiveKitWebRTC.framework` is absent in this worktree).
   - `Core/Cargo.toml:10` keeps `staticlib` and `rlib` alongside `cdylib`.

---

## 8. Honest Remaining Requirements Before Windows Release

1. **Supplemental Wave-5/Wave-6 Remediation Pass (REQUIRED BEFORE `windows-latest` CI):**
   - Adjudicate and fix all omitted findings from **`31-reviewer-win32-ui`**, **`32-reviewer-protocol-probe`**, **`33-reviewer-parity-session`**, and **`30-reviewer-security` `SEC-010`..`SEC-018`** (especially compile blockers `WIN-001`..`WIN-003`, `WIN-007`..`WIN-008`, `CS-001`..`CS-003`, wiring `AirCueAppHost` `WIN-005`, deduplicating `Direct2DOverlayHost` `WIN-004`, and `DUP-001`).
   - Add a `.gitignore` entry for `Core/target/` (currently untracked) so build artifacts are never accidentally committed.
2. **Governance / Quorum Closure:**
   - Re-evaluate Wave-2 Critics `#11`–`#13` (and Wave-3 Reviewer `#17`) against the actual implemented codebase to close the truncated-ballot audit gaps from Chair #14 and Gate #18.
3. **`.NET 9` SDK + WinUI 3 XAML Build & Unit Tests (`windows-latest` CI or Windows 11 host):**
   - Install `.NET 9` SDK + Windows App SDK 1.6 build tools, verify/lock exact NuGet versions into `packages.lock.json`, and run `dotnet restore`, `dotnet build` (`TreatWarningsAsErrors=true`), and `dotnet test` (including `LiveHighRiskConfirmStillRequestsApprovalWhenPrefsDisableConfirm` with `cptdive_core.dll` and resolving the 11 `[Fact(Skip=...)]` placeholders).
   - Verify `Core/src/lib.rs` `Core/.cargo/config.toml` static-CRT build in CI (ensure CWD is `Core/` or pass equivalent `RUSTFLAGS`).
4. **Live Windows 11 Hardware & Security Validation:**
   - UIA (`IUIAutomation` MTA + Chromium/Electron warm-up + `IsPassword`), WGC `CreateForMonitor` / DXGI DD fallback & borderless capture, `Direct2D`/`DirectComposition` overlay + `WDA_EXCLUDEFROMCAPTURE` return checks, WASAPI shared-mode/loopback/HFP audio + even-byte PCM16 resampling.
   - `SendInput` `dwExtraInfo` nonce filtering (`LLKHF_INJECTED` + `LLKHF_LOWER_IL_INJECTED`), `LowLevelHooksTimeout` recovery, PerMonitorV2 multi-monitor DPI coordinates, `SHAppBarMessage` secondary taskbars, clipboard privacy formats, `OpenInputDesktop` secure-desktop fail-closed behavior, `JobObjectShellExecutor` handle-list & `GetFinalPathNameByHandleW` enforcement.
   - Authenticode signing, `Program Files` ACL installation, and `uiAccess="true"` verification (`app.manifest.uiaccess` + `sign-windows.ps1`).
5. **macOS Full Regression Build:**
   - Restore `.build/frameworks/LiveKitWebRTC.framework` and run `Scripts/test-core.sh`, `build.sh`, and the full Swift `CoreTests` binary against the split `Core/CptCore.h`.
6. **Phase 2 Roadmap:**
   - Implement `cptdive_webrtc.dll` (LiveKit `libwebrtc` binding matching `windows/native/cpt_webrtc_stub/cpt_webrtc_ffi.h`) and evaluate LowIL/AppContainer/restricted-token sandboxing for `JobObjectShellExecutor`.

---

## 9. Final Verdict

### **`GO_FOR_WINDOWS_CI`** *(Re-confirmed post-§11 Wave 7 v0.6.5 Fusion Port; supersedes Wave 6c `CONDITIONAL_GO`)*

- **Why `GO_FOR_WINDOWS_CI`:** All 71 Wave-5 findings (including the previously truncated `30` `SEC-010..018`, `31` `WIN-001..018`, `32` `F1..F13`, and `33` `CS-001..003` / `DUP-001` / `PAR-*` / `33-SEC-*` sets) plus `CRITIC-13` / `REV-17` and `GITIGNORE` were adjudicated and remediated in §10; Wave 7 (§11) then ported Mac v0.6.5 capabilities, applied all 6 board-approved post-edit fixes (`V065-REV-001/002/003/005/006/007`), and closed Check 7 & Check 8 hygiene items. `verify-static.py` now reports **`20/20` PASS** (exit `0`, including Check 20 v0.6.5 invariants).
- **Why NOT `SHIPPED`:** `.NET 9` SDK / WinUI 3 compilation, xUnit execution (incl. `V065FusionTests.cs`), and Windows 11 hardware tests have **NOT** been run on this macOS host; end-to-end `AirCue.App` wiring for `OnLiveMouseRelease`/`FastBurstCycleDetector` (`V065-REV-004`) remains deferred; and the local `cptdive_core.dll` on disk is stale from `s2a` (see §11.4).
- **Historical Context:** §§1–8 preserve the Wave 6c audit snapshot and §10 preserves the supplemental remediation snapshot; see **§11** for current Wave 7 statuses, exact verification evidence, local DLL staleness caveat, and remaining requirements.

---

## 10. Supplemental Zero-Truncation Remediation & Quorum Closure

**Source Records (read in full, no truncation):** `/Users/yuyan/.gemini/antigravity/brain/97d5e2ae-4867-40c3-8fb4-e94f4a553270/scratch/supplemental_state/{s1a_draft_order.json, s1b_locked_order.json, s2_fixers.json, s3a_verifier.json}` plus direct read-only spot checks in `/Users/yuyan/工作/AirCue-windows` (branch `feat/windows-aircue`).
**Supplemental Execution Summary:** `S1a` draft → `S1b-board-co-chair` locked order (confirmed **71/71** Wave-5 findings across Reviewers `#29`–`#33` accounted for with 0 missing IDs) → `S2a` (`core-and-gitignore-fixer`, 3 files), `S2b` (`s2b-cs-core-fixes`, 31 files, `0` skipped), `S2c` (`win-platform-app-ci-fixer`, 32 modified/created + 1 deleted) → `S3a` (`verify-static.py` expanded from 8 to 19 checks).

### 10.1 Adjudicated Findings & Dispositions

#### A. Reviewer `#30` (`30-reviewer-security`) — `SEC-010..018` + `SEC-005` residual

*(Note: `SEC-001..009` were verified already fixed on disk in `s1b`.)*

| ID | Severity | Status | Disposition |
|---|---|---|---|
| `SEC-005` residual | MEDIUM | **FIXED (`s2a`)** | `s1b` verified `Core/src/lib.rs:2574-2579` already matches `aircue dev` as a substring via `contains_any`. `s2a` added 8.3 short-name patterns (`airc~1`, `aircue~1`, `appdat~1`, `creden~1.jso`, `instal~1.bin`) + unit tests (`sec_005_short_names_and_aircue_dev_paths`). |
| `SEC-010` | MEDIUM | **FIXED (`s2c`)** | Applied `WDA_EXCLUDEFROMCAPTURE` to `SettingsWindow` & `OnboardingWindow`; checked, logged, and surfaced return-value failures in Doctor check #2 across `VoiceCapsuleWindow`, `CommandPaletteWindow`, `QuickPanelWindow`, `FloatingNotesWindow`, `SettingsWindow`, `OnboardingWindow`, and `MainTrayController`. |
| `SEC-011` | MEDIUM | **FIXED (`s2b` + `s2c`)** | Core (`s2b`): `RunStore.cs`, `JsonlLogger.cs`, `VoiceOnsetTimeline.cs` switched to `SecretRedactor.Redact` / `SecretRedactor.RedactUrl`, plus `StandalonePathSecurity` (ancestor reparse walk, Windows handle reparse/hardlink check, `-journal` sidecar check, owner-only ACL/`UnixFileMode`) when `vault` is `null`. App (`s2c`): `FloatingNotesViewModel` switched to `SecretRedactor.Redact` and auto-redacts detected secrets in `SaveCurrentAsync` unless opted in. |
| `SEC-012` | MEDIUM | **FIXED (`s2b`)** | `StrictJson.TryGetDuplicateKey` fails closed (`true`) on `JsonException`; `ExtractBalancedObject` escapes raw control bytes `<0x20` as `\u00XX`; `PromptSanitizer.IsInvisibleOrBidiControl` aligned with Rust `is_evasion_char` and `FenceUntrusted` escapes closing tags; `TextRedaction`/`SecretRedactor` extended for PEM private keys, key/value secret keys, cookies, `;` query delimiters, URL `#fragment` secrets, and 8-round fixpoint decoding. |
| `SEC-013` | MEDIUM | **FIXED (`s2b`)** | `EndpointValidator.IsVolcesPlanUrl` parses `Uri` + host/path prefix; `IsDashScopeHost` restricted to exact DashScope/MaaS hosts; `ValidateSafePath` percent-decodes before traversal checks and rejects NUL; expanded `CredentialQueryFields`; `SetQueryParam` case-insensitive post-decode matching (`&`/`;`); added `IsLoopbackHost` and `allowPlaintextLan = false` opt-in rejecting plaintext `http`/`ws` on non-loopback RFC 1918 LAN IPs. |
| `SEC-014` | MEDIUM | **FIXED (`s2b`)** | `DestructiveGuard` / `ProgressGuard`: added UIA roles (`Edit`, `Document`; `List`, `ListItem`, `Tree`, `TreeItem`, `DataGrid`, `DataItem`, `Table`, `TabItem`), normalized `FORWARD_DELETE -> DELETE`, stripped evasion chars/negation disclaimers, unambiguous delete check before `SafeCancelUndoTerms`, removed 40-char cap, `OrdinalIgnoreCase` `AppId` comparisons, narrowed `BatchMarkers`, stripped `《》`/`（）`/backticks. |
| `SEC-015` | MEDIUM | **FIXED (`s2b`)** | `VisualCaretGate.VerifyAndMintLicense` requires `afterRoi` caret ON (`requireAppearanceInB: true`); gated `HasPositiveNumericKeypad` behind `!strictMode && !highRiskOpaque`; `R2DraftState` & `ConservativeR2SendPoint` fail closed on `null` `HeaderFingerprint`; `ComboBox` fails closed when `FocusedIsEditable == null`; DPI-scaled `IsSearchStripPoint`; aligned `HighRiskOpaqueAppSubstrings` with `WindowsPlatformPolicy` (geometry aligned under `PAR-004`). |
| `SEC-016` | MEDIUM | **FIXED (`s2a`)** | Removed `"document"` / `"controltype.document"` from `platform_windows::is_windows_text_input_role`; factored `normalize_label_variants` and routed `WINDOWS_EXTRA_IRREVERSIBLE_TERMS` through `normalize_label_variants` + `matches_irreversible_terms` (regression tests `sec_016_document_role_and_windows_extra_irreversible_evasion`). |
| `SEC-017` | LOW | **FIXED (`s2b`)** | `TurnLedgerEntry.BuildScopeKey` SHA-256 hashes `draftText`; `OpaqueTaskContext.UserInteractedViaHardwareHid` fails closed when HID callbacks missing/non-finite; `Matches` & `MarkPostDraftObserved` fail closed on `null` `HeaderFingerprint`; `TryGetValidOpaqueContext` checks `ReferenceEquals`; `TrimEntriesLocked` evicts expired/`Sent` entries before active `!Sent && BlocksSend` holds. |
| `SEC-018` | LOW/MEDIUM | **FIXED (`s2b`)** | Consolidated with `33-SEC-002` (see D below). |

#### B. Reviewer `#31` (`31-reviewer-win32-ui`) — `WIN-001..018`

| ID | Severity | Status | Disposition |
|---|---|---|---|
| `WIN-001` | CRITICAL | **FIXED (`s2c`)** | Renamed `AirCue.Platform.Windows.System` → `AirCue.Platform.Windows.OsSystem` across all 6 files in `windows/src/AirCue.Platform.Windows/System/` (`s1b` co-chair upgrade over `s1a` 5-site `global::System.` patching). |
| `WIN-002` | CRITICAL | **FIXED (`s2c`)** | Replaced invalid `DesktopAcrylicBackdrop { Kind = kind }` with `KindedDesktopAcrylicBackdrop : SystemBackdrop` wrapping `DesktopAcrylicController`. |
| `WIN-003` | CRITICAL | **FIXED (`s2c`)** | Created `windows/packaging/app.manifest.uiaccess` (`uiAccess="true"`, unpackaged signed Program Files builds only). MSIX PNG logos in `Assets/` remain documented placeholders until MSIX packaging is enabled. |
| `WIN-004` | HIGH | **FIXED (`s2c`)** | Deleted duplicate `AirCue.App/Views/Direct2DOverlayHost.cs`; wired `MainTrayController` to `AirCue.Platform.Windows.Overlay.Direct2DOverlayHost` (`void Start()`, OS guard, log sink); updated 3 XML doc `<see cref>` references. |
| `WIN-005` | HIGH | **FIXED (`s2c`)** | Added `WindowsAppWorkspace`, `WicImageCodecAndOcr`, `NullWebRTCPeer`, and `RunStorePersistenceAdapter` in `WindowsPlatformAdapters.cs`; wired complete `PlatformServicesBundle`, `RunStore` callbacks, and exit disposal in `App.xaml.cs`. |
| `WIN-006` | HIGH | **ALREADY FIXED (Wave 6a)** | Verified on disk by `s1b` (`JobObjectShellExecutor.cs`: `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`, `MaxJobMemoryBytes`, `TrackedJob` refcounting). |
| `WIN-007` | HIGH | **FIXED (`s2c`)** | `.github/workflows/windows.yml`: switched DLL step to `cargo rustc --lib --crate-type cdylib`, replaced `AIRCUE_NATIVE_CORE_DIR` with `AIRCUE_CORE_DLL`, added `AirCue.App -r win-x64` restore before `--no-restore`, added compile-only `uiAccess=true` check (not uploaded), added `ubuntu-latest` `test-core-linux` job staging `libcptdive_core.so`. |
| `WIN-008` | HIGH | **FIXED (`s2c`; doc nit deferred)** | Removed unused `Microsoft.Windows.CsWin32` (`0.3.106`) `PackageReference` from `AirCue.Platform.Windows.csproj`. **Deferred:** stale comment at `windows/Directory.Build.props:15` (outside `s2c`'s owned directories). |
| `WIN-009` | HIGH | **FIXED (`s2c`)** | `SendInputInjector.SnapshotClipboard` & `DpapiVault.CaptureClipboardSnapshot` check non-memory formats (`2,3,9,14,0x80..0x83,0x8E`) before `GetClipboardData` and abort (`return null`) instead of wiping them via `EmptyClipboard()`. |
| `WIN-010` | HIGH | **FIXED (`s2c`)** | `WasapiAudioCapture`: real `_speechActive` tracking (`SetSpeechActive`), deferred `cts`/`_queueAvailable` disposal on `Join` timeout, RCW release on failed casts, `Task.Run` offload in `GetMicPrivacyStatusAsync`. |
| `WIN-011` | MEDIUM | **FIXED (`s2c`)** | `Direct2DOverlayHost` & `AnnotationRenderer`: 96-DPI physical canvas with per-monitor DPI scaling, per-output DXGI `WaitForVBlank`, deferred wake-event/renderer disposal on `Join` timeout. |
| `WIN-012` | MEDIUM | **ALREADY FIXED (Wave 6a)** | Verified on disk by `s1b` (`SendInputInjector.cs`: null-snapshot abort, privacy format checks, `\r`/`\n` rejection, `"CMD"` omitted, partial write throw + `ReleaseAllHeldInputs()`). |
| `WIN-013` | MEDIUM | **FIXED (`s2c`)** | `UiaAccessibilityService`: `MaxRetiredWorkers = 4` fail-closed cap on wedged MTA workers; cached `ProcessId`/`NativeWindowHandle` (`GetAncestor` `GA_ROOT`) check before `TryInvoke`/`TryReadValue`. |
| `WIN-014` | MEDIUM | **FIXED (`s2c`)** | `WtsSessionMonitor`: explicit sequential `WtsInfoExW`/`WtsInfoExLevelW`/`WtsInfoExLevel1W` structs (replacing hardcoded offset 16), state cleared on failure/exit for clean retry; `DpapiVault` calls `_sessionMonitor.Start()` when owning monitor. |
| `WIN-015` | MEDIUM | **ALREADY FIXED (Wave 6a)** | Verified on disk by `s1b` (`DpapiVault.cs`: `CreateNamedPipeW(PipeRejectRemoteClients)`, `FileSystemAclExtensions.Create`, `MaxEncryptedBlobBytes = 64 KiB`). |
| `WIN-016` | MEDIUM | **ALREADY FIXED (Wave 6a)** | Verified on disk by `s1b` (`JobObjectShellExecutor.cs`: `TrackedJob` refcounting, `SecretRedactor.Redact`, known-location-only `FindExecutable`). |
| `WIN-017` | LOW | **FIXED (`s2c`)** | Unified push-to-talk default hotkey on `VoiceTriggerHotkey` (`VK_RMENU` / Right Alt / `["RALT"]`) across `LowLevelHookThread`, `AirCueAppHost`, and `SettingsViewModel`. |
| `WIN-018` | LOW | **FIXED (`s2c`; `.resw` deferred)** | Posted `WM_NULL` after `TrackPopupMenuEx` (KB135788); aligned `VoiceCapsuleWindow.xaml` (`"6-bar Waveform"`, `WaveBar0..WaveBar5`) and `VoiceCapsuleViewModel.WaveformBarCount = 6`. **Deferred:** optional pruning/binding of unused `.resw` keys in `Strings/`. |

#### C. Reviewer `#32` (`32-reviewer-protocol-probe`) — `F1..F13`

| ID | Severity | Status | Disposition |
|---|---|---|---|
| `F1` | HIGH | **FIXED (`s2b`)** | Consolidated with `DUP-001`: single canonical `AirCue.Core.Protocols.CoordinateSpaceCacheEntry` (`ProbeVersion = 1`, future-timestamp `IsExpired` rejection, unified `/v1`-stripping lowercase key); deleted duplicate in `PreferenceStore.cs` and delegated `BuildCoordinateProbeKey`; updated `CoordinateSpaceProbeTests.cs` & `LiveAndRoutingTests.cs:139`. |
| `F2` | HIGH | **FIXED (`s2b`)** | Caught `ProbeHttpException` (all statuses), `JsonException`, and `OutputTruncatedException` in `CallArmAsync`/`RunDeduplicatedProbeAsync`/`ScheduleProbeAfterSave`. |
| `F3` | HIGH | **FIXED (`s2b`)** | Deferred receive/loop CTS cancellation until after `socket.CloseAsync(NormalClosure)` in `DuplexOmniWSPeer` (`_senderCts`) and `StreamingAsrClient` (`_stopSending`). |
| `F4` | MEDIUM | **FIXED (`s2b`)** | `CoordinateSpaceProbe.DecideStage2` requires both `meanNormErrorPx` and `meanPixelErrorPx` to be finite. |
| `F5` | MEDIUM | **FIXED (`s2b`)** | `DuplexOmniWSPeer.SetMicEnabledAsync(false)` sets `_explicitDisconnect = true` under `_closeOnMute` even if `!_connected` and cancels active `_reconnectCts` backoff loop. |
| `F6` | MEDIUM | **FIXED (`s2b`)** | Replaced unbounded `StreamReader.ReadLineAsync` in `ModelClient.SendAndReadStreamAsync` with `BoundedUtf8LineReader` enforcing `ReplyStream.MaxPayloadBytes` (384,000 B). |
| `F7` | MEDIUM | **FIXED (`s2b`)** | Added `ModelClient.SanitizeDslPayload` to sanitize JSON arrays element-by-element and avoid collapsing multi-object payloads in `ParseDslPayload`. |
| `F8` | MEDIUM | **FIXED (`s2b`)** | Replaced all 11 `[Fact(Skip=...)]` stubs across `AirCue.Core.Tests` with active unit tests (`TST-001`); 0 skipped tests remain. |
| `F9` | LOW | **FIXED (`s2b`)** | Retained max `Retry-After` on 429 with 401/403 precedence; fixed `"Four desktop cards"` comment. |
| `F10` | MEDIUM | **FIXED (`s2b`)** | `ModelProfiles.LoadFromJson` catches `JsonException` safely (matching XML doc). |
| `F11` | LOW | **FIXED (`s2b`)** | Added `ValueKind == JsonValueKind.Object` guards in `ModelClient`, `DuplexOmniWSPeer`, and `StreamingAsrClient`; validated `UnpackArkFrame` `offset >= 4 && offset <= frame.Length`. |
| `F12` | LOW | **FIXED (`s2b`)** | `ModelClient` scales `points` arrays and `radius` (against `min(W,H)`) in `ImagePixels` mode. |
| `F13` | LOW | **FIXED (`s2b`)** | Guarded `_sendSignal.Release()` via `TryReleaseSendSignal` in `DuplexOmniWSPeer`; recreated `_audioQueue` on `ConnectAsync` and locked capture in `TryEnqueueAudio`/`FlushEosAsync` in `StreamingAsrClient`. |

#### D. Reviewer `#33` (`33-reviewer-parity-session`) — `CS-001..003`, `DUP-001`, `PAR-001..005`, `33-SEC-001..002`, `BUG-001`, `REL-001`, `TST-001`, `API-001`

| ID | Severity | Status | Disposition |
|---|---|---|---|
| `CS-001` | CRITICAL | **FIXED (`s2b`)** | `LiveTurnRouter.cs`: qualified 6 callback properties & `sendFollowUp` as `System.Action?`/`System.Action`. |
| `CS-002` | CRITICAL | **FIXED (`s2b`)** | `SkydiveRealtimeSession.cs`: qualified 6 callback properties as `System.Action?`. |
| `CS-003` | CRITICAL | **FIXED (`s2b`)** | `SpeechCommands.cs`: added `using AirCue.Core.Interfaces;` for `SystemNanoClock`. |
| `DUP-001` | HIGH | **FIXED (`s2b`)** | Consolidated all 3 duplicate families: `DestructiveGuard` (`DirectCommands.cs:824-1025` deleted; `SpeechSteering.cs` imports `AirCue.Core.Engine`), `LiveDispatchGate` (duplicate deleted from `AirCueSession.cs`; `Live.LiveDispatchGate.IsOpen` promoted to `public`; `Current` set/restored in `finally`), and `CoordinateSpaceCacheEntry` (see `F1`). |
| `PAR-001` | HIGH | **FIXED (`s2b`)** | Added `bool resetCrossTurnGuards = false` to `AirCueSession.StopImmediateAsync`; guards reset only on `DisposeAsync` and screen-lock/secure-desktop purge. |
| `PAR-002` | HIGH | **FIXED (`s2b`)** | Passed `_textInputLicense?.EditorBand ?? _r2DraftState?.EditorBand` to `ActionFeedback.CollectAsync`; ran `TryObservePostDraftFrame` after planning clearing `_r2DraftState` on mismatch; wired `VerifyAndMintLicense`, `SaveOpaqueContext`, `TryGetValidOpaqueContext`, and `HasBlockingDraft` into R2 path. |
| `33-SEC-001` | HIGH | **FIXED (`s2b`)** | `VoiceOnsetTimeline.BuildWindow` snapshots metadata and clones `ReferenceLuma`/`JpegData` inside `lock (_lock)` with `_generation` re-check and `ZeroMemory` on mismatch/excluded buffers. |
| `33-SEC-002` | MEDIUM | **FIXED (`s2b`)** | Consolidated with `SEC-018`: `VoiceOnsetTimeline.CheckPrivacyGate` returns `(true, true)` when `_isSecureInput()` is true; zeroes old `LastLuma`; sanitizes `pending.Utterance`; strips evasion chars and expands `SensitiveTitleSubstrings`. |
| `PAR-003` | MEDIUM | **FIXED (`s2b`)** | `ProgressGuard.EvaluateModelStage` preserves `_phaseBoundaryPending` when returning `"stay"` solely due to `_phaseBoundaryLocked`. |
| `PAR-004` | MEDIUM | **FIXED (`s2b`)** | Aligned `VisualCaretGate.IsPlausibleR2SendClick` geometry with macOS `Sources/Session.swift:750-754` (reject `editorBand.Contains`, allow `+140x`/`+120y`/`-24y`). |
| `PAR-005` | MEDIUM | **FIXED (`s2b`)** | `ActionBatch.NextVerified` & `IsDangerousInBatch` resolve smallest containing item role/label for coordinate-only clicks; `AirCueSession.cs` passes `freshWin.ExecutablePath` to `_platformPolicy.IsTerminalApp`. |
| `BUG-001` | MEDIUM | **FIXED (`s2b`)** | `ShortcutRouting.Parse` protects `"加号"` with a sentinel before replacing `"加"` with `"+"`. |
| `REL-001` | MEDIUM | **FIXED (`s2b`)** | `LiveTurnRouter.ArmWatchdog` captures `CancellationToken` before `Task.Run` and catches `ObjectDisposedException`; `SkydiveRealtimeCoordinator.SendTransportEvent` queues via bounded single-reader `Channel` instead of `.GetAwaiter().GetResult()`. |
| `TST-001` | MEDIUM | **FIXED (`s2b`)** | All 11 stale `[Fact(Skip=...)]` stubs replaced with active unit tests covering all required Core contracts (`F8`). |
| `API-001` | LOW | **FIXED (`s2b` + `s2c`)** | Added `RunStoreMemoryAdapter` (`ILongTermMemoryPersistence`/`IDualBrainPersistence`) in `RunStore.cs` (`s2b`), wired via `RunStorePersistenceAdapter` in `App.xaml.cs` (`s2c`). |

#### E. Cross-Cutting Build / Compat / Core Items Closed in Supplemental Pass & Deferred List

- **Fixed (`s2a`):** `[GITIGNORE]` added `Core/target/` at `.gitignore:13`; `[CRITIC-13 / REV-17]` restored `Core/Cargo.toml:10` to `crate-type = ["staticlib", "rlib"]` (0 diff vs `main`), removed stale `libcptdive_core.dylib`, switched DLL build to `cargo rustc --lib --crate-type cdylib` (Option A); `[FFI-WIN-003 residual]` replaced both `close_target == "app"` guards in `platform_windows::review_windows` with `is_protected_close_target` (blocking app/window/tab close on non-`explorer.exe` critical OS hosts; regression test `ffi_win_003_close_blocks_critical_os_windows_and_tabs_except_explorer`).
- **Already Fixed on Disk (Wave 6a, re-verified in `s1b`):** `FFI-WIN-001`/`SEC-004`, `FFI-WIN-002`, `FFI-CS-001`, `FFI-DLL-001`, `FFI-HDR-001`, `SEC-001..009` (except `SEC-005` 8.3 short-names fixed above).
- **Deferred / Rejected / Policy Hold:**
  - *Phase 2:* `FFI-WRTC-001` (`cpt_webrtc_ffi.h` doc/interop nits) & concrete `cptdive_webrtc.dll` (Phase 1 ships `DuplexOmniWSPeer` + `NullWebRTCPeer`); LowIL/AppContainer sandboxing for `JobObjectShellExecutor`; optional `cpt_abi_version()` export.
  - *Windows CI / Packaging / Hardware:* `.NET 9` / WinUI 3 compile & xUnit execution, `packages.lock.json` lockfiles, MSIX PNG logos (`Assets/README.md`), `uiAccess="true"` Authenticode signing, WGC/HDR/UIA/WASAPI/Direct2D/`LowLevelHooksTimeout` runtime validation.
  - *Hygiene / Doc Nits:* `windows/Directory.Build.props:15` stale `Microsoft.Windows.CsWin32` comment; unused `.resw` keys in `Strings/` (`WIN-018`); `verify-static.py` Check 7 exclusion keyword on `StrictJsonAndSharedKvTests.cs:301` synthetic PEM fixture & Check 8 allowlist for `.gitignore`.
  - *Owner Policy Decision (untouched):* Windows `Action::Shell` `shell_allowed` default `Allow` behavior when `!strict && !is_dangerous_windows_command` (`Core/src/lib.rs`, formerly line 3748).
  - *Intentionally Unchanged (macOS-only):* `Core/src/lib.rs:379` (`DELETE -> BACKSPACE`), `Core/src/lib.rs:1458` (macOS `shell_allowed`), `Core/CptCore.h`, `Core/cpt_hid_mac.h`, `Core/cpt_core_ffi.h`.

### 10.2 Quorum Closure Notes (Wave-2 Critics `#11`–`#13` & Wave-3 Reviewer `#17`)

These are **static closure mappings** reconciled directly against disk by `s1b`, `s2a`–`s2c`, and `s3a` (original critic agents were not re-invoked; no synthetic re-ballots are fabricated):

- **`11-critic-windows-os` (Wave 2: `BLOCK_UNTIL_FIXED`):** All static code objections (`WIN-001..005`, `WIN-008..011`, `WIN-013`, `WIN-014`, `WIN-017`, `WIN-018`) are now **CLOSED on disk** (plus Wave 6a `WIN-006`, `WIN-012`, `WIN-015`, `WIN-016`). **Remaining runtime-only:** Windows 11 hardware validation of WGC borderless vs yellow border, HDR tone-mapping, UIPI, `LowLevelHooksTimeout`, and `uiAccess="true"` Authenticode signing.
- **`12-critic-parity-v064` (Wave 2: `BLOCK_UNTIL_FIXED`):** All static parity/compile/test-stub objections (`CS-001..003`, `DUP-001`/`F1`, `F2..F13`, `PAR-001..005`, `33-SEC-001..002`, `SEC-012`, `SEC-014`, `SEC-015`, `BUG-001`, `REL-001`, `TST-001`, `API-001`) are now **CLOSED on disk**. **Remaining runtime-only:** executing the active `AirCue.Core.Tests` suite under `.NET 9`.
- **`13-critic-perf-build` (Wave 2: `BLOCK_UNTIL_FIXED`):** `Core/Cargo.toml:10` `cdylib` removal, `Core/target/` `.gitignore` entry, `.github/workflows/windows.yml` (`cargo rustc --lib --crate-type cdylib`, `AIRCUE_CORE_DLL`, `-r win-x64` restore, `test-core-linux`), `WIN-004` 120 Hz overlay removal, `WIN-008` `CsWin32` removal, and `WIN-003` `app.manifest.uiaccess` are **CLOSED on disk**. **Remaining CI/optional:** committed `packages.lock.json` after first restore, `windows.yml:59` CWD watch item for `Core/.cargo/config.toml` discovery (see §10.4), and optional deferred `cpt_abi_version()` export.
- **`17-core-reviewer-compat` (Wave 3: `BLOCK_UNTIL_FIXED`):** **6/6 CLOSED on disk** — P0 `Core/Cargo.toml:10` blocker resolved via Option A (`crate-type = ["staticlib", "rlib"]`; stale `libcptdive_core.dylib` removed; macOS scripts untouched), alongside the 5 previously verified items (`tests::ctx()`, `Core/cpt_core_ffi.h`, exact macOS error `reason`, duplicate-key & `close_target`+`target` checks, O(N) `tokenizer.rs` & fail-closed `Platform::from_id`). **Remaining:** run macOS `Scripts/test-core.sh`, `build.sh`, and `otool -L` once `.build/frameworks/LiveKitWebRTC.framework` is available.

### 10.3 Updated Verification Evidence

- **`python3 -u /Users/yuyan/工作/AirCue-windows/windows/scripts/verify-static.py` (`s3a_verifier`):** exit code **`1`**, **`17/19` checks passed**:
  - **PASS (1–6):** (1) XML/XAML/manifest `16/16`; (2) workflow YAML `1/1`; (3) `.sln` `4/4`; (4) `x:Class` ↔ partial class `9/9`; (5) C# balance & Core isolation `122/122` (`67` in `AirCue.Core`); (6) P/Invoke ↔ `cpt_core_ffi.h` ↔ PE DLL `9=9=9` (`PE machine=0x8664`).
  - **FAIL (7 — non-blocker false positive):** Secret scan (`159` text files, `13` intentional fixtures excluded) flagged `windows/tests/AirCue.Core.Tests/StrictJsonAndSharedKvTests.cs:301` (`'-----BEGIN P...'`), confirmed on disk to be a truncated synthetic PEM test fixture (`MIIEvAIBADANBg`) testing `SecretRedactor.Redact`, lacking an exclusion keyword on line 301.
  - **FAIL (8 — non-blocker allowlist mismatch):** Branch & path isolation (`feat/windows-aircue`, toplevel `AirCue-windows`, `159` touched paths) flagged `.gitignore` because it sits outside `allowed_prefixes` (contains only `+1` line adding `Core/target/`).
  - **PASS (9–19, all 11 new blocker checks):** `[9 WIN-001]` no `AirCue.Platform.Windows.System` shadowing (`122` files); `[10 WIN-002]` no invalid `DesktopAcrylicBackdrop { Kind }` (`122` files); `[11 WIN-003]` `.csproj` manifest paths exist (`2/2`); `[12 WIN-004]` single `Direct2DOverlayHost` (`Overlay/Direct2DOverlayHost.cs:19`); `[13 WIN-005]` `App.xaml.cs` wires `12/12` `PlatformServicesBundle` args; `[14 WIN-007]` `AIRCUE_CORE_DLL` matches `TestFakes.cs:32`; `[15 WIN-008]` `0` refs to `Microsoft.Windows.CsWin32`; `[16 F1/DUP-001]` `CoordinateSpaceCacheEntry=1`, `DestructiveGuard=1`; `[17 CS-001/CS-002]` `0` ambiguous unqualified `Action?` (`122` files, `92` importing both); `[18 CS-003]` `SpeechCommands.cs` imports `AirCue.Core.Interfaces`; `[19 GIT]` `Core/target/` ignored (`.gitignore:13`). Synthetic negative/positive harness for checks 9–18 also passed.
- **Rust unit tests (`s2a`, `cargo test --locked --offline --manifest-path /Users/yuyan/工作/AirCue-windows/Core/Cargo.toml`):** exit `0` — **`28 passed; 0 failed; 0 ignored; 0 filtered out; doc-tests: 0 passed, 0 failed (0.05s)`** (up from 25 in Wave 6a).
- **macOS Rust release build (`s2a`, `cargo build --release --locked --offline --manifest-path .../Core/Cargo.toml`):** exit `0`; re-confirmed on disk: `libcptdive_core.a` (`23,645,488` B) and `libcptdive_core.rlib` (`5,284,744` B); stale `libcptdive_core.dylib` absent.
- **Windows DLL cross-compile (`s2a`, Option A):** `cargo xwin build` (without `--crate-type cdylib`) emitted no DLL; `cargo xwin rustc --release --target x86_64-pc-windows-msvc --locked --offline --xwin-cache-dir /Users/yuyan/工作/知识库/dynakb-rs/.tools/xwin --lib --crate-type cdylib` from CWD `Core/` exited `0` (only benign `LNK4099` warnings). Re-confirmed on disk:
  - `Core/target/x86_64-pc-windows-msvc/release/cptdive_core.dll`: **`1,325,056` bytes** (down from `1,326,592` B in Wave 6a)
  - SHA-256: **`69ae6ed5fb0e12620f4f2f1014a3fb3f8220149a66909a089e27cec423030d40`**
  - PE imports (`s2a`): `['bcryptprimitives.dll', 'KERNEL32.dll', 'ntdll.dll', 'api-ms-win-core-synch-l1-2-0.dll']` (no `VCRUNTIME140.dll`; `'VCRUNTIME'` string absent).
  - PE exports (`s2a` + `s3a` Check 6): **9 unchanged** (`cpt_delta`, `cpt_free`, `cpt_map`, `cpt_parse_dsl`, `cpt_parse_dsl_platform`, `cpt_review`, `cpt_review_platform`, `cpt_validate`, `cpt_validate_platform`).
- **`.gitignore` check (re-confirmed on disk):** `git -C /Users/yuyan/工作/AirCue-windows check-ignore -v Core/target/` exited `0` → `.gitignore:13:Core/target/	Core/target/`.
- **macOS isolation (re-confirmed on disk):** `git diff --name-only main -- Sources/ Tests/ Resources/ build.sh Scripts/` returned empty (`0` files modified). `git diff --stat main`: `4 files changed, 2659 insertions(+), 341 deletions(-)` (`.gitignore` `+1`, `Core/CptCore.h`, `Core/src/lib.rs`, `Core/src/tokenizer.rs`; `Core/Cargo.toml` has `0` diff vs `main`).
- **C# static checks (`s2b` & `s2c`):** comment/string-aware delimiter checks passed on all `74` `.cs` files in `AirCue.Core` + `AirCue.Core.Tests` (`0` duplicate types, `0` bare `Action` ambiguities, `0` skipped tests) and all `28` modified/created `.cs` files in `AirCue.Platform.Windows` / `AirCue.App`; `13` XML/XAML/manifest files well-formed; `.github/workflows/windows.yml` YAML valid.

### 10.4 Verdict & First-CI Watch Items

- **Updated Verdict: `GO_FOR_WINDOWS_CI`** — `s3a_verifier` reports **0 open compile/CI blockers** (Checks 1–6 and 9–19 all PASS; Checks 7 & 8 are non-blocker static-scanner hygiene FAILs, and `.github/workflows/windows.yml` does not invoke `verify-static.py`).
- **Explicit macOS-Host Limitation:** **`.NET 9` / WinUI 3 compilation, xUnit test execution, and Windows 11 hardware tests have NOT been run on this macOS host.**
- **Non-Blocking Watch Items for First `windows-latest` CI Run:**
  1. `.github/workflows/windows.yml:59` invokes `cargo rustc --manifest-path Core/Cargo.toml` from repo root instead of `working-directory: Core`; confirm on `windows-latest` whether Cargo picks up `Core/.cargo/config.toml` (`+crt-static`) and add `working-directory: Core` if `VCRUNTIME140.dll` appears in CI PE imports.
  2. Generate and commit `packages.lock.json` lockfiles after the first successful Windows `dotnet restore`.
  3. Clean up `verify-static.py` Check 7 (add exclusion marker on `StrictJsonAndSharedKvTests.cs:301` synthetic PEM fixture), Check 8 (allowlist `.gitignore`), and stale `Microsoft.Windows.CsWin32` comment at `windows/Directory.Build.props:15`.
  4. Resolve owner sign-off on Windows `Action::Shell` `shell_allowed` default `Allow` policy.
  5. Run macOS `Scripts/test-core.sh`, `build.sh`, and `otool -L` once `.build/frameworks/LiveKitWebRTC.framework` is restored.

---

## 11. Mac v0.6.5 Fusion Port (14-Agent Wave 7)

**Source Records (read in full, zero truncation):** `/Users/yuyan/.gemini/antigravity/brain/97d5e2ae-4867-40c3-8fb4-e94f4a553270/scratch/v065_fusion_state/{7b_locked_order.json, 7c_builders.json, 7d_review.json, 7d_board.json, 7e_verify.json}` (plus metadata/specs cross-checked from `7a_scouts.json`, `7b_rfc_proposal.json`, `7b_rfc_critique.json`, and read-only checks inside `/Users/yuyan/工作/AirCue-windows` on branch `feat/windows-aircue`).
**Read-Only Reference Inputs:** `/Users/yuyan/工作/AirCue-v064` and `/Users/yuyan/.gemini/antigravity/brain/6898799c-c34a-4604-93e4-8931a6d327dd/aircue_v065_4model_fusion_plan.md` (**strictly read-only**; zero writes to `/Users/yuyan/工作/AirCue-v064`, `/Users/yuyan/工作/AirCue`, or `/Users/yuyan/工作/CptDive`).
**RFC Path:** `docs/windows-research/02-v065-fusion-rfc.md` (`46,396` bytes).

### 11.1 Wave-7 Roster (`#48`–`#61`, **61 Distinct Agent Runs Total**)

Cumulative count: **`#01`–`#40`** (original 40-agent swarm, §1) + **`#41`–`#47`** (7 supplemental remediation agents, §10: `s1a_draft_order`, `s1b_locked_order`, `s2a` `core-and-gitignore-fixer`, `s2b` `s2b-cs-core-fixes`, `s2c` `win-platform-app-ci-fixer`, `s3a` `2c6a02a1-6203-4b45-828b-728766bfc03a`, `s3b` `s3b_final_audit`) + **`#48`–`#61`** (14 Wave-7 agents below) = **61 distinct agent runs total**.

| # | Wave-7 ID / State File | Internal `agent_id` | Stage | Scope / Ownership | Recorded Outcome |
|---|---|---|---|---|---|
| 48 | `01-v065-scout-core-tracker` (`7a_scouts.json`) | `v065-track1-core-tracker-audit` | Wave 7A | Read-only scout: Track 1 (`Core/`, `VisualTargetTracker`) | Completed |
| 49 | `02-v065-scout-security` (`7a_scouts.json`) | `track2-security-audit` | Wave 7A | Read-only scout: Track 2 (security & printable-key gates) | Completed |
| 50 | `03-v065-scout-voice-cooldown` (`7a_scouts.json`) | `aircue-v064-tracks3-4-read-only-audit` | Wave 7A | Read-only scout: Tracks 3–4 (voice release, cooldown, burst cycle) | Completed |
| 51 | `04-v065-rfc-proposer` (`7b_rfc_proposal.json`) | `04-v065-rfc-proposer` | Wave 7B | Read-only v0.6.5 → Windows 11 RFC & Core change order | Submitted (`14` edge cases, `10` key specs, 4-builder disjoint table) |
| 52 | `05-v065-rfc-critic` (`7b_rfc_critique.json`) | *(key: `7b_rfc_critique.json`)* | Wave 7B | Read-only adversarial RFC critic | `BLOCK_UNTIL_FIXED` (`10` objections, `6` required changes, `9` confirmed safe) |
| 53 | `06-v065-rfc-chair` (`7b_locked_order.json`) | *(key: `7b_locked_order.json`)* | Wave 7B | Locked execution order chair (`02-v065-fusion-rfc.md`) | `approved: true` (pinned C# signatures, fixed `SHIFT+Q/W` & `windows.yml` paths, `5` deferred items) |
| 54 | `07-v065-builder-core-rust` (`7c_builders.json`) | `e19c68d4-3686-44c0-9427-eb55d3507818` | Wave 7C | Owner: `Core/src/lib.rs`, `Core/src/tokenizer.rs` *(left `windows.yml` to `#57`)* | Added `Action::Follow`, `Key.hold_ms`, DOM aliases, review arms, 5 tests (`33` total); `cargo test` 33/33 |
| 55 | `08-v065-builder-cs-tracker-domain` (`7c_builders.json`) | `cs_tracker_domain` | Wave 7C | Owner: `Domain/{Actions,JsonEnumConverters,Observation}.cs`, `Interfaces/{IScreenCapture,IAccessibilityTree,IInputInjector}.cs`, `Engine/VisualTargetTracker.cs` [NEW] | Added `Follow`/`Hold`/`HoldMs`, key classifiers, `CheckMismatch` exemptions, DIMs, full `VisualTargetTracker.cs` (3,870 lines) |
| 56 | `09-v065-builder-cs-engine-live` (`7c_builders.json`) | `cs_engine_live` | Wave 7C | Owner: `Engine/{AirCueSession,ActionBatch,ProgressGuard,VisualCaretGate}.cs`, `Protocols/{SharedVisionKVSession,ModelClient}.cs`, `Live/{SpeechCommands,SpeechSteering,LiveDispatchGate,LiveTurnRouter,LiveDelegation,SkydiveRealtimeSession}.cs` | Wired `VoiceReleaseEpoch`, triple printable-key gate, ~14Hz/20Hz/80ms loops, `ProgressGuard`, `FastBurstCycleDetector`, 3-layer streaming release, 140ms timer, 1.5s negation |
| 57 | `10-v065-builder-win-tests-hygiene` (`7c_builders.json`) | `win_platform_tests_hygiene` | Wave 7C | Owner: `Platform.Windows/{WgcScreenCapture,UiaAccessibilityService,SendInputInjector,WindowsPlatformPolicy}.cs`, `TestFakes.cs`, `StrictJsonAndSharedKvTests.cs`, `V065FusionTests.cs` [NEW], `.github/workflows/windows.yml`, `windows/Directory.Build.props` | Exact-size WGC probe, UIA COM slot 9, owned SendInput + `<=12ms` slicing, Follow policy, `V065FusionTests.cs`, Check 7 PEM split, `windows.yml` CWD, stale `CsWin32` comment deleted |
| 58 | `11-v065-reviewer` (`7d_review.json`) | *(key: `7d_review.json`)* | Wave 7D | Read-only post-edit reviewer | `CHANGES_REQUESTED` (`9` findings: `1` HIGH, `3` MEDIUM, `5` LOW) |
| 59 | `12-v065-board` (`7d_board.json`) | *(key: `7d_board.json`)* | Wave 7D | Read-only co-chair adjudication board | Approved `6` surgical fixes (`REV-001/002/003/005/006/007`); deferred `3` (`REV-004/008/009`) |
| 60 | `13-v065-apply-verify` (`7e_verify.json`) | `v065-7e-apply-verify` | Wave 7E | Owner: `V065FusionTests.cs`, `AirCueSession.cs`, `Core/src/lib.rs`, `LiveTurnRouter.cs`, `SendInputInjector.cs`, `windows/scripts/verify-static.py` | Applied all `6` approved fixes; added Check 20 & narrow Check 8 allowlist; `verify-static.py` **20/20 PASS** |
| 61 | `14-v065-final-auditor` *(this entry)* | `14-v065-final-auditor` | Wave 7F | Owner: `docs/windows-research/05-40agent-swarm-audit-log.md` | Appended §11; re-ran `verify-static.py` (`20/20`), header checks, isolation check; **caught stale local `cptdive_core.dll`** (§11.4) |

*(Note: `AirCueAppHost.cs`, `App.xaml.cs`, and `LowLevelHookThread.cs` were listed in `7b_locked_order.json` for `cs_tracker_domain` as seam documentation / preservation checks and required no edits in `7c_builders.json`. `ModelClient.cs` was added in `cs_engine_live` for `follow(hold:true)` prompt/schema guidance.)*

### 11.2 Exact Mac v0.6.5 Capabilities Borrowed (General-Purpose, Zero Idle Overhead)

All ported capabilities are 100% general-purpose (zero game-specific or benchmark-specific constants, prompts, or keywords) and preserve all **9 frozen C ABI exports** (`Core/Cargo.toml` and `Core/Cargo.lock` unchanged; zero new Rust dependencies).

1. **`Action::Follow` (`Core/src/lib.rs`, `Actions.cs`, `JsonEnumConverters.cs`, `ActionBatch.cs`, `ModelClient.cs`, `LiveDelegation.cs`, `WindowsPlatformPolicy.cs`):**
   - Schema: `Action::Follow { x: u16, y: u16, hold: bool = true, w: Option<u16>, h: Option<u16>, duration_ms: Option<u32>, label: Option<String> }` (wire `"follow"`, `HasEffect = true`). Bounds: `x/y 0..=1000`, `w/h 8..=1000`, `duration_ms 200..=30000`, `label` is `""` or `clean(s, 96)` non-whitespace and `!secret(s)`.
   - `CompatibleCall` aliases: `follow_hold` (`hold=true`), `follow_hover` (`hold=false`), `track_target` (default `hold=true`); single-point fallback (`point`/`coordinate`/`coordinates`/`position`/`location`/`from`/`to`, rejecting `>1` or `x`/`y` conflict); preserves numeric `0` for `w`/`h` on `annotate`+`follow` and `duration_ms` on `drag`+`stroke`+`follow`. Post-`V065-REV-005`, rejects conflicting `follow_hold`+`hold:false` / `follow_hover`+`hold:true` and whitespace-only `follow.label`.
   - Safety & review parity (`review_macos` + `review_windows` + `WindowsPlatformPolicy.ClassifyAction`): `secure` → Block/High, `vault`/`secure_desktop` → Block/High, `settings` → Confirm/High (ALL for both `hold==true` and `hold==false`); `hold==true` + non-text role + irreversible label matched against **both** `c._label` and `Action::Follow.label` → Confirm/High (`hold==false` skips label arm only); `strict` → Confirm/Medium; default → Allow/Medium (NOT `read_only`; terminals do not escalate `Follow`). Banned from `ActionBatch.BannedBatchKinds` and `LiveDelegation` / `SkydiveRealtimeCoordinator` direct mode. Runtime enforces `!IsSecureDesktop`, `FocusProtection != protected`, `!LimitedSharing`, `!ax.Secure`, `!IsPassword`, and target-alive/foreground for **both** `hold==true` and `hold==false`.
2. **`Action::Key.hold_ms` & Key Normalization (`Core/src/lib.rs`, `Core/src/tokenizer.rs`, `IInputInjector.cs`, `SendInputInjector.cs`):**
   - `hold_ms: Option<u32>` (`serde(default, skip_serializing_if = "Option::is_none")`), validated in `25..=2500` **before** `normalize_keys_for_platform`; `CompatibleCall` preserves `hold_ms: 0` so it fails validation (rejects cross-kind `hold`/`hold_ms`). `tokenizer.rs` `parse_key_combo` emits `hold_ms: None`. `Drag` retains `duration_ms <= 5000`.
   - Shared `normalize_keys` / `normalize_windows_keys`: exact `" "` → `"SPACE"` **before** `.trim().to_ascii_uppercase()`; DOM aliases (`SPACEBAR`, `ARROWUP`/`ARROW_UP`..`ARROWRIGHT`/`ARROW_RIGHT`, `KEY[A-Z]`, `DIGIT[0-9]`, `NUMPAD[0-9]`); single-key whitelist `A-Z`, `0-9`, `[]-=,./;'` + backtick + `SPACE` (excluding `"\\"`); allows `SHIFT+A-Z` (incl. `SHIFT+Q`/`SHIFT+W`) and `SHIFT+0-9`, disallows `SHIFT+punctuation`; preserves all macOS (`CMD+Q/W`, `CMD+SHIFT+Q/W`, `CMD+ALT+ESC`, `CMD+CTRL+Q`, `ALT+ESC`) and Windows (`is_blocked_windows_hotkey` + `WIN`/`CMD`/`SUPER`/`META`) bans.
   - `IInputInjector` preserves existing 3-arg `SendKeyChordAsync` (18ms default, sliced `<=12ms` when `preDispatchCheck != null`) and adds 4-arg DIM overload with `int holdMs` (`25..=2500`, `<=12ms` chunks re-checking `preDispatchCheck` + `LiveDispatchGate.CheckDrag` + `ct`). `validated_for_platform` errors retain prefix `"动作参数不符合本机限制"` with field/range/chord guidance.
3. **`VisualTargetTracker.cs` & Exact-Size Probe (`windows/src/AirCue.Core/Engine/VisualTargetTracker.cs`, `WgcScreenCapture.cs`, `IScreenCapture.cs`):**
   - Pure safe managed C# 13 / .NET 9 (3,870 lines): `TrackerFrame` (`MinDimension=16`, supports both `BGRA8` and `RGBA8`), `TargetFrameBuffer` (`MaxFrames=60`, `MaxBytes=64 MiB`, `MaxAgeSeconds=4.0`, `Disarm()` calls `Clear()` + `TrimExcess()` → **0 FPS / 0 bytes retained when idle**; armed strictly during planning with active goal/held button, immediately disarmed on vault/password/secure-desktop/limited-sharing/idle/stop/dispose).
   - `AdaptiveVisualTracker`: `maxFeatures=128`, box `16..260 × 16..220`, collar `min(6, max(2, dim*0.06))*0.45`, gradients `28/12`, bg weight `0.15`, half-res `48`, occlusion pre-align `±10px`, **`ComputeOcclusionHalfSearchPx` `0.78` / `[24, 112]`** (verified v0.6.4 code delta vs plan prose `0.70` / `96`), **`ComputeBootstrapRadiusPx` `2.5` / min `140`** (code delta vs plan prose `128`), immutable `ReferenceFrame`, max 1 bounded recalibration, Layer B median-9 AND-veto, velocity `0.12s` / `2400 pt/s` / `85ms` lead, rigid carrier expand `>=6px`, `CatchUpWithCarrierAnchor`.
   - Exact **16** `VisualFollowStopReason` members (verified on disk): `Lost`, `Ambiguous`, `Stall`, `OutOfBounds`, `Timeout`, `ExternalStop`, `SpeechStop`, `SpeechRelease`, `EscapeKey`, `GateCancelled`, `Superseded`, `GeometryChanged`, `DispatchError`, `InsufficientTexture`, `StaleReference`, `Closed`.
   - `VisualFollowSession`: `250 / 15000 / 30000 ms`, `0.350s` stall, `(0.350, 4.0]s` bootstrap gap, `80ms` detached watchdog; `VisualFollowController`: atomic `Guid startingOwner` reservation + owner-fenced rollback `ReleaseHeldMouseButtonsAsync` + `0ms` `SpeechRelease` fence.
   - `WgcScreenCapture.CaptureExactSizeProbeAsync`: bidirectional `ResampleBgraBilinear` (guards `dim==1`, min `2px`), returns `TimelineProbeFrame` (`BGRA8`, `FrameBoundsPx` = cropped window bounds or monitor bounds, bypassing 14px rounding), fail-closed `null` on secure/cloaked/self/empty/blank/protected/error, `0` idle sessions, single-flight `_captureGate` with min `33ms` spacing.
   - `SendInputInjector` owned pointer primitives (`HasHeldMouseButton`, `PrimaryHeldButton`, `OwnsPress`, `DispatchMouseDownOwnedAsync`, `PostHeldPointerUpdateAsync`, `ReleaseHeldMouseButtonsAsync`): mandatory non-null `PreDispatchSafetyCheck`, direct Win32 `OpenInputDesktop`/`GetUserObjectInformationW == "Default"`, pinned `_heldButtonWindows` verified via `IsWindow` + `GetForegroundWindow`, `_heldButtonOwners` cleared in `ReleaseAllHeldInputs`.
4. **`VoiceReleaseEpoch` & Held-Cursor Guard (`AirCueSession.cs`, `SkydiveRealtimeSession.cs`):**
   - `public ulong VoiceReleaseEpoch { get; }` advances **strictly** inside `ReleaseHeldMouseByVoiceAsync` on confirmed semantic release when held or follow active (**zero blind acoustic VAD mouse release**), checked at all 7 follow/dispatch sites AND inside `CheckPerChunkSafetyAsync` (post-`V065-REV-003`). `MaybeGlideVirtualCursorAsync` and `SkydiveRealtimeCoordinator.ShouldSuppressCursorAnimation` skip cursor animations while `HasHeldMouseButton` is `true`.
5. **`IsPrintableCharacterKey` Triple Gate (`Actions.cs`, `VisualCaretGate.cs`, `AirCueSession.cs`):**
   - `Action.NormalizeKeyTokensForClassification` (handles exact `" "`→`"SPACE"`, `LSHIFT`/`RSHIFT`/`LCTRL`/`RCTRL`/`LALT`/`OPTION`/`OPT`, `KEY*`/`DIGIT*`/`NUMPAD*`, punctuation names, canonical modifier ordering) feeds `[JsonIgnore] public bool` `IsPrintableCharacterKey`, `IsPasteShortcut` (Windows `CTRL+[SHIFT|ALT]+V` & `SHIFT+{INSERT,INS}`; macOS `CMD+[SHIFT|ALT]+V`), and `MutatesTerminalLine`.
   - Wired across all 3 gates: **(1)** terminal `unverifiedTypedCommand=true` (case-insensitive `RETURN`/`ENTER` + `MutatesTerminalLine`), **(2)** R0 `requiresTextFocus=true` for `Text || IsPrintableCharacterKey || IsPasteShortcut`, and **(3)** R2 pre-dispatch `TextInputGate.EvaluateKeyAction` + `highRiskOpaqueNow` confirmation card & post-dispatch `R2DraftState.EchoVerified=false` / `ObservedPostDraftStep=null`.
6. **`.mouseUp` & `Follow` `.patch` Exemption + Post-Approval Check (`Observation.cs`, `AirCueSession.cs`):**
   - `Observation.CheckMismatch` exempts `ActionKind.Follow` and `ActionKind.MouseUp` from `Patch`/`Destination` while preserving `SameWindow`, `LimitedSharing` equality, non-desktop `WindowTitle` equality, `afterReview` whole-frame `>= 0.009` → `MismatchKind.Review`, `IsDesktop` `ProcessId` guard (for `Key`, `Text`, `Follow`, `Id!=null`, and explicit-coord `MouseUp`), and `!next.LimitedSharing && !next.Accessibility.Secure` for explicit-coord `MouseUp`. After `OnRequestApproval` returns `true` for `Text`, `Follow`, or any `HasEffect` action, `AirCueSession` calls fresh `ObserveWindowAsync` + `frame.CheckMismatch(freshObs, action, afterReview: true)`.
7. **3-Layer Streaming Semantic Release — Zero Blind VAD (`SpeechCommands.cs`, `SpeechSteering.cs`, `LiveDispatchGate.cs`, `LiveTurnRouter.cs`, `SkydiveRealtimeSession.cs`):**
   - Verified verbatim counts on disk: `SpeechBargeIn.LiveReleases=32` *(matches `AirCue-v064/Sources/SpeechCommands.swift` verbatim: 25 self-contained + 7 bare verbs; `7b_locked_order.json` prose wrote `31`)*, `SelfContainedReleases=25`, `FinalOnlyReleases=2`, `TitleOrQueryVerbLeads=36`, `BareIncompleteCorrectionStubs=14`; `SpeechSteering.MultiCharCorrectionMarkers=17` *(no bare `"换"`/`"改"`/`"重"`; matches v0.6.4 verbatim)*, `IncompleteCorrectionStubs=31`.
   - `LiveDispatchGate` split hard/soft pause (`IsSoftPaused`, `PauseSoft()`, `ResumeSoftPause(expectedGeneration)`, `EscalateSoftPauseToHardInvalidation()`). `LiveTurnRouter` (`IDisposable`): `STOP` strictly `0ms` (including `release.Remainder`); `BareVerbStabilizationMs = 140` re-checking all 7 conditions on fire + cancelling/disposing CTS on `STOP`/`Supersede`/`Reset`/`Dispose`/negation/trailing words/`Begin`/`Retire`; `NegationCarryoverSeconds = 1.5` cross-segment carryover; `OnLiveMouseRelease(phrase, partial, hasTrailingSpeech)` forwarded through `SkydiveRealtimeCoordinator`.
8. **Conditional-Wait & `"哎呀"` Anti-Deadlock (`ProgressGuard.cs`, `AirCueSession.cs`, `SpeechCommands.cs`):**
   - `ConditionalWaitMaxPolls = 15`, `ConditionalWaitMaxSeconds = 60.0`, dynamic `ConditionalWaitBudget` & `IsCompoundConditionalGoal`.
   - `IsPureExclamation` filters `"哎呀"` and exclamations; `TranscriptCursor.EarlyClause` guards polite stops, 2-char `"等一"`, and non-conditional `"当前"`/`"当时"`/`"当下"`/`"当心"`.
   - `IsLowRiskReversibleGoal` includes `"付一下款"`, `"关上"`, and Windows `"回收站"` (lines 141–145 of `AirCueSession.cs`); intentionally omits `"内容"` (documented at line 344); empty/whitespace returns `false`.
9. **`ProgressGuard` Cooldown & `FastBurstCycleDetector` Visual Rollback / Rule 1C `5→12` (`ProgressGuard.cs`, `UiaAccessibilityService.cs`, `SharedVisionKVSession.cs`):**
   - Strictly 1-shot `axTargetDisabled` cooldown restricted to `Click`/`ClickElement` (**NO `<2.0s`/`<15pt` blind timer**, NEVER `Key` chords); expanded `SendTerms` + `IrreversibleCooldownTerms` (confirm/approve/order/buy/transfer/close/quit/delete/remove/clear/pay/submit/send/publish + `riskLevel==High`, `isSending`, `isItemDelete`, `isWindowChrome`, `isWindowControlHit`, `isToggleOrProtectedControl`). `UiaAccessibilityService.IsDisabledControlAsync` declares `IUIAutomationTreeWalker::GetParentElementBuildCache` (COM slot 9), `0..3` ancestors, `35ms` linked caller CT (never lowering `_requestTimeout` or calling `RecoverWedgedWorker`), `{50000,50002,50005,50011,50013,50019}` + `IsEnabled==false`, `Release()` in `finally`, never reads `ValuePattern`/`TextPattern`.
   - `FastBurstCycleDetector`: `MaxHistory=8`, Rules 1A/1B/1C via `CoreFfiClient.Delta` (`<0.015` / `>=0.015`), **`ProductivePeriod1Ceiling = 5`** (high-risk excluded from expansion and capped at `5`), **`ProductiveNonHighRiskCeiling = 12`** (independent counter beyond `MaxHistory`), `visualSample` cloned on store, scrubbed on window switch, and `null` on `LimitedSharing`/`Secure`/vault.
10. **Pre-Existing Hygiene Cleanups Resolved:** `StrictJsonAndSharedKvTests.cs:301` synthetic PEM split via string concatenation (Check 7 PASS without weakening scanner); `.github/workflows/windows.yml` `working-directory: Core` on all 3 cargo steps with repo-root-relative output copy paths so `Core/.cargo/config.toml` (`+crt-static`) loads; `windows/Directory.Build.props:15` stale `Microsoft.Windows.CsWin32` comment deleted; `verify-static.py` Check 8 narrow `.gitignore` (`+Core/target/` only) allowlist + Check 20 v0.6.5 invariants.

### 11.3 Post-Edit Review & Board Rulings (`#58` `7d_review.json` → `#59` `7d_board.json` → `#60` `7e_verify.json`)

Post-edit reviewer `#58` issued **`CHANGES_REQUESTED`** (`9` findings: `1` HIGH, `3` MEDIUM, `5` LOW). Co-chair board `#59` independently verified line citations on disk (correcting shifted citations in `REV-006`/`REV-007`), **approved `6` surgical fixes** (all applied by `#60`), and **deferred/rejected `3`**:

| ID | Severity | File(s) | Board Ruling | Action Taken / Rationale |
|---|---|---|---|---|
| `V065-REV-001` | HIGH | `V065FusionTests.cs` | **APPROVED (`#60` fixed)** | Alternating `sampleA`/`sampleB` deterministically tripped Rule 1B at `i=3` instead of Rule 1C at `12`/`5`. Added separate Rule 1B reversion test (`0,0,1`) and switched Rule 1C loops to non-reverting `(byte)(i * 15)` samples asserting exact `12` and `5`. |
| `V065-REV-002` | MEDIUM | `AirCueSession.cs` | **APPROVED (`#60` fixed)** | Exceptions between arming `_targetFrameBuffer` and Follow's inner `finally` leaked up to 64 MiB. Added `_targetFrameBuffer.Disarm()` to `PerformGoalAsync`'s top-level `finally`. |
| `V065-REV-003` | MEDIUM | `AirCueSession.cs` | **APPROVED (`#60` fixed)** | `CheckPerChunkSafetyAsync` omitted `turnVoiceReleaseEpoch`, risking a spurious mouse-down racing semantic voice release. Passed `turnVoiceReleaseEpoch` into `CheckPerChunkSafetyAsync` and added graceful `catch (DiveError) when (HasVoiceReleaseChanged(...))` recovery at Follow `StartAsync` and `DispatchActionAsync`. |
| `V065-REV-004` | MEDIUM | `AirCue.App` / `AirCueSession.cs` | **DEFERRED** | Confirmed cross-boundary gap: `SkydiveRealtimeCoordinator.OnLiveMouseRelease` (and `OnLiveStop`) are not yet subscribed in `AirCue.App`, and `FastBurstCycleDetector` has zero callers in `windows/src/`. Deferred to dedicated end-to-end App/Session wiring pass (passing `visualSample: null` on protected frames). |
| `V065-REV-005` | LOW | `Core/src/lib.rs` | **APPROVED (`#60` fixed)** | In `compatible()`, rejected conflicting `(raw_kind == "follow_hold" && !b) || (raw_kind == "follow_hover" && b)` and whitespace-only `follow.label` (preserving `""`); added unit assertions in `windows_v065_follow_validation_and_review`. |
| `V065-REV-006` | LOW | `LiveTurnRouter.cs` | **APPROVED (`#60` fixed)** | *(Lines corrected to `969` and `1414-1415`.)* Added `&& IsListening` to `transcription.completed` `canReleaseNow`; in `Resolve()`, captured & cleared `active.WatchdogCts = null` under `lock (_gate)` and called `DisposeTimerCts` outside the lock. |
| `V065-REV-007` | LOW | `SendInputInjector.cs` | **APPROVED (`#60` fixed)** | *(Lines corrected to `420-442`.)* Added per-press `PendingMousePress(button, owner)` under `_heldLock` before `DispatchInputs` in `DispatchMouseDownOwnedAsync` and `MouseDownAsync` (honoring button/owner filters without an overbroad global epoch), emitting best-effort `MouseUp` without inserting into `_heldButtons` if invalidated mid-call, and cleaning up on throw. |
| `V065-REV-008` | LOW | `AirCueSession.cs`, `VisualTargetTracker.cs` | **DEFERRED / PARTIALLY REJECTED** | (1) Calling `_progressGuard.Accept(...)` for `Follow` deferred until a `VisualFollowStopReason` → `ActionFeedbackResult` mapping exists. (2) Wrapping `VisualFollowController.StartAsync` in `SemaphoreSlim(1,1)` **rejected** — breaks lock-fenced superseding via `_startingOwner`; future multi-caller hardening should claim `reusedPressOwner` atomically inside `_lock`. |
| `V065-REV-009` | LOW | `Directory.Build.props`, `.gitignore` | **DEFERRED** | Version remains `<Version>0.6.4-win.0</Version>` at line 40 until release tagging. Board ruled **do NOT revert `.gitignore:13` (`Core/target/`)**; resolved via narrow Check 8 allowlist in `verify-static.py` (`#60`). |

### 11.4 Exact Verification Evidence

- **Rust Unit Tests (`cargo test --locked --offline --manifest-path /Users/yuyan/工作/AirCue-windows/Core/Cargo.toml`):**
  - Reported by `#54` and `#60` (`7e_verify.json`): exit `0`, **`33 passed; 0 failed; 0 ignored; 0 filtered out (0.01s); doc-tests: 0 passed; 0 failed`** (up from `28` in §10.3; `5` new v0.6.5 tests + `REV-005` assertions). *(`#61` note: `cargo`/`rustc` are not on `#61`'s default zsh `PATH` and could not be re-invoked directly; `#61` confirmed `33` `#[test]` attributes in `Core/src/lib.rs`, `Action::Follow`, and `hold_ms:` present on disk.)*
- **macOS Release Archive (`#54` / `#61` disk check):** `Core/target/release/libcptdive_core.a` (`23,776,200` B, `2026-12-28 19:16`) and `libcptdive_core.rlib` (`5,505,576` B, `2026-12-28 19:16`).
- **Windows DLL Artifact (`Core/target/x86_64-pc-windows-msvc/release/cptdive_core.dll`) — CRITICAL STALENESS FINDING BY `#61`:**
  - Reported by `#54` / `#60` and re-hashed directly by `#61`:
    - Size: **`1,325,056` bytes**
    - SHA-256: **`69ae6ed5fb0e12620f4f2f1014a3fb3f8220149a66909a089e27cec423030d40`**
    - Format / Machine: PE32+ (`0x020b`), `x86_64` (`0x8664`)
    - PE Exports (`9`, unchanged): `cpt_delta`, `cpt_free`, `cpt_map`, `cpt_parse_dsl`, `cpt_parse_dsl_platform`, `cpt_review`, `cpt_review_platform`, `cpt_validate`, `cpt_validate_platform`
    - PE Imports (`4`, static CRT — no `VCRUNTIME140.dll`/UCRT DLLs): `bcryptprimitives.dll`, `KERNEL32.dll`, `ntdll.dll`, `api-ms-win-core-synch-l1-2-0.dll`
  - > [!WARNING]
    > **Honesty Finding (`#61`):** That DLL SHA-256 (`69ae6ed...`) is byte-identical to §10.3 (`s2a`), with file mtime **`2026-12-28 18:19:08`** (pre-Wave-7) and `hold_ms` byte marker **`False`**, whereas `Core/src/lib.rs` is `19:29:36` and `cptdive_core.lib` (`19,239,252` B, `19:29:49`, `hold_ms` marker **`True`**) / `libcptdive_core.rlib` (`6,631,412` B, `19:29:49`) were rebuilt. Root cause: `Core/Cargo.toml:10` keeps `crate-type = ["staticlib", "rlib"]` for macOS static-link safety, so `#54`/`#60` running `cargo xwin build --release --target x86_64-pc-windows-msvc --locked --offline` (without `--lib --crate-type cdylib`) did **not** regenerate `cptdive_core.dll`. **Local artifact must be refreshed via `cargo xwin rustc --release --target x86_64-pc-windows-msvc --locked --offline --lib --crate-type cdylib` (CWD `Core/`).** CI is unaffected: `.github/workflows/windows.yml:62` already runs `cargo rustc --target $env:NATIVE_TARGET --release --locked --lib --crate-type cdylib` under `working-directory: Core`.
- **Static Verification (`python3 -u /Users/yuyan/工作/AirCue-windows/windows/scripts/verify-static.py`) — directly re-run by `#61`:**
  - Exit code **`0`**, **`20/20` checks passed**:
    - `[1]` XML/XAML/manifest `16/16`; `[2]` workflow YAML `1/1`; `[3]` `.sln` `4/4`; `[4]` `x:Class` ↔ `.xaml.cs` `9/9`; `[5]` C# balance & Core isolation `124/124` (`68` in `AirCue.Core`); `[6]` P/Invoke ↔ `cpt_core_ffi.h` ↔ PE DLL `9=9=9` (`0x8664`); `[7]` secret scan `162` text files, **`0` leaks** (`15` audited fixtures excluded); `[8]` branch/path isolation `feat/windows-aircue`, `162` touched paths (`.gitignore` allowlisted strictly for `+Core/target/`); `[9–19]` all blocker/hygiene checks PASS (incl. `[14]` `AIRCUE_CORE_DLL`, `[15]` `0` `CsWin32` refs, `[17]` `0` ambiguous `Action?` across `124` files / `94` dual-importing, `[19]` `Core/target/` ignored); `[20]` `[V065]` fusion invariants PASS *(caveat from `7e_verify.json`: `speech_stopped` regex stops at inner `if (marked)` brace; widen if handler grows)*.
- **macOS Header & Isolation Checks — directly re-run by `#61`:**
  - `clang -fsyntax-only -x c Core/CptCore.h` → exit `0`
  - `clang -fsyntax-only -x c Core/cpt_core_ffi.h` → exit `0`
  - `clang -fsyntax-only -x c -D_WIN32 -fms-extensions Core/cpt_core_ffi.h` → exit `0` (`9` expected `-Wignored-attributes` warnings for `dllimport` on macOS)
  - `git diff --name-only main -- Sources/ Tests/ Resources/ build.sh Scripts/` → **empty (`0` macOS files modified)**
  - `git diff --stat main` → `4 files changed, 3470 insertions(+), 413 deletions(-)` (`.gitignore` `+1`, `Core/CptCore.h`, `Core/src/lib.rs`, `Core/src/tokenizer.rs`; zero edits outside `/Users/yuyan/工作/AirCue-windows`).
- **Disk Marker Cross-Checks (`#61`):** Verified `VisualFollowStopReason` = `16` members, `ConditionalWaitMaxPolls = 15`, `ConditionalWaitMaxSeconds = 60.0`, `BareVerbStabilizationMs = 140`, `NegationCarryoverSeconds = 1.5`, `MaxHistory = 8`, `ProductivePeriod1Ceiling = 5`, `ProductiveNonHighRiskCeiling = 12`, `"哎呀"` present, `ActionKind.MouseUp` in `Observation.cs`, `ActionKind.Follow` in `Actions.cs`/`ActionBatch.cs`, `"付一下款"`/`"关上"`/`"回收站"` in `AirCueSession.cs:141-145` (`"内容"` omitted).

### 11.5 Honest Remaining Requirements

1. **Refresh Local `cptdive_core.dll` (DONE post-audit):** Rebuilt from `Core/` via `cargo xwin rustc --release --target x86_64-pc-windows-msvc --locked --offline --lib --crate-type cdylib --xwin-cache-dir /Users/yuyan/工作/知识库/dynakb-rs/.tools/xwin` (`exit 0`). Fresh artifact: `Core/target/x86_64-pc-windows-msvc/release/cptdive_core.dll` (**`1,376,256` B**, SHA-256 **`21e823bfc980a845c944e9b299274052341f9980517396fd244a5b9bb14caf4d`**, `hold_ms=True`, `follow`×11, `duration_ms`×4, `VCRUNTIME140=False`, `api-ms-win-crt=False`). Re-ran `python3 -u windows/scripts/verify-static.py` → **`20/20` checks passed (`exit 0`)**. *(Note: `Core/src/lib.rs:1938` defines `follow_hold` / `follow_hover` / `track_target` aliases; LLVM thin-LTO folds adjacent literal slices in `.rdata`.)*
2. **`.NET 9` / WinUI 3 Compilation & xUnit Execution (`windows-latest` CI + `ubuntu-latest` `test-core-linux`):** Not installed on this macOS host; neither `dotnet build` nor `dotnet test` (including `V065FusionTests.cs` and `[LiveCoreFact]` tests) has ever been executed here. Commit `packages.lock.json` after first successful restore; verify static-CRT PE imports in CI artifact.
3. **End-to-End Integration & Deferred Wave-7 Items:** Wire `SkydiveRealtimeCoordinator.OnLiveMouseRelease` / `OnLiveStop` → `AirCueSession.ReleaseHeldMouseByVoiceAsync` and invoke `FastBurstCycleDetector.Record` (`V065-REV-004`); map `VisualFollowStopReason` into `_progressGuard.Accept` and optionally claim `reusedPressOwner` atomically inside `_lock` (`V065-REV-008`); bump `<Version>0.6.4-win.0</Version>` at `windows/Directory.Build.props:40` when tagging `v0.6.5-win` (`V065-REV-009`); widen `verify-static.py` Check 20 `speech_stopped` regex if that handler expands.
4. **Live Windows 11 Hardware & Security Validation:** WGC probe frame-pool reuse profiling at 14–20 Hz (zero idle sessions invariant), HDR tone-mapping & borderless capture, UIA `IsDisabledControlAsync` (`50003` ComboBox / `50031` SplitButton expansion if needed), `Direct2D`/`WDA_EXCLUDEFROMCAPTURE`, WASAPI, `SendInput` `dwExtraInfo` nonce filtering, `LowLevelHooksTimeout`, UIPI, `OpenInputDesktop` secure-desktop fail-closed behavior, and Authenticode `uiAccess="true"` signing.
5. **macOS `LiveKitWebRTC` Full Regression Test:** Restore `.build/frameworks/LiveKitWebRTC.framework` and run `Scripts/test-core.sh`, `build.sh`, full Swift `CoreTests`, and `otool -L` against the split `Core/CptCore.h`.
6. **Phase 2 & Policy Items:** Concrete `cptdive_webrtc.dll` (`FFI-WRTC-001`), optional LowIL/AppContainer sandboxing for `JobObjectShellExecutor`, optional `cpt_abi_version()` export, and owner sign-off on Windows `Action::Shell` `shell_allowed` default `Allow` policy.

### 11.6 Post-Audit Wiring Closure (V065-REV-004 / 008 / 009)

**Source Records:** `/Users/yuyan/.gemini/antigravity/brain/97d5e2ae-4867-40c3-8fb4-e94f4a553270/scratch/v065_wiring_state/{w2_impl.json, w3_review.json}` plus direct read-only spot checks inside `/Users/yuyan/工作/AirCue-windows` (branch `feat/windows-aircue`).

- **Implemented Wiring (`w2_impl`, 6 files under `windows/`):**
  - `V065-REV-004` (`AirCueSession.cs`, `SharedVisionKVSession.cs`, `ProgressGuard.cs`): added `StopByVoiceAsync`, `AttachRealtimeCoordinator(SkydiveRealtimeCoordinator)` (non-blocking redacted wrappers, idempotent `CallbackSubscription`; `AirCue.App` host wiring still deferred), pure-leaf locking on `FastBurstCycleDetector`, `internal static ProgressGuard.IsDeleteOrSendingClick`, `_cycleDetector` wiring with protected-frame scrubbing, high-risk checks across both `frame` and `feedback.Frame`, and `rejected = 0` guarded by `detectedCycle == 0`.
  - `V065-REV-008` (`AirCueSession.cs`, `VisualTargetTracker.cs`): mapped `VisualFollowStopReason` outcomes into `ProgressGuard.Accept` (skipping voice-release and 7 interrupt/teardown reasons; mapping the remaining 9 reasons). Added atomic `reusedPressOwner` claiming + `_binding = null` + `_startingOwner` inside `_lock` (no `SemaphoreSlim`) and `_voiceReleaseGen` fencing across `needStopPrior`, pre-start checks, and `SpeechRelease` preservation.
  - `V065-REV-009` (`windows/Directory.Build.props:40`): bumped `<Version>` from `0.6.4-win.0` to `0.6.5-win.0`. `windows/src/AirCue.App/Package.appxmanifest:28`, `windows/src/AirCue.App/app.manifest:13`, and `windows/packaging/app.manifest.uiaccess:15` remain at `0.6.4.0` pending release tagging. `.gitignore` and `windows/scripts/verify-static.py` were not modified.
  - Tests (`windows/tests/AirCue.Core.Tests/V065FusionTests.cs`): added 5 tests (`3` `[Fact]`, `2` `[LiveCoreFact]`) plus a `RetainedVisualSampleCount == 0` assertion.
- **Independent Static Review (`w3_review.json`, status `CHANGES_REQUESTED`):** **`0` CRITICAL, `0` HIGH, `3` MEDIUM, `3` LOW** (no deadlocks, null-refs, double-presses, `CS0104` `Action` ambiguities, missing usings/`CS0122`/signature mismatches, or invalid XML found). No source edits were made during §11.6 closure because all 3 open MEDIUM findings are non-typo design/test fixes; they remain open for follow-up:
  1. `[MEDIUM]` `VisualTargetTracker.cs:3505` (`VisualFollowController.StartAsync`): `needStopPrior` checks `_session.IsActive || _binding is not null` and omits `_startingOwner is not null` (unlike line `3525`); adding the check alone is insufficient because `StopAsync(Superseded, null)` cannot release a detached `reusedPressOwner` — must fail closed when `_startingOwner is not null` or track the in-flight `reusedPressOwner`.
  2. `[MEDIUM]` `AirCueSession.cs:1820-1826` & `ProgressGuard.cs:357-366` (`RecordPhaseBoundary`): calling `_cycleDetector.Reset()` on `majorBoundary` clears history before `_cycleDetector.Record(...)` (`AirCueSession.cs:1863`) on intra-window `ActionFeedbackEvidence.Controls` / `Content` changes, defeating `FastBurstCycleDetector` Rule 1B (reversion oscillation) and Rule 1C (ceilings `5`/`12`); reset should be scoped to window switches.
  3. `[MEDIUM]` `V065FusionTests.cs:1051` (`AirCueSessionFollowProgressGuardMapsProductiveVsStagnantStops`) & `TestFakes.cs:213-241` (`FakeNanoClock`): `FakeNanoClock` mutates `NowUptimeNs`, `UtcNow`, and `List<TimeSpan> RecordedDelays` without locking under concurrent watchdog/probe loops, and `cleanGoal = "跟随目标"` enables concurrent `RunPlanningProbeLoopAsync` racing `perStepProbe2/3 = 0`.
  - `[LOW]` items noted in `w3_review.json`: non-atomic `CallbackSubscription.Dispose` delegate restore (`AirCueSession.cs:2766-2773`); `FakePlatformPolicy.IsProtectedApp` omitting `IsCredentialVaultApp`, unfocused `Accessibility.Items` password inputs not scrubbed, and no `Array.Clear` before GC on reset/window switch; minor hygiene notes (a)–(g) including `0.6.4.0` manifest versions.
- **Verification & Isolation Snapshot:**
  - `python3 -u /Users/yuyan/工作/AirCue-windows/windows/scripts/verify-static.py` → **`20/20` PASS (`exit 0`)**.
  - Branch & macOS isolation: active worktree `/Users/yuyan/工作/AirCue-windows` on `feat/windows-aircue` (merge-base with `main` is `9a9a08a`; `main` has since advanced to `d49bc4f` / tag `v0.6.5`). Accordingly, `git diff --name-only main -- Sources/ Tests/ Resources/ build.sh Scripts/` returns 20 upstream `main` delta paths, while `git diff --name-only 9a9a08a -- Sources/ Tests/ Resources/ build.sh Scripts/` and `git diff --name-only -- Sources/ Tests/ Resources/ build.sh Scripts/` are both **empty (`0` macOS files modified in this worktree)**. No `git commit` or `git push` performed.
  - **Runtime honesty:** `.NET 9` SDK and WinUI 3 are **not** installed on this macOS host; zero `dotnet build` or `dotnet test` execution is claimed.
- **Polish closure:** Read-only review verified all 5 polish items inside `/Users/yuyan/工作/AirCue-windows` (`feat/windows-aircue`, no commit/push): (1) `VisualFollowController.StartAsync` (`VisualTargetTracker.cs:3489-3715`) closes the `_startingOwner` race via `startInFlight = _startingOwner is not null` fail-closed `Superseded`, re-checks `contested`/`voiceReleased` post-`StopAsync`, blocks double-press (`:3636`), and releases `reusedPressOwner` on every non-commit/error exit (`:3558`, `:3592`, `:3619`, `:3689`, `:3708`); (2) `AirCueSession.cs:1820-1834` keeps `_cycleDetector.Reset()` off intra-window `majorBoundary` (`Controls`/`Content`) while retaining resets on window switches (`:740`, `:1830-1834`) and Secure/LimitedSharing/protected/blank frames (`:727`, `:863`, `:1269`, `:1283`, `:1566`, `:1623`, `:1857`, `:2233`, `:2255`, `:2263`); (3) `FakeNanoClock` (`TestFakes.cs:213-253`) guards all state with a pure leaf private `_lock` and snapshots `RecordedDelays` (zero deadlock risk); (4) `Package.appxmanifest:28`, `app.manifest:13`, and `app.manifest.uiaccess:15` all parse as valid XML with version `0.6.5.0`; (5) `python3 windows/scripts/verify-static.py` passed **`20/20` (`exit 0`)** and `git diff --name-only 9a9a08a -- Sources/ Tests/ Resources/ build.sh Scripts/` is empty.
  - *Residual note (non-blocking test hygiene; no source edits made):* `V065FusionTests.cs:1102-1174` still uses non-atomic `perStepProbe2`/`perStepProbe3` counters with `cleanGoal = "跟随目标"`, which triggers `IsDynamicTrackingGoal` (`AirCueSession.cs:163-167`, `:870`) and can race `RunPlanningProbeLoopAsync` during `ScriptedPlanner.PlanNextAsync` before `planningProbeCts.CancelAsync()` completes (`:891-900`). `.NET 9` / WinUI 3 are not installed on this macOS host; no build or test execution is claimed.

