# AirCue for Windows (`.NET 9` + WinUI 3 + Shared Rust `cptdive_core.dll`)

> **Status:** Conditional architecture freeze (`feat/windows-aircue` @ `9a9a08a`, v0.6.4). Existing macOS `Sources/` (72 files, 53,335 LOC) remain untouched.
> See [`docs/windows-research/01-rfc-v2-windows-aircue.md`](../docs/windows-research/01-rfc-v2-windows-aircue.md) for the frozen architecture and disclosure of truncated critique inputs.

## Solution Layout

```text
Core (native Rust leaf -> cptdive_core.dll)
  ▲
AirCue.Core (net9.0, P/Invoke + 10 OS abstractions) ◄── AirCue.Core.Tests (net9.0, fakes only)
  ▲
AirCue.Platform.Windows (net9.0-windows10.0.22621.0)
  ▲
AirCue.App (WinUI 3 composition root, unpackaged WindowsPackageType=None)
  └── references AirCue.Core + AirCue.Platform.Windows
```

- [`AirCue.Windows.sln`](./AirCue.Windows.sln) — VS 2022 / `dotnet` solution covering `src/AirCue.Core`, `src/AirCue.Platform.Windows`, `src/AirCue.App`, and `tests/AirCue.Core.Tests`.
- [`Directory.Build.props`](./Directory.Build.props) — Shared MSBuild defaults (`C# 13`, `Nullable=enable`, `TreatWarningsAsErrors=true`, `RestorePackagesWithLockFile=true`, `ManagePackageVersionsCentrally=false`). Each `.csproj` declares explicit pinned NuGet versions and commits `packages.lock.json` on first Windows restore.
- [`scripts/build-core-windows.sh`](./scripts/build-core-windows.sh) — Cross-compiles `../Core` to `x86_64-pc-windows-msvc` using `cargo-xwin`.
- [`native/cpt_webrtc_stub/`](./native/cpt_webrtc_stub/README.md) — Phase 2 `cptdive_webrtc.dll` C ABI specification matching `IWebRTCPeer` (Phase 1 uses `DuplexOmniWSPeer` + `NullWebRTCPeer`).
- [`../.github/workflows/windows.yml`](../.github/workflows/windows.yml) — `windows-latest` CI pipeline for `cptdive_core.dll`, `AirCue.Core.Tests`, `AirCue.Platform.Windows`, and `AirCue.App`.

## Prerequisites

### Windows 11 (native build & full validation)
- .NET 9 SDK (`9.0.x`)
- Windows 10/11 SDK (`10.0.22621.0`) and Windows App SDK / WinUI 3 workloads
- Rust `1.85+` (edition `2024`) with `x86_64-pc-windows-msvc` target

### macOS host (cross-compile Rust core only)
- `.NET 9` SDK is **not** installed on this macOS host, and WinUI 3 XAML compilation requires Windows.
- `cptdive_core.dll` can be cross-compiled via `cargo-xwin` with `RUSTUP_HOME`, `CARGO_HOME`, and `XWIN_CACHE_DIR` configured:

```bash
./windows/scripts/build-core-windows.sh --check
./windows/scripts/build-core-windows.sh
```

By default, the Rust crate links the dynamic CRT (`/MD`). Set `AIRCUE_CRT_STATIC=1` to opt into `+crt-static`. Note that `Core/Cargo.toml` must include `"cdylib"` in `crate-type` to emit `cptdive_core.dll`.

## Build & Test Commands (Windows)

```powershell
# 1. Build shared Rust core
cargo test --manifest-path Core\Cargo.toml --locked
cargo build --manifest-path Core\Cargo.toml --target x86_64-pc-windows-msvc --release --locked

# 2. Restore, test core with fakes, and build platform + app
dotnet restore windows\AirCue.Windows.sln
dotnet test windows\tests\AirCue.Core.Tests\AirCue.Core.Tests.csproj -c Release --no-restore
dotnet build windows\src\AirCue.Platform.Windows\AirCue.Platform.Windows.csproj -c Release -p:Platform=x64 --no-restore
dotnet build windows\src\AirCue.App\AirCue.App.csproj -c Release -p:Platform=x64 -p:RuntimeIdentifier=win-x64 -p:WindowsPackageType=None --no-restore
```

## Research & Architecture Docs

- [`docs/windows-research/00-base-windows-and-v063-plan.md`](../docs/windows-research/00-base-windows-and-v063-plan.md) — Baseline Windows & `v0.6.3` research report (provenance note included).
- [`docs/windows-research/01-rfc-v2-windows-aircue.md`](../docs/windows-research/01-rfc-v2-windows-aircue.md) — Frozen RFC-v2 architecture specification.

## Verification Boundaries

- macOS builds/checks only verify shell syntax, YAML, `.sln` consistency, and (when `Core/Cargo.toml` enables `cdylib`) Rust cross-compilation via `cargo-xwin`.
- C# compilation, `dotnet test`, WinUI 3 XAML rendering, WGC capture, MTA COM UIA, `SendInput`/`WH_KEYBOARD_LL`, DPAPI, Job Objects, `uiAccess`, and multi-DPI behavior require Windows (`windows-latest` CI and physical Windows 11 hardware).
