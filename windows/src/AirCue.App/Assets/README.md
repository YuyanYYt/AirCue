# AirCue.App Assets Specification

Binary icon and logo files are intentionally omitted from the macOS cross-platform scaffolding pass. Supply the following Fluent Design 2 assets on Windows before publishing installers or MSIX packages.

## Required Unpackaged & Tray Icons (`Assets/`)

| File | Format / Sizes | Notes |
| --- | --- | --- |
| `AirCue.ico` | Multi-resolution `.ico` (`16, 20, 24, 32, 40, 48, 64, 256 px`) | Executable icon and base system tray icon (`asInvoker` and `uiAccess` builds). |
| `TrayIdle.ico` | `16, 20, 24, 32 px` | Neutral system-adaptive monochrome glyph. |
| `TrayListening.ico` | `16, 20, 24, 32 px` | Accent-tinted ring indicating live microphone capture. |
| `TrayActing.ico` | `16, 20, 24, 32 px` | Active execution indicator (cyan/accent dot). |
| `TrayPaused.ico` | `16, 20, 24, 32 px` | Amber pause/question badge waiting for user confirmation. |
| `TrayGuide.ico` | `16, 20, 24, 32 px` | Dashed reticle glyph for Guide Mode (annotate-only). |
| `TrayError.ico` | `16, 20, 24, 32 px` | Red alert badge for failed Doctor/FFI/review state. |

All tray icons should ship crisp dark-theme and light-theme variants (or high-contrast monochrome silhouettes respecting `AccessibilitySettings.HighContrast`).

## Optional MSIX Template Assets (`Package.appxmanifest`)

Only required when evaluating `-p:WindowsPackageType=MSIX`:

| File | Pixel Dimensions | Scale Variants |
| --- | --- | --- |
| `StoreLogo.png` | `50x50` | `scale-100`, `scale-200` |
| `Square44x44Logo.png` | `44x44` | `scale-100`, `scale-200`, `targetsize-24_altform-unplated` |
| `Square150x150Logo.png` | `150x150` | `scale-100`, `scale-200` |
| `Wide310x150Logo.png` | `310x150` | `scale-100`, `scale-200` |
| `SplashScreen.png` | `620x300` | `scale-100`, `scale-200` |

## Typography & Motion Guidelines

- Primary font stack: `Segoe UI Variable, Microsoft YaHei UI`.
- Respect `UISettings.AnimationsEnabled` (Reduce Motion) by disabling breathing orb loops, waveform interpolation, and ripple expansion.
- Respect `AccessibilitySettings.HighContrast` by switching Desktop Acrylic / Mica Alt backdrops to solid `SystemColorWindowColor` and replacing custom badges with high-contrast borders.
