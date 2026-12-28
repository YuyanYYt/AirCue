using System.Runtime.InteropServices;
using AirCue.App.Interop;
using AirCue.App.Services;
using AirCue.App.ViewModels;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using Windows.UI.Core;

namespace AirCue.App.Views;

/// <summary>
/// Surface #4: Centered Acrylic risk confirmation modal (<c>428 dip</c> wide).
/// High-risk verdicts default focus to Cancel (<c>Esc</c>) and require <c>Ctrl+Enter</c>
/// to approve — plain <c>Enter</c> is strictly blocked from approving high-risk actions.
/// </summary>
public sealed partial class RiskConfirmDialog : Window
{
    /// <summary>Logical modal width in DIP.</summary>
    public const double DialogWidthDip = 428.0;
    /// <summary>Logical modal height in DIP.</summary>
    public const double DialogHeightDip = 486.0;
    private const double PreviewWidthDip = 388.0;
    private const double PreviewHeightDip = 242.0;
    private const long ArmingDelayMs = 300;

    private readonly RiskConfirmViewModel _viewModel = new();
    private readonly ILogSink _log;
    private long _armedAfterTickMs;

    /// <summary>Raised when the user approves (<c>true</c>) or cancels (<c>false</c>).</summary>
    public event EventHandler<bool>? DecisionMade;

    /// <summary>Initializes the risk confirmation dialog.</summary>
    public RiskConfirmDialog(ILogSink? log = null)
    {
        _log = log ?? NullLogSink.Instance;
        InitializeComponent();
        Title = "AirCue 安全确认";
        AppThemeHelper.ApplyDesktopAcrylic(this, useBaseAcrylic: true);

        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        if (!WindowAffinityGuard.ApplyFloatingToolWindowStyles(hwnd, topMost: true, noActivate: false, excludeFromCapture: true))
        {
            int err = Marshal.GetLastWin32Error();
            _log.Write(
                LogLevel.Warning,
                nameof(RiskConfirmDialog),
                $"ApplyFloatingToolWindowStyles / WDA_EXCLUDEFROMCAPTURE failed during initialization (hwnd=0x{hwnd:X}, Win32={err}).");
        }

        Closed += OnWindowClosed;
        _viewModel.DecisionMade += (_, approved) =>
        {
            DecisionMade?.Invoke(this, approved);
            _ = WindowAffinityGuard.SetWindowVisible(WindowAffinityGuard.GetHwnd(this), false, activate: false);
        };
    }

    /// <summary>Displays the confirmation modal centered on the active display.</summary>
    public void Present(RiskConfirmRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        _viewModel.Request = request;

        RiskBadgeText.Text = _viewModel.RiskBadgeText;
        HeaderTitleText.Text = _viewModel.HeaderTitle;
        TargetAppText.Text = $"目标应用：{_viewModel.TargetAppName}";
        ActionDescText.Text = _viewModel.ActionDescription;
        ReasonText.Text = string.IsNullOrEmpty(_viewModel.ReasonCode)
            ? _viewModel.ReviewReason
            : $"{_viewModel.ReviewReason}（{_viewModel.ReasonCode}）";
        ApproveButton.Content = _viewModel.ApproveButtonText;
        KeyboardHintText.Text = _viewModel.KeyboardHint;

        string brushKey = _viewModel.Risk switch
        {
            RiskLevel.Low => "AirCueRiskLowBrush",
            RiskLevel.High => "AirCueRiskHighBrush",
            _ => "AirCueRiskMediumBrush",
        };
        if (Application.Current.Resources.TryGetValue(brushKey, out object? resource) && resource is Brush badgeBrush)
        {
            RiskBadgeBorder.Background = badgeBrush;
        }

        Style? accentStyle = Application.Current.Resources.TryGetValue("AccentButtonStyle", out object? accentObj) ? accentObj as Style : null;
        Style? defaultStyle = Application.Current.Resources.TryGetValue("DefaultButtonStyle", out object? defaultObj) ? defaultObj as Style : null;
        if (_viewModel.IsHighRisk || _viewModel.IsHardBlocked)
        {
            CancelButton.Style = accentStyle;
            ApproveButton.Style = defaultStyle;
            ApproveButton.IsEnabled = !_viewModel.IsHardBlocked;
        }
        else
        {
            CancelButton.Style = defaultStyle;
            ApproveButton.Style = accentStyle;
            ApproveButton.IsEnabled = true;
        }

        UpdateCrosshair();

        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        double scale = WindowAffinityGuard.GetDpiScale(hwnd);
        int widthPx = (int)Math.Round(DialogWidthDip * scale);
        int heightPx = (int)Math.Round(DialogHeightDip * scale);
        var (monitorPx, _) = WindowAffinityGuard.GetActiveMonitorBounds();
        int x = (int)Math.Round(monitorPx.MinX + (monitorPx.Width - widthPx) * 0.5);
        int y = (int)Math.Round(monitorPx.MinY + (monitorPx.Height - heightPx) * 0.5);

        _ = WindowAffinityGuard.MoveWindowPx(hwnd, x, y, widthPx, heightPx, topMost: true, activate: true);
        if (!WindowAffinityGuard.TrySetExcludeFromCapture(hwnd, true))
        {
            int err = Marshal.GetLastWin32Error();
            _log.Write(
                LogLevel.Warning,
                nameof(RiskConfirmDialog),
                $"WDA_EXCLUDEFROMCAPTURE failed in Present (hwnd=0x{hwnd:X}, Win32={err}).");
        }
        _armedAfterTickMs = Environment.TickCount64 + ArmingDelayMs;
        Activate();

        // CRITICAL SAFETY INVARIANT: High-risk and hard-blocked dialogs default focus strictly to Cancel (Esc).
        if (_viewModel.IsHighRisk || _viewModel.IsHardBlocked)
        {
            _ = CancelButton.Focus(FocusState.Programmatic);
        }
        else
        {
            _ = ApproveButton.Focus(FocusState.Programmatic);
        }
    }

    private void UpdateCrosshair()
    {
        if (!_viewModel.HasCrosshair)
        {
            CrosshairCanvas.Visibility = Visibility.Collapsed;
            PreviewPlaceholderText.Text = "当前操作无屏幕坐标（快捷键/文本/命令）";
            return;
        }

        CrosshairCanvas.Visibility = Visibility.Visible;
        PreviewPlaceholderText.Text = "16:10 目标位置预览";
        double px = Math.Clamp(_viewModel.CrosshairNormX * PreviewWidthDip, 0.0, PreviewWidthDip);
        double py = Math.Clamp(_viewModel.CrosshairNormY * PreviewHeightDip, 0.0, PreviewHeightDip);

        CrosshairVertical.X1 = px;
        CrosshairVertical.X2 = px;
        CrosshairHorizontal.Y1 = py;
        CrosshairHorizontal.Y2 = py;
        Canvas.SetLeft(CrosshairRing, px - CrosshairRing.Width * 0.5);
        Canvas.SetTop(CrosshairRing, py - CrosshairRing.Height * 0.5);
    }

    private bool IsArmed => Environment.TickCount64 >= _armedAfterTickMs;

    private static bool IsKeyDown(VirtualKey key) =>
        (InputKeyboardSource.GetKeyStateForCurrentThread(key) & CoreVirtualKeyStates.Down) == CoreVirtualKeyStates.Down;

    private void OnWindowClosed(object sender, WindowEventArgs args)
    {
        _ = sender;
        _ = args;
        _viewModel.Cancel();
    }

    private void OnDialogPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Escape)
        {
            e.Handled = true;
            _viewModel.Cancel();
            return;
        }

        if (e.Key == VirtualKey.Space)
        {
            // Block Spacebar activation of ApproveButton on High-risk / hard-blocked dialogs; allow Space on CancelButton.
            bool cancelFocused = DialogRoot.XamlRoot is { } xamlRoot
                && ReferenceEquals(FocusManager.GetFocusedElement(xamlRoot), CancelButton);
            if ((_viewModel.IsHighRisk || _viewModel.IsHardBlocked) && !cancelFocused)
            {
                e.Handled = true;
                KeyboardHintText.Text = _viewModel.IsHardBlocked
                    ? "该操作已被安全策略硬性拦截，无法批准，请按 Esc 取消。"
                    : "已拦截空格键误触：高风险操作请显式点击「批准执行」或按 Ctrl+Enter，或按 Esc 取消。";
                _ = CancelButton.Focus(FocusState.Programmatic);
            }
            return;
        }

        if (e.Key == VirtualKey.Enter)
        {
            e.Handled = true;

            // Reject auto-repeat Enter and enforce arming delay after Present().
            if (e.KeyStatus.WasKeyDown || !IsArmed)
            {
                KeyboardHintText.Text = !IsArmed
                    ? "确认窗口刚出现，请稍候确认目标后再操作，或按 Esc 取消。"
                    : "已拦截长按重复 Enter：请松开后重新操作，或按 Esc 取消。";
                return;
            }

            // Require Ctrl down AND Alt up so AltGr (LCtrl+RAlt) cannot satisfy Ctrl+Enter.
            bool ctrlDown = IsKeyDown(VirtualKey.Control);
            bool altDown = IsKeyDown(VirtualKey.Menu) || IsKeyDown(VirtualKey.LeftMenu) || IsKeyDown(VirtualKey.RightMenu);
            bool effectiveCtrlOnly = ctrlDown && !altDown;

            if (!_viewModel.TryApproveFromKey(effectiveCtrlOnly))
            {
                KeyboardHintText.Text = _viewModel.IsHardBlocked
                    ? "该操作已被安全策略硬性拦截，无法批准，请按 Esc 取消。"
                    : "已拦截纯 Enter / AltGr+Enter：高风险操作必须同时按 Ctrl+Enter 才能批准，或按 Esc 取消。";
                _ = CancelButton.Focus(FocusState.Programmatic);
            }
        }
    }

    private void OnCancelClick(object sender, RoutedEventArgs e) => _viewModel.Cancel();

    private void OnApproveClick(object sender, RoutedEventArgs e)
    {
        if (!IsArmed)
        {
            KeyboardHintText.Text = "确认窗口刚出现，请稍候确认目标后再点击批准，或按 Esc 取消。";
            return;
        }
        _viewModel.Approve();
    }
}
