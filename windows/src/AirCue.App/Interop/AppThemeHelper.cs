using Microsoft.UI.Composition;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Windows.UI.ViewManagement;

namespace AirCue.App.Interop;

/// <summary>
/// Centralizes Fluent Design 2 typography, theme synchronization, High Contrast compliance,
/// Reduce Motion detection, and Mica Alt / Desktop Acrylic backdrop application.
/// </summary>
public static class AppThemeHelper
{
    /// <summary>Canonical Fluent Design 2 + CJK font family stack.</summary>
    public const string PrimaryFontFamilyName = "Segoe UI Variable, Microsoft YaHei UI";

    private static readonly UISettings UiSettings = new();
    private static readonly AccessibilitySettings Accessibility = new();

    /// <summary>True when Windows animations are enabled (false when Reduce Motion is active).</summary>
    public static bool AnimationsEnabled => UiSettings.AnimationsEnabled;

    /// <summary>True when Reduce Motion is requested in Windows Accessibility settings.</summary>
    public static bool ReduceMotion => !UiSettings.AnimationsEnabled;

    /// <summary>True when Windows High Contrast theme is active.</summary>
    public static bool IsHighContrast => Accessibility.HighContrast;

    /// <summary>
    /// Applies Desktop Acrylic backdrop (falling back cleanly to solid brush under High Contrast
    /// or unsupported hardware).
    /// </summary>
    public static void ApplyDesktopAcrylic(Window window, bool useBaseAcrylic = true)
    {
        ArgumentNullException.ThrowIfNull(window);

        if (IsHighContrast || !DesktopAcrylicController.IsSupported())
        {
            window.SystemBackdrop = null;
            return;
        }

        var kind = useBaseAcrylic ? DesktopAcrylicKind.Base : DesktopAcrylicKind.Thin;
        window.SystemBackdrop = new KindedDesktopAcrylicBackdrop(kind);
    }

    /// <summary>
    /// Custom <see cref="SystemBackdrop"/> wrapping <see cref="DesktopAcrylicController"/> because
    /// WinAppSDK 1.6 <see cref="DesktopAcrylicBackdrop"/> does not expose a <c>Kind</c> property.
    /// </summary>
    private sealed class KindedDesktopAcrylicBackdrop(DesktopAcrylicKind kind) : SystemBackdrop
    {
        private DesktopAcrylicController? _controller;
        private SystemBackdropConfiguration? _configuration;

        protected override void OnTargetConnected(
            ICompositionSupportsSystemBackdrop connectedTarget,
            XamlRoot xamlRoot)
        {
            base.OnTargetConnected(connectedTarget, xamlRoot);

            if (_controller is not null || !DesktopAcrylicController.IsSupported())
            {
                return;
            }

            _controller = new DesktopAcrylicController { Kind = kind };
            _configuration = GetDefaultSystemBackdropConfiguration(connectedTarget, xamlRoot);
            _controller.SetSystemBackdropConfiguration(_configuration);
            _controller.AddSystemBackdropTarget(connectedTarget);
        }

        protected override void OnTargetDisconnected(ICompositionSupportsSystemBackdrop disconnectedTarget)
        {
            base.OnTargetDisconnected(disconnectedTarget);

            if (_controller is not null)
            {
                _controller.RemoveSystemBackdropTarget(disconnectedTarget);
                _controller.Dispose();
                _controller = null;
            }
            _configuration = null;
        }

        protected override void OnDefaultSystemBackdropConfigurationChanged(
            ICompositionSupportsSystemBackdrop target,
            XamlRoot xamlRoot)
        {
            base.OnDefaultSystemBackdropConfigurationChanged(target, xamlRoot);

            if (_controller is not null)
            {
                _configuration = GetDefaultSystemBackdropConfiguration(target, xamlRoot);
                _controller.SetSystemBackdropConfiguration(_configuration);
            }
        }
    }

    /// <summary>
    /// Applies Mica Alt backdrop (used for independent <see cref="Views.SettingsWindow"/>
    /// and onboarding host), falling back gracefully when unsupported or in High Contrast mode.
    /// </summary>
    public static void ApplyMicaAlt(Window window)
    {
        ArgumentNullException.ThrowIfNull(window);

        if (IsHighContrast || !MicaController.IsSupported())
        {
            window.SystemBackdrop = null;
            return;
        }

        window.SystemBackdrop = new MicaBackdrop { Kind = MicaKind.BaseAlt };
    }

    /// <summary>
    /// Returns a subtle high-contrast-safe corner radius honoring Windows 11 geometry.
    /// </summary>
    public static CornerRadius StandardRadius => new(8);

    /// <summary>Applies the resolved system theme preference to a root element.</summary>
    public static void ApplyRequestedTheme(FrameworkElement root, ElementTheme theme)
    {
        ArgumentNullException.ThrowIfNull(root);
        root.RequestedTheme = theme;
    }
}
