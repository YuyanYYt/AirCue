using System.Runtime.InteropServices;
using AirCue.App.Interop;
using AirCue.App.Services;
using AirCue.Core.Interfaces;
using Microsoft.UI.Xaml;

namespace AirCue.App.Views;

/// <summary>
/// Mica Alt host window (<c>680x540 dip</c>) displaying <see cref="OnboardingDoctorView"/> on first launch.
/// </summary>
public sealed partial class OnboardingWindow : Window
{
    /// <summary>Logical onboarding window width in DIP.</summary>
    public const double WindowWidthDip = 680.0;
    /// <summary>Logical onboarding window height in DIP.</summary>
    public const double WindowHeightDip = 540.0;

    /// <summary>Initializes the onboarding window.</summary>
    public OnboardingWindow(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        InitializeComponent();
        Title = "欢迎使用 AirCue";
        AppThemeHelper.ApplyMicaAlt(this);

        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        if (!WindowAffinityGuard.TrySetExcludeFromCapture(hwnd, true))
        {
            int err = Marshal.GetLastWin32Error();
            host.RecordCaptureExclusionFailure(nameof(OnboardingWindow));
            host.Services.LogSink?.Write(
                LogLevel.Warning,
                nameof(OnboardingWindow),
                $"WDA_EXCLUDEFROMCAPTURE failed for OnboardingWindow (hwnd=0x{hwnd:X}, Win32={err}).");
        }
        else
        {
            host.ClearCaptureExclusionFailure(nameof(OnboardingWindow));
        }

        double scale = WindowAffinityGuard.GetDpiScale(hwnd);
        int widthPx = (int)Math.Round(WindowWidthDip * scale);
        int heightPx = (int)Math.Round(WindowHeightDip * scale);
        var (monitorPx, _) = WindowAffinityGuard.GetMonitorBoundsForWindow(hwnd);
        int x = (int)Math.Round(monitorPx.MinX + (monitorPx.Width - widthPx) * 0.5);
        int y = (int)Math.Round(monitorPx.MinY + (monitorPx.Height - heightPx) * 0.5);
        _ = WindowAffinityGuard.MoveWindowPx(hwnd, x, y, widthPx, heightPx, topMost: false, activate: true);

        DoctorWizard.BindHost(host);
        DoctorWizard.Completed += (_, _) => Close();
    }
}
