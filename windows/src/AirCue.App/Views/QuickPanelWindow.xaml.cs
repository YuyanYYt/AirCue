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
/// Surface #1: Bottom-right Desktop Acrylic quick control panel (<c>380x468 dip</c>).
/// </summary>
public sealed partial class QuickPanelWindow : Window
{
    /// <summary>Logical panel width in DIP.</summary>
    public const double PanelWidthDip = 380.0;
    /// <summary>Logical panel height in DIP.</summary>
    public const double PanelHeightDip = 468.0;

    private readonly AirCueAppHost _host;
    private readonly MainTrayController _trayController;
    private readonly QuickPanelViewModel _viewModel;
    private bool _isVisible;
    private bool _syncingSelection;
    private nint _priorForeground;

    /// <summary>Initializes the Quick Panel window.</summary>
    public QuickPanelWindow(AirCueAppHost host, MainTrayController trayController)
    {
        ArgumentNullException.ThrowIfNull(host);
        ArgumentNullException.ThrowIfNull(trayController);
        _host = host;
        _trayController = trayController;
        _viewModel = new QuickPanelViewModel(host);

        InitializeComponent();
        Title = "AirCue";
        AppThemeHelper.ApplyDesktopAcrylic(this, useBaseAcrylic: true);

        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        if (!WindowAffinityGuard.ApplyFloatingToolWindowStyles(hwnd, topMost: true, noActivate: false, excludeFromCapture: true))
        {
            int err = Marshal.GetLastWin32Error();
            _host.RecordCaptureExclusionFailure(nameof(QuickPanelWindow));
            _host.Services.LogSink?.Write(
                LogLevel.Warning,
                nameof(QuickPanelWindow),
                $"WDA_EXCLUDEFROMCAPTURE failed during init (hwnd=0x{hwnd:X}, Win32={err}).");
        }
        else
        {
            _host.ClearCaptureExclusionFailure(nameof(QuickPanelWindow));
        }

        _viewModel.PropertyChanged += OnViewModelPropertyChanged;
        _host.PromptFeedbackChanged += OnPromptFeedbackChanged;
        Closed += (_, _) => _host.PromptFeedbackChanged -= OnPromptFeedbackChanged;
        SyncAllControls();
    }

    /// <summary>Toggles visibility anchored to the bottom-right corner above the taskbar.</summary>
    public void ToggleAtBottomRight()
    {
        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        if (_isVisible)
        {
            _isVisible = false;
            _ = WindowAffinityGuard.SetWindowVisible(hwnd, false, activate: false);
            return;
        }

        _priorForeground = WindowAffinityGuard.CaptureForegroundWindow(hwnd);
        double scale = WindowAffinityGuard.GetDpiScale(hwnd);
        int widthPx = (int)Math.Round(PanelWidthDip * scale);
        int heightPx = (int)Math.Round(PanelHeightDip * scale);
        var (_, workAreaPx) = WindowAffinityGuard.GetMonitorBoundsForWindow(hwnd);
        var origin = OverlayPlacement.ComputeQuickPanelOriginPx(workAreaPx, widthPx, heightPx, scale);

        _ = WindowAffinityGuard.MoveWindowPx(hwnd, (int)origin.X, (int)origin.Y, widthPx, heightPx, topMost: true, activate: true);
        if (!WindowAffinityGuard.TrySetExcludeFromCapture(hwnd, true))
        {
            int err = Marshal.GetLastWin32Error();
            _host.RecordCaptureExclusionFailure(nameof(QuickPanelWindow));
            _host.Services.LogSink?.Write(
                LogLevel.Warning,
                nameof(QuickPanelWindow),
                $"WDA_EXCLUDEFROMCAPTURE failed in ToggleAtBottomRight (hwnd=0x{hwnd:X}, Win32={err}).");
        }
        else
        {
            _host.ClearCaptureExclusionFailure(nameof(QuickPanelWindow));
        }
        _isVisible = true;
        Activate();
    }

    private void OnViewModelPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        DispatcherQueue.TryEnqueue(SyncAllControls);
    }

    private void SyncAllControls()
    {
        StatusBadgeText.Text = _viewModel.StatusBadgeText;
        CalibrationBadgeText.Text = $"坐标系 · {_viewModel.CalibrationLabel}";
        ToolTipService.SetToolTip(CalibrationBadgeBorder, _viewModel.CalibrationTooltip);
        GuideModeToggle.IsChecked = _viewModel.GuideMode;
        NotesToggle.IsChecked = _viewModel.NotesOpen;
        ScreenShareWarningBar.IsOpen = _viewModel.ScreenSharingDetected;

        _syncingSelection = true;
        try
        {
            PresetComboBox.ItemsSource = _viewModel.Presets;
            PresetComboBox.SelectedValue = _viewModel.SelectedPresetId;
        }
        finally
        {
            _syncingSelection = false;
        }

        if (_viewModel.IsListening && !AppThemeHelper.ReduceMotion)
        {
            OrbCaptionText.Text = "正在聆听… 再次点击停止";
            OrbBreathingStoryboard.Begin();
        }
        else
        {
            OrbBreathingStoryboard.Stop();
            OrbPulseRing.Opacity = _viewModel.IsListening ? 0.52 : 0.18;
            OrbCaptionText.Text = _viewModel.IsListening
                ? "正在聆听（减弱动画模式）"
                : "点击麦克风开始说话，或下方输入指令";
        }
        SendButton.Content = _host.TaskActive ? "停止" : "发送";
        if (!_viewModel.IsListening && _host.PromptFeedback.Length > 0)
            OrbCaptionText.Text = _host.PromptFeedback;
        ToolTipService.SetToolTip(OrbCaptionText, OrbCaptionText.Text);
    }

    private void OnMicOrbClick(object sender, RoutedEventArgs e) => _viewModel.ToggleVoiceCommand.Execute(null);

    private void OnPromptFeedbackChanged(object? sender, EventArgs e) => SyncAllControls();

    private async void OnQuickInputKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter)
        {
            e.Handled = true;
            if (!_host.TaskActive) await SubmitInputAsync();
        }
    }

    private async void OnSendClick(object sender, RoutedEventArgs e)
    {
        if (_host.TaskActive)
        {
            _host.RequestStop();
            return;
        }
        await SubmitInputAsync();
    }

    private async Task SubmitInputAsync()
    {
        if (QuickInputBox.IsReadOnly || string.IsNullOrWhiteSpace(QuickInputBox.Text)) return;
        QuickInputBox.IsReadOnly = true;
        try
        {
            _viewModel.QuickInput = QuickInputBox.Text;
            if (await _viewModel.TrySubmitAsync(_priorForeground,
                message => WindowAffinityGuard.ConfirmTask(WindowAffinityGuard.GetHwnd(this), message)))
            {
                QuickInputBox.Text = string.Empty;
                if (_isVisible) ToggleAtBottomRight();
            }
        }
        finally
        {
            QuickInputBox.IsReadOnly = false;
        }
    }

    private void OnPresetSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncingSelection)
        {
            return;
        }

        if (PresetComboBox.SelectedValue is string id)
        {
            _viewModel.SelectedPresetId = id;
        }
    }

    private void OnGuideModeClick(object sender, RoutedEventArgs e) =>
        _viewModel.GuideMode = GuideModeToggle.IsChecked == true;

    private void OnNotesToggleClick(object sender, RoutedEventArgs e) =>
        _viewModel.ToggleNotesCommand.Execute(null);

    private void OnClearAnnotationsClick(object sender, RoutedEventArgs e) =>
        _viewModel.ClearAnnotationsCommand.Execute(null);

    private void OnOpenSettingsClick(object sender, RoutedEventArgs e) =>
        _viewModel.OpenSettingsCommand.Execute(null);

    private void OnRootRightTapped(object sender, RightTappedRoutedEventArgs e)
    {
        // ContextFlyout opens automatically for XAML; expose fallback sync hook if needed.
        _ = sender;
        _ = e;
    }

    private void OnContextOpenPaletteClick(object sender, RoutedEventArgs e) => _trayController.ShowCommandPalette();

    private void OnContextOpenSettingsClick(object sender, RoutedEventArgs e) => _trayController.ShowSettingsWindow();

    private void OnContextOpenDoctorClick(object sender, RoutedEventArgs e) => _trayController.ShowSettingsWindow("hotkeys_doctor");

    private void OnContextExitClick(object sender, RoutedEventArgs e)
    {
        _trayController.Dispose();
        (Application.Current as App)?.ShutdownServices();
        Application.Current.Exit();
    }
}
