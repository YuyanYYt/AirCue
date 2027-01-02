using System.ComponentModel;
using System.Runtime.InteropServices;
using AirCue.App.Interop;
using AirCue.App.Services;
using AirCue.App.ViewModels;
using AirCue.Core.Interfaces;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace AirCue.App.Views;

/// <summary>
/// Surface #7: Independent Mica Alt Settings window (<c>880x620 dip</c>) with 5-item left
/// <see cref="NavigationView"/>, clean <c>v0.6.3</c> auto-calibration capsule (manual override
/// tucked in Advanced), and persistent DPAPI security footer.
/// </summary>
public sealed partial class SettingsWindow : Window
{
    /// <summary>Logical settings window width in DIP.</summary>
    public const double WindowWidthDip = 880.0;
    /// <summary>Logical settings window height in DIP.</summary>
    public const double WindowHeightDip = 620.0;

    private readonly SettingsViewModel _viewModel;
    // XAML defaults can raise ValueChanged/Toggled before the first SyncAllControls.
    private bool _syncing = true;

    /// <summary>Initializes the Settings window.</summary>
    public SettingsWindow(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        _viewModel = new SettingsViewModel(host);

        InitializeComponent();
        Title = "AirCue 设置";
        AppThemeHelper.ApplyMicaAlt(this);

        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        if (!WindowAffinityGuard.TrySetExcludeFromCapture(hwnd, true))
        {
            int err = Marshal.GetLastWin32Error();
            host.RecordCaptureExclusionFailure(nameof(SettingsWindow));
            host.Services.LogSink?.Write(
                LogLevel.Warning,
                nameof(SettingsWindow),
                $"WDA_EXCLUDEFROMCAPTURE failed for SettingsWindow (hwnd=0x{hwnd:X}, Win32={err}).");
        }
        else
        {
            host.ClearCaptureExclusionFailure(nameof(SettingsWindow));
        }

        double scale = WindowAffinityGuard.GetDpiScale(hwnd);
        int widthPx = (int)Math.Round(WindowWidthDip * scale);
        int heightPx = (int)Math.Round(WindowHeightDip * scale);
        var (monitorPx, _) = WindowAffinityGuard.GetMonitorBoundsForWindow(hwnd);
        int x = (int)Math.Round(monitorPx.MinX + (monitorPx.Width - widthPx) * 0.5);
        int y = (int)Math.Round(monitorPx.MinY + (monitorPx.Height - heightPx) * 0.5);
        _ = WindowAffinityGuard.MoveWindowPx(hwnd, x, y, widthPx, heightPx, topMost: false, activate: true);

        _viewModel.PropertyChanged += OnViewModelPropertyChanged;
        AppWindow.Closing += OnAppWindowClosing;
        MainNavView.SelectedItem = MainNavView.MenuItems[0];
        SyncAllControls();
    }

    private void OnAppWindowClosing(AppWindow sender, AppWindowClosingEventArgs args)
    {
        // The tray reuses this window. A closed WinUI Window cannot be activated again.
        args.Cancel = true;
        if (!SaveEnableButton.IsEnabled) return;
        sender.Hide();
        ResetDraft();
    }

    internal void CloseForShutdown()
    {
        AppWindow.Closing -= OnAppWindowClosing;
        Close();
    }

    /// <summary>Switches the left NavigationView to one of the 5 section keys.</summary>
    public void NavigateToSection(string sectionTag)
    {
        foreach (object item in MainNavView.MenuItems)
        {
            if (item is NavigationViewItem navItem && string.Equals(navItem.Tag as string, sectionTag, StringComparison.Ordinal))
            {
                MainNavView.SelectedItem = navItem;
                ShowSectionPanel(sectionTag);
                if (string.Equals(sectionTag, "hotkeys_doctor", StringComparison.Ordinal))
                {
                    _ = RefreshDoctorUiAsync();
                }
                break;
            }
        }
    }

    private void OnViewModelPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        DispatcherQueue.TryEnqueue(SyncCalibrationAndFooter);
    }

    private void SyncAllControls()
    {
        _syncing = true;
        try
        {
            BaseUrlTextBox.Text = _viewModel.ActiveBaseUrl;
            PrimaryModelTextBox.Text = _viewModel.ActiveModel;
            FallbackModelTextBox.Text = _viewModel.ActiveFallbackModel;
            CustomSpeechEndpointBox.Text = _viewModel.CustomSpeechEndpoint;
            CustomSpeechModelBox.Text = _viewModel.CustomSpeechModel;
            SpeechSourceCombo.SelectedIndex = _viewModel.SpeechSourceIndex;
            VoiceTransportCombo.SelectedIndex = _viewModel.VoiceTransportIndex;
            CoordinateOverrideCombo.SelectedIndex = _viewModel.CoordinateOverrideIndex;
            SpeakWhileExecutingSwitch.IsOn = _viewModel.SpeakWhileExecuting;
            HighRiskConfirmSwitch.IsOn = true;
            HighRiskConfirmSwitch.IsEnabled = false;
            StrictModeSwitch.IsOn = _viewModel.StrictMode;
            PrivatePointerSwitch.IsOn = _viewModel.PrivatePointer;
            KeepHistorySwitch.IsOn = _viewModel.KeepHistory;
            LongTermMemorySwitch.IsOn = _viewModel.LongTermMemory;
            MaxStepsNumberBox.Value = _viewModel.MaxSteps;
        }
        finally
        {
            _syncing = false;
        }

        SyncCalibrationAndFooter();
    }

    private void SyncCalibrationAndFooter()
    {
        VisionCalibrationText.Text = _viewModel.CalibrationDisplayLabel;
        ToolTipService.SetToolTip(VisionCalibrationCapsule, _viewModel.CalibrationTooltip);

        FooterStatusText.Text = !string.IsNullOrEmpty(_viewModel.SaveBanner)
            ? _viewModel.SaveBanner
            : "API 密钥仅使用 Windows DPAPI（CurrentUser）加密保存在本机，无明文回退。";
    }

    private void ShowSectionPanel(string tag)
    {
        OverviewPanel.Visibility = tag == "overview" ? Visibility.Visible : Visibility.Collapsed;
        VisionPanel.Visibility = tag == "vision" ? Visibility.Visible : Visibility.Collapsed;
        VoicePanel.Visibility = tag == "voice" ? Visibility.Visible : Visibility.Collapsed;
        HotkeysDoctorPanel.Visibility = tag == "hotkeys_doctor" ? Visibility.Visible : Visibility.Collapsed;
        AdvancedPanel.Visibility = tag == "advanced" ? Visibility.Visible : Visibility.Collapsed;
    }

    private void OnNavSelectionChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        _ = sender;
        if (args.SelectedItemContainer?.Tag is string tag)
        {
            _viewModel.SelectedSection = tag;
            ShowSectionPanel(tag);
            if (tag == "hotkeys_doctor" && _viewModel.DoctorChecks.Count == 0)
            {
                _ = RefreshDoctorUiAsync();
            }
        }
    }

    private void OnTextFieldChanged(object sender, TextChangedEventArgs e)
    {
        _ = e;
        if (_syncing)
        {
            return;
        }

        if (ReferenceEquals(sender, BaseUrlTextBox)) _viewModel.ActiveBaseUrl = BaseUrlTextBox.Text;
        else if (ReferenceEquals(sender, PrimaryModelTextBox)) _viewModel.ActiveModel = PrimaryModelTextBox.Text;
        else if (ReferenceEquals(sender, FallbackModelTextBox)) _viewModel.ActiveFallbackModel = FallbackModelTextBox.Text;
        else if (ReferenceEquals(sender, CustomSpeechEndpointBox)) _viewModel.CustomSpeechEndpoint = CustomSpeechEndpointBox.Text;
        else if (ReferenceEquals(sender, CustomSpeechModelBox)) _viewModel.CustomSpeechModel = CustomSpeechModelBox.Text;
    }

    private void OnPasswordChanged(object sender, RoutedEventArgs e)
    {
        _ = sender;
        _ = e;
        if (!_syncing)
        {
            _viewModel.PendingApiKey = ApiKeyPasswordBox.Password;
        }
    }

    private void OnSwitchToggled(object sender, RoutedEventArgs e)
    {
        _ = e;
        if (_syncing)
        {
            return;
        }

        if (ReferenceEquals(sender, StrictModeSwitch)) _viewModel.StrictMode = StrictModeSwitch.IsOn;
        else if (ReferenceEquals(sender, SpeakWhileExecutingSwitch)) _viewModel.SpeakWhileExecuting = SpeakWhileExecutingSwitch.IsOn;
        else if (ReferenceEquals(sender, PrivatePointerSwitch)) _viewModel.PrivatePointer = PrivatePointerSwitch.IsOn;
        else if (ReferenceEquals(sender, KeepHistorySwitch)) _viewModel.KeepHistory = KeepHistorySwitch.IsOn;
        else if (ReferenceEquals(sender, LongTermMemorySwitch)) _viewModel.LongTermMemory = LongTermMemorySwitch.IsOn;
    }

    private void OnVoiceComboChanged(object sender, SelectionChangedEventArgs e)
    {
        _ = e;
        if (_syncing)
        {
            return;
        }

        if (ReferenceEquals(sender, SpeechSourceCombo) && SpeechSourceCombo.SelectedIndex >= 0)
        {
            _viewModel.SpeechSourceIndex = SpeechSourceCombo.SelectedIndex;
        }
        else if (ReferenceEquals(sender, VoiceTransportCombo) && VoiceTransportCombo.SelectedIndex >= 0)
        {
            _viewModel.VoiceTransportIndex = VoiceTransportCombo.SelectedIndex;
        }
    }

    private void OnCoordinateOverrideChanged(object sender, SelectionChangedEventArgs e)
    {
        _ = sender;
        _ = e;
        if (!_syncing && CoordinateOverrideCombo.SelectedIndex >= 0)
        {
            _viewModel.CoordinateOverrideIndex = CoordinateOverrideCombo.SelectedIndex;
        }
    }

    private void OnMaxStepsChanged(NumberBox sender, NumberBoxValueChangedEventArgs args)
    {
        _ = sender;
        if (!_syncing && double.IsFinite(args.NewValue))
        {
            _viewModel.MaxSteps = (int)Math.Round(args.NewValue);
        }
    }

    private void OnRecalibrateClick(object sender, RoutedEventArgs e)
    {
        _ = sender;
        _ = e;
        _viewModel.RequestRecalibrate();
    }

    private async void OnRefreshDoctorClick(object sender, RoutedEventArgs e)
    {
        _ = sender;
        _ = e;
        await RefreshDoctorUiAsync();
    }

    private async Task RefreshDoctorUiAsync()
    {
        await _viewModel.RefreshDoctorAsync();
        DoctorResultsHost.Children.Clear();
        foreach (var check in _viewModel.DoctorChecks)
        {
            string badge = check.Status switch
            {
                DoctorCheckStatus.Pass => "通过",
                DoctorCheckStatus.Warning => "提示",
                DoctorCheckStatus.Fail => "需处理",
                _ => "待检",
            };

            var card = new Border
            {
                CornerRadius = new CornerRadius(8),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(10),
                Child = new StackPanel
                {
                    Spacing = 4,
                    Children =
                    {
                        new TextBlock
                        {
                            Text = $"[{badge}] {check.Title} — {check.Summary}",
                            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                            FontSize = 12.5,
                            TextWrapping = TextWrapping.Wrap,
                        },
                        new TextBlock
                        {
                            Text = check.Detail,
                            FontSize = 11.5,
                            Opacity = 0.78,
                            TextWrapping = TextWrapping.Wrap,
                        },
                    },
                },
            };
            DoctorResultsHost.Children.Add(card);
        }
        DoctorSummaryText.Text = $"已完成 {_viewModel.DoctorChecks.Count} 项环境检查。";
    }

    private void OnResetClick(object sender, RoutedEventArgs e)
    {
        _ = sender;
        _ = e;
        ResetDraft();
    }

    private void ResetDraft()
    {
        ApiKeyPasswordBox.Password = string.Empty;
        _viewModel.ResetDraft();
        SyncAllControls();
    }

    private async void OnSaveEnableClick(object sender, RoutedEventArgs e)
    {
        _ = sender;
        _ = e;
        if (!SaveEnableButton.IsEnabled) return;
        SaveEnableButton.IsEnabled = ResetButton.IsEnabled = MainNavView.IsEnabled = false;
        try
        {
            await _viewModel.SaveAndEnableAsync();
            if (!_viewModel.HasUnsavedChanges)
            {
                _syncing = true;
                try { ApiKeyPasswordBox.Password = string.Empty; }
                finally { _syncing = false; }
            }
            SyncCalibrationAndFooter();
        }
        finally
        {
            SaveEnableButton.IsEnabled = ResetButton.IsEnabled = MainNavView.IsEnabled = true;
        }
    }
}
