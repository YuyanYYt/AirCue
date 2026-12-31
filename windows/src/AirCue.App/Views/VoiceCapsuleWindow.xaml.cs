using System.ComponentModel;
using System.Runtime.InteropServices;
using AirCue.App.Interop;
using AirCue.App.Services;
using AirCue.App.ViewModels;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Shapes;

namespace AirCue.App.Views;

/// <summary>
/// Surface #2: Bottom-center floating voice status capsule (<c>228x38 dip</c> / <c>356x40 dip</c>,
/// positioned <c>12 dip</c> above the taskbar with upward-stacked reply bubble &amp; HUD banner,
/// drag-snap, click-target avoidance, and <c>WDA_EXCLUDEFROMCAPTURE</c>).
/// </summary>
public sealed partial class VoiceCapsuleWindow : Window
{
    private readonly AirCueAppHost _host;
    private readonly VoiceCapsuleViewModel _viewModel;
    private readonly Rectangle[] _waveBars;
    private bool _isDragging;
    private double _dragStartX;
    private double _dragOffsetX;
    private readonly DispatcherTimer _replyTimer = new() { Interval = TimeSpan.FromSeconds(8) };
    private bool _taskWasActive;

    /// <summary>Initializes the Voice Capsule window.</summary>
    public VoiceCapsuleWindow(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        _host = host;
        _viewModel = new VoiceCapsuleViewModel(host);

        InitializeComponent();
        Title = "AirCue Voice Capsule";
        _waveBars = [WaveBar0, WaveBar1, WaveBar2, WaveBar3, WaveBar4, WaveBar5];

        AppThemeHelper.ApplyDesktopAcrylic(this, useBaseAcrylic: false);
        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        if (!WindowAffinityGuard.ApplyFloatingToolWindowStyles(hwnd, topMost: true, noActivate: true, excludeFromCapture: true))
        {
            int err = Marshal.GetLastWin32Error();
            _host.RecordCaptureExclusionFailure(nameof(VoiceCapsuleWindow));
            _host.Services.LogSink?.Write(
                LogLevel.Warning,
                nameof(VoiceCapsuleWindow),
                $"WDA_EXCLUDEFROMCAPTURE failed during init (hwnd=0x{hwnd:X}, Win32={err}).");
        }
        else
        {
            _host.ClearCaptureExclusionFailure(nameof(VoiceCapsuleWindow));
        }

        _viewModel.PropertyChanged += OnViewModelPropertyChanged;
        _replyTimer.Tick += (_, _) =>
        {
            _replyTimer.Stop();
            _viewModel.ReplyBubbleText = string.Empty;
        };
        _host.PromptFeedbackChanged += OnTaskFeedback;
        Closed += (_, _) =>
        {
            _replyTimer.Stop();
            _host.PromptFeedbackChanged -= OnTaskFeedback;
        };
        SyncVisuals();
    }

    private void OnTaskFeedback(object? sender, EventArgs args)
    {
        if (_host.TaskActive)
        {
            _replyTimer.Stop();
            _viewModel.ReplyBubbleText = string.Empty;
        }
        else if (_taskWasActive)
        {
            _viewModel.ReplyBubbleText = TextRedaction.Compact(_host.PromptFeedback, 32);
            _replyTimer.Start();
        }
        _taskWasActive = _host.TaskActive;
    }

    /// <summary>Associated ViewModel for live transcript, backlog, and HUD updates.</summary>
    public VoiceCapsuleViewModel ViewModel => _viewModel;

    /// <summary>Displays and positions the capsule <c>12 dip</c> above the taskbar.</summary>
    public void ShowAnchored(ScreenPoint? avoidClickTargetPx = null)
    {
        _viewModel.AvoidTargetPx = avoidClickTargetPx;
        Reposition();
        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        if (!WindowAffinityGuard.TrySetExcludeFromCapture(hwnd, true))
        {
            int err = Marshal.GetLastWin32Error();
            _host.RecordCaptureExclusionFailure(nameof(VoiceCapsuleWindow));
            _host.Services.LogSink?.Write(
                LogLevel.Warning,
                nameof(VoiceCapsuleWindow),
                $"WDA_EXCLUDEFROMCAPTURE failed in ShowAnchored (hwnd=0x{hwnd:X}, Win32={err}).");
        }
        else
        {
            _host.ClearCaptureExclusionFailure(nameof(VoiceCapsuleWindow));
        }
        _ = WindowAffinityGuard.SetWindowVisible(hwnd, true, activate: false);
    }

    /// <summary>Recomputes capsule placement honoring drag-snap edge and active click targets.</summary>
    public void Reposition()
    {
        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        double scale = WindowAffinityGuard.GetDpiScale(hwnd);

        double stackExtraDip = (_viewModel.HasReplyBubble ? 56.0 : 0.0) + (_viewModel.HasHudBanner ? 34.0 : 0.0);
        double widthDip = _viewModel.CapsuleWidthDip;
        double heightDip = _viewModel.CapsuleHeightDip + stackExtraDip;

        int widthPx = (int)Math.Round(widthDip * scale);
        int heightPx = (int)Math.Round(heightDip * scale);
        var (_, workAreaPx) = WindowAffinityGuard.GetMonitorBoundsForWindow(hwnd);
        var origin = OverlayPlacement.ComputeCapsuleOriginPx(
            workAreaPx,
            widthPx,
            heightPx,
            scale,
            _viewModel.SnapEdge,
            _viewModel.AvoidTargetPx);

        _ = WindowAffinityGuard.MoveWindowPx(hwnd, (int)origin.X, (int)origin.Y, widthPx, heightPx, topMost: true, activate: false);
    }

    private void OnViewModelPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        DispatcherQueue.TryEnqueue(() =>
        {
            SyncVisuals();
            Reposition();
        });
    }

    private void SyncVisuals()
    {
        CapsulePillBorder.Width = _viewModel.CapsuleWidthDip;
        CapsulePillBorder.Height = _viewModel.CapsuleHeightDip;

        TranscriptTailText.Text = string.IsNullOrEmpty(_viewModel.TranscriptTail)
            ? $"AirCue · {_viewModel.StatusLabel}"
            : _viewModel.TranscriptTail;

        BacklogBadgeBorder.Visibility = _viewModel.HasBacklog ? Visibility.Visible : Visibility.Collapsed;
        BacklogBadgeText.Text = _viewModel.BacklogBadgeText;

        ReplyBubbleBorder.Visibility = _viewModel.HasReplyBubble ? Visibility.Visible : Visibility.Collapsed;
        ReplyBubbleText.Text = _viewModel.ReplyBubbleText;

        HudBannerBorder.Visibility = _viewModel.HasHudBanner ? Visibility.Visible : Visibility.Collapsed;
        HudBannerText.Text = _viewModel.HudBannerText;

        var levels = _viewModel.WaveformLevels;
        bool reduceMotion = AppThemeHelper.ReduceMotion;
        for (int i = 0; i < _waveBars.Length; i++)
        {
            double amp = reduceMotion ? 0.45 : (i < levels.Length ? levels[i] : 0.2);
            _waveBars[i].Height = Math.Max(4.0, Math.Round(amp * 16.0));
        }
    }

    private void OnCapsulePointerPressed(object sender, PointerRoutedEventArgs e)
    {
        _isDragging = true;
        _dragStartX = e.GetCurrentPoint(RootGrid).Position.X;
        _dragOffsetX = 0;
        CapsulePillBorder.CapturePointer(e.Pointer);
    }

    private void OnCapsulePointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_isDragging)
        {
            return;
        }
        _dragOffsetX = e.GetCurrentPoint(RootGrid).Position.X - _dragStartX;
    }

    private void OnCapsulePointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (!_isDragging)
        {
            return;
        }

        _isDragging = false;
        CapsulePillBorder.ReleasePointerCapture(e.Pointer);
        if (Math.Abs(_dragOffsetX) > 36)
        {
            double ratio = _dragOffsetX < 0 ? 0.15 : 0.85;
            _viewModel.SnapFromHorizontalRatio(ratio);
            Reposition();
        }
    }

    private void OnCapsuleTapped(object sender, TappedRoutedEventArgs e)
    {
        if (Math.Abs(_dragOffsetX) <= 6)
        {
            _viewModel.ToggleVoice();
        }
    }
}
