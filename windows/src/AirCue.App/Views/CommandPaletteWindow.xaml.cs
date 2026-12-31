using System.ComponentModel;
using System.Runtime.InteropServices;
using AirCue.App.Interop;
using AirCue.App.Services;
using AirCue.App.ViewModels;
using AirCue.Core.Interfaces;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;

namespace AirCue.App.Views;

/// <summary>
/// Surface #3: Desktop Acrylic command &amp; steering palette (<c>520x52 dip</c>, 28% screen height,
/// <c>Ctrl+Alt+Space</c>). Auto-switches to steering mode during active runs and strictly restores
/// the previous foreground <c>HWND</c> when canceled or dismissed with <c>Esc</c>.
/// </summary>
public sealed partial class CommandPaletteWindow : Window
{
    /// <summary>Logical palette width in DIP.</summary>
    public const double PaletteWidthDip = 520.0;
    /// <summary>Logical palette height in DIP.</summary>
    public const double PaletteHeightDip = 52.0;

    private readonly AirCueAppHost _host;
    private readonly CommandPaletteViewModel _viewModel;

    /// <summary>Initializes the Command Palette window.</summary>
    public CommandPaletteWindow(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        _host = host;
        _viewModel = new CommandPaletteViewModel(host);

        InitializeComponent();
        Title = "AirCue Command Palette";
        AppThemeHelper.ApplyDesktopAcrylic(this, useBaseAcrylic: true);

        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        if (!WindowAffinityGuard.ApplyFloatingToolWindowStyles(hwnd, topMost: true, noActivate: false, excludeFromCapture: true))
        {
            int err = Marshal.GetLastWin32Error();
            _host.RecordCaptureExclusionFailure(nameof(CommandPaletteWindow));
            _host.Services.LogSink?.Write(
                LogLevel.Warning,
                nameof(CommandPaletteWindow),
                $"WDA_EXCLUDEFROMCAPTURE failed during init (hwnd=0x{hwnd:X}, Win32={err}).");
        }
        else
        {
            _host.ClearCaptureExclusionFailure(nameof(CommandPaletteWindow));
        }

        _viewModel.PropertyChanged += OnViewModelPropertyChanged;
        SyncModeVisuals();
    }

    /// <summary>Shows the palette centered at 28% screen height, remembering <paramref name="priorForegroundHwnd"/>.</summary>
    public void ShowCentered(nint priorForegroundHwnd)
    {
        _viewModel.PrepareShow(priorForegroundHwnd);
        SubmitHintText.Text = "Enter ↵  |  Esc";
        ToolTipService.SetToolTip(SubmitHintText, null);
        QueryTextBox.Text = string.Empty;
        SyncModeVisuals();

        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        double scale = WindowAffinityGuard.GetDpiScale(hwnd);
        int widthPx = (int)Math.Round(PaletteWidthDip * scale);
        int heightPx = (int)Math.Round(PaletteHeightDip * scale);

        nint referenceHwnd = priorForegroundHwnd != nint.Zero ? priorForegroundHwnd : hwnd;
        var (monitorPx, _) = WindowAffinityGuard.GetMonitorBoundsForWindow(referenceHwnd);
        var origin = OverlayPlacement.ComputeCommandPaletteOriginPx(monitorPx, widthPx, heightPx);

        _ = WindowAffinityGuard.MoveWindowPx(hwnd, (int)origin.X, (int)origin.Y, widthPx, heightPx, topMost: true, activate: true);
        if (!WindowAffinityGuard.TrySetExcludeFromCapture(hwnd, true))
        {
            int err = Marshal.GetLastWin32Error();
            _host.RecordCaptureExclusionFailure(nameof(CommandPaletteWindow));
            _host.Services.LogSink?.Write(
                LogLevel.Warning,
                nameof(CommandPaletteWindow),
                $"WDA_EXCLUDEFROMCAPTURE failed in ShowCentered (hwnd=0x{hwnd:X}, Win32={err}).");
        }
        else
        {
            _host.ClearCaptureExclusionFailure(nameof(CommandPaletteWindow));
        }
        Activate();
        _ = QueryTextBox.Focus(FocusState.Programmatic);
    }

    /// <summary>Cancels input, hides the palette, and restores the prior foreground <c>HWND</c>.</summary>
    public void CancelAndRestoreFocus()
    {
        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        nint priorHwnd = _viewModel.ConsumePriorHwndForCancel();
        QueryTextBox.Text = string.Empty;
        _ = WindowAffinityGuard.SetWindowVisible(hwnd, false, activate: false);

        if (priorHwnd != nint.Zero)
        {
            _ = WindowAffinityGuard.RestoreForegroundWindow(priorHwnd);
        }
    }

    private void OnViewModelPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        DispatcherQueue.TryEnqueue(SyncModeVisuals);
    }

    private void SyncModeVisuals()
    {
        ModeBadgeText.Text = _viewModel.ModeBadgeText;
        QueryTextBox.PlaceholderText = _viewModel.PlaceholderText;
    }

    private async void OnQueryKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (QueryTextBox.IsReadOnly) return;
        if (e.Key == VirtualKey.Escape)
        {
            e.Handled = true;
            CancelAndRestoreFocus();
            return;
        }

        if (e.Key == VirtualKey.Enter)
        {
            e.Handled = true;
            _viewModel.QueryText = QueryTextBox.Text;
            QueryTextBox.IsReadOnly = true;
            try
            {
                if (await _viewModel.TrySubmitAsync(
                    message => WindowAffinityGuard.ConfirmTask(WindowAffinityGuard.GetHwnd(this), message)))
                {
                    _viewModel.ConsumePriorHwndForCancel();
                    QueryTextBox.Text = string.Empty;
                    _ = WindowAffinityGuard.SetWindowVisible(WindowAffinityGuard.GetHwnd(this), false, activate: false);
                }
                else if (!string.IsNullOrWhiteSpace(QueryTextBox.Text))
                {
                    SubmitHintText.Text = _host.PromptFeedback;
                    ToolTipService.SetToolTip(SubmitHintText, _host.PromptFeedback);
                }
            }
            finally
            {
                QueryTextBox.IsReadOnly = false;
            }
        }
    }
}
