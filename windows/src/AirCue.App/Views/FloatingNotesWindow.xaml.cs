using System.ComponentModel;
using System.Runtime.InteropServices;
using AirCue.App.Interop;
using AirCue.App.Services;
using AirCue.App.ViewModels;
using AirCue.Core.Interfaces;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.ApplicationModel.DataTransfer;

namespace AirCue.App.Views;

/// <summary>
/// Surface #6: Desktop Acrylic floating notes window (<c>260x220 dip</c>).
/// Backed by SQLite <c>NoteRecord</c>, topmost by default, double-click collapses to header,
/// hidden from screenshots by default via <c>WDA_EXCLUDEFROMCAPTURE</c> with a <c>[👁]</c> toggle,
/// and warns/redacts pasted secrets.
/// </summary>
public sealed partial class FloatingNotesWindow : Window
{
    /// <summary>Expanded notes width in DIP.</summary>
    public const double NotesWidthDip = 260.0;
    /// <summary>Expanded notes height in DIP.</summary>
    public const double NotesHeightDip = 220.0;
    /// <summary>Collapsed header-only strip height in DIP.</summary>
    public const double CollapsedHeightDip = 36.0;

    private readonly AirCueAppHost _host;
    private readonly FloatingNotesViewModel _viewModel;
    private bool _isVisible;
    private bool _syncingText;

    /// <summary>Initializes the floating notes window.</summary>
    public FloatingNotesWindow(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        _host = host;
        _viewModel = new FloatingNotesViewModel(host);

        InitializeComponent();
        Title = "AirCue 桌面便签";
        AppThemeHelper.ApplyDesktopAcrylic(this, useBaseAcrylic: true);

        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        // Capture-hidden by default (WDA_EXCLUDEFROMCAPTURE).
        if (!WindowAffinityGuard.ApplyFloatingToolWindowStyles(hwnd, topMost: true, noActivate: false, excludeFromCapture: true))
        {
            int err = Marshal.GetLastWin32Error();
            _host.RecordCaptureExclusionFailure(nameof(FloatingNotesWindow));
            _host.Services.LogSink?.Write(
                LogLevel.Warning,
                nameof(FloatingNotesWindow),
                $"WDA_EXCLUDEFROMCAPTURE failed during init (hwnd=0x{hwnd:X}, Win32={err}).");
        }
        else
        {
            _host.ClearCaptureExclusionFailure(nameof(FloatingNotesWindow));
        }

        _viewModel.PropertyChanged += OnViewModelPropertyChanged;
    }

    /// <summary>Toggles floating note visibility and loads persisted notes from SQLite.</summary>
    public void ToggleVisibility()
    {
        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        if (_isVisible)
        {
            _isVisible = false;
            _ = WindowAffinityGuard.SetWindowVisible(hwnd, false, activate: false);
            return;
        }

        _isVisible = true;
        ResizeWindow();
        ApplyCaptureExclusion(hwnd, _viewModel.HideFromCapture, "ToggleVisibility");
        Activate();
        _ = LoadNotesSafeAsync();
    }

    private void ApplyCaptureExclusion(nint hwnd, bool excludeFromCapture, string context)
    {
        if (!WindowAffinityGuard.TrySetExcludeFromCapture(hwnd, excludeFromCapture))
        {
            int err = Marshal.GetLastWin32Error();
            if (excludeFromCapture)
            {
                _host.RecordCaptureExclusionFailure(nameof(FloatingNotesWindow));
            }
            _host.Services.LogSink?.Write(
                LogLevel.Warning,
                nameof(FloatingNotesWindow),
                $"WDA_EXCLUDEFROMCAPTURE({excludeFromCapture}) failed in {context} (hwnd=0x{hwnd:X}, Win32={err}).");
        }
        else if (excludeFromCapture)
        {
            _host.ClearCaptureExclusionFailure(nameof(FloatingNotesWindow));
        }
    }

    private async Task LoadNotesSafeAsync()
    {
        try
        {
            await _viewModel.LoadAsync();
            SyncControls();
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException)
        {
            StatusText.Text = "读取便签失败。";
        }
    }

    private void ResizeWindow()
    {
        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        double scale = WindowAffinityGuard.GetDpiScale(hwnd);
        int widthPx = (int)Math.Round(NotesWidthDip * scale);
        int heightPx = (int)Math.Round((_viewModel.IsCollapsed ? CollapsedHeightDip : NotesHeightDip) * scale);
        var (_, workAreaPx) = WindowAffinityGuard.GetMonitorBoundsForWindow(hwnd);

        int x = (int)Math.Round(workAreaPx.MaxX - widthPx - 20 * scale);
        int y = (int)Math.Round(workAreaPx.MinY + 80 * scale);
        _ = WindowAffinityGuard.MoveWindowPx(hwnd, x, y, widthPx, heightPx, topMost: _viewModel.IsTopMost, activate: false);
    }

    private void OnViewModelPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        DispatcherQueue.TryEnqueue(SyncControls);
    }

    private void SyncControls()
    {
        _syncingText = true;
        try
        {
            if (!string.Equals(NoteEditorBox.Text, _viewModel.NoteText, StringComparison.Ordinal))
            {
                NoteEditorBox.Text = _viewModel.NoteText;
            }
        }
        finally
        {
            _syncingText = false;
        }

        var bodyVisibility = _viewModel.IsCollapsed ? Visibility.Collapsed : Visibility.Visible;
        NoteEditorBox.Visibility = bodyVisibility;
        FooterRow.Visibility = bodyVisibility;
        SecretWarningBar.IsOpen = !_viewModel.IsCollapsed && _viewModel.HasSecretWarning;

        CaptureVisibilityToggle.IsChecked = _viewModel.HideFromCapture;
        CaptureVisibilityIcon.Glyph = _viewModel.CaptureVisibilityGlyph;
        ToolTipService.SetToolTip(CaptureVisibilityToggle, _viewModel.CaptureVisibilityTooltip);
        TopMostToggle.IsChecked = _viewModel.IsTopMost;

        StatusText.Text = !string.IsNullOrEmpty(_viewModel.StatusMessage)
            ? _viewModel.StatusMessage
            : (_viewModel.HideFromCapture ? "SQLite · 已隐身" : "SQLite · AI 可见");
    }

    private void OnHeaderDoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        _viewModel.IsCollapsed = !_viewModel.IsCollapsed;
        ResizeWindow();
        SyncControls();
    }

    private void OnCaptureVisibilityClick(object sender, RoutedEventArgs e)
    {
        _viewModel.HideFromCapture = CaptureVisibilityToggle.IsChecked == true;
        nint hwnd = WindowAffinityGuard.GetHwnd(this);
        ApplyCaptureExclusion(hwnd, _viewModel.HideFromCapture, "OnCaptureVisibilityClick");
        SyncControls();
    }

    private void OnTopMostClick(object sender, RoutedEventArgs e)
    {
        _viewModel.IsTopMost = TopMostToggle.IsChecked == true;
        _ = WindowAffinityGuard.SetTopMost(WindowAffinityGuard.GetHwnd(this), _viewModel.IsTopMost);
    }

    private void OnNoteTextChanged(object sender, TextChangedEventArgs e)
    {
        if (_syncingText)
        {
            return;
        }

        _viewModel.NoteText = NoteEditorBox.Text;
    }

    private async void OnNotePaste(object sender, TextControlPasteEventArgs e)
    {
        _ = sender;
        _ = e;
        var data = Clipboard.GetContent();
        if (data.Contains(StandardDataFormats.Text))
        {
            string text = await data.GetTextAsync();
            if (_viewModel.HandlePastedText(text))
            {
                SyncControls();
            }
        }
    }

    private void OnRedactSecretsClick(object sender, RoutedEventArgs e)
    {
        if (_viewModel.RedactSecretsNow())
        {
            SyncControls();
        }
    }

    private async void OnSaveClick(object sender, RoutedEventArgs e)
    {
        await _viewModel.SaveCurrentAsync();
        SyncControls();
    }

    private async void OnNewNoteClick(object sender, RoutedEventArgs e)
    {
        await _viewModel.CreateNewNoteAsync();
        SyncControls();
    }
}
