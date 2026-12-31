using System.Runtime.InteropServices;
using AirCue.App.Interop;
using AirCue.App.Services;
using AirCue.App.Views;
using AirCue.Core.Domain;
using AirCue.Core.Engine;
using AirCue.Core.Interfaces;

namespace AirCue.App;

/// <summary>
/// Manages the Windows system tray icon (<c>Shell_NotifyIconW</c>), global hotkey dispatch
/// (<c>Ctrl+Alt+Space</c>), right-click context menu, and lifecycle of all 8 Fluent Design 2 surfaces.
/// </summary>
public sealed partial class MainTrayController : IDisposable
{
    private const string TrayWindowClassName = "AirCue.TrayMessageWindow";
    private const uint TrayIconId = 0x1001u;
    private const uint WmNull = 0x0000u;
    private const uint WmAppTrayCallback = 0x8000u + 0x101u;
    private const uint WmLButtonUp = 0x0202u;
    private const uint WmRButtonUp = 0x0205u;
    private const uint WmContextMenu = 0x007Bu;
    private const uint WmHotkey = 0x0312u;
    private const uint WmCommand = 0x0111u;
    private const uint NimAdd = 0x00000000u;
    private const uint NimModify = 0x00000001u;
    private const uint NimDelete = 0x00000002u;
    private const uint NifMessage = 0x00000001u;
    private const uint NifIcon = 0x00000002u;
    private const uint NifTip = 0x00000004u;
    private const uint MfString = 0x00000000u;
    private const uint MfSeparator = 0x00000800u;
    private const uint MfChecked = 0x00000008u;
    private const uint TpmReturnCmd = 0x0100u;
    private const uint TpmRightButton = 0x0002u;
    private const uint ModAlt = 0x0001u;
    private const uint ModControl = 0x0002u;
    private const uint ModNoRepeat = 0x4000u;
    private const uint VkSpace = 0x20u;
    private const int HotkeyCommandPaletteId = 0x2001;
    private const uint IdiApplication = 32512u;

    private const uint MenuOpenQuickPanel = 101;
    private const uint MenuToggleVoice = 102;
    private const uint MenuCommandPalette = 103;
    private const uint MenuToggleGuideMode = 104;
    private const uint MenuToggleNotes = 105;
    private const uint MenuClearAnnotations = 106;
    private const uint MenuOpenSettings = 107;
    private const uint MenuOpenDoctor = 108;
    private const uint MenuExit = 109;
    private const uint MenuStopTask = 110;

    private readonly AirCueAppHost _host;
    private readonly WndProcDelegate _wndProc;
    private nint _messageHwnd;
    private bool _trayAdded;
    private bool _hotkeyRegistered;
    private uint _wmTaskbarCreated;
    private bool _disposed;

    // 8 Fluent Design 2 surfaces coordinated by this controller
    private QuickPanelWindow? _quickPanel;
    private VoiceCapsuleWindow? _voiceCapsule;
    private CommandPaletteWindow? _commandPalette;
    private RiskConfirmDialog? _riskDialog;
    private readonly Microsoft.UI.Dispatching.DispatcherQueue _dispatcher =
        Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread();
    private TaskCompletionSource<bool>? _pendingApproval;
    private AirCue.Platform.Windows.Overlay.Direct2DOverlayHost? _overlayHost;
    private FloatingNotesWindow? _notesWindow;
    private SettingsWindow? _settingsWindow;
    private OnboardingWindow? _onboardingWindow;

    /// <summary>Raised when the user approves (<c>true</c>) or cancels (<c>false</c>) the active risk dialog.</summary>
    public event EventHandler<bool>? RiskDecisionMade;

    /// <summary>Initializes the tray controller bound to <paramref name="host"/>.</summary>
    public MainTrayController(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        _host = host;
        _wndProc = HandleTrayWindowMessage;

        _host.UiStateChanged += (_, state) => UpdateTrayTooltip(state);
        _host.ToggleNotesRequested += (_, _) => ToggleNotesWindow();
        _host.OpenSettingsRequested += (_, _) => ShowSettingsWindow();
        _host.RiskConfirmRequested += (_, req) => ShowRiskConfirmDialog(req);
        _host.RunDoctorRequested += (_, _) => ShowSettingsWindow("hotkeys_doctor");
        _host.AnnotationAdded += OnHostAnnotationAdded;
        _host.ClearAnnotationsRequested += OnHostClearAnnotationsRequested;
    }

    private void OnHostAnnotationAdded(object? sender, AnnotationItem item)
    {
        _ = sender;
        if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041))
        {
            _overlayHost?.AddAnnotation(item);
        }
    }

    private void OnHostClearAnnotationsRequested(object? sender, EventArgs e)
    {
        _ = sender;
        _ = e;
        if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041))
        {
            _overlayHost?.ClearAnnotations();
        }
    }

    /// <summary>Registers the tray message window, icon, global hotkey, and Direct2D overlay host.</summary>
    public void Initialize()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);

        if (!OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041))
        {
            return;
        }

        _overlayHost = new AirCue.Platform.Windows.Overlay.Direct2DOverlayHost(log: _host.Services.LogSink);
        _overlayHost.Start();
        if (!_overlayHost.IsExcludedFromCapture)
        {
            _host.RecordCaptureExclusionFailure(nameof(AirCue.Platform.Windows.Overlay.Direct2DOverlayHost));
        }

        _wmTaskbarCreated = RegisterWindowMessageW("TaskbarCreated");
        CreateMessageWindow();
        AddTrayIcon();
        RegisterGlobalHotkeys();
        ShowVoiceCapsule();
    }

    /// <summary>Toggles the bottom-right Acrylic <see cref="QuickPanelWindow"/> (<c>380x468 dip</c>).</summary>
    public void ToggleQuickPanel()
    {
        _quickPanel ??= new QuickPanelWindow(_host, this);
        _quickPanel.ToggleAtBottomRight();
    }

    /// <summary>Shows the bottom-center <see cref="VoiceCapsuleWindow"/> (<c>12 dip</c> above taskbar).</summary>
    public void ShowVoiceCapsule()
    {
        _voiceCapsule ??= new VoiceCapsuleWindow(_host);
        _voiceCapsule.ShowAnchored();
    }

    /// <summary>
    /// Opens <see cref="CommandPaletteWindow"/> (<c>520x52 dip</c>, 28% screen height),
    /// capturing the prior foreground <c>HWND</c> so Esc restores exact user focus.
    /// </summary>
    public void ShowCommandPalette()
    {
        _commandPalette ??= new CommandPaletteWindow(_host);
        nint selfHwnd = WindowAffinityGuard.GetHwnd(_commandPalette);
        nint priorHwnd = WindowAffinityGuard.CaptureForegroundWindow(selfHwnd);
        _commandPalette.ShowCentered(priorHwnd);
    }

    /// <summary>Displays the centered Acrylic <see cref="RiskConfirmDialog"/> (<c>428 dip</c>).</summary>
    public void ShowRiskConfirmDialog(RiskConfirmRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        if (_riskDialog is null)
        {
            _riskDialog = new RiskConfirmDialog(_host.Services.LogSink);
            _riskDialog.DecisionMade += OnRiskDialogDecisionMade;
            _riskDialog.Closed += OnRiskDialogClosed;
        }
        _riskDialog.Present(request);
    }

    internal async Task<bool> RequestApprovalAsync(ReviewCard card, CancellationToken ct)
    {
        if (card.HardBlocked || ct.IsCancellationRequested) return false;
        var pending = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!_dispatcher.TryEnqueue(() =>
        {
            if (_disposed || ct.IsCancellationRequested || _pendingApproval is not null)
            {
                pending.TrySetResult(false);
                return;
            }
            _pendingApproval = pending;
            try
            {
                var review = new ReviewResult { Decision = ReviewDecision.Confirm, Risk = card.Risk, Reason = card.Reason };
                _host.RequestRiskConfirmation(new RiskConfirmRequest(card.Action, review, card.AppTitle, card.Detail, card.Point));
            }
            catch (Exception ex) when (ex is not OutOfMemoryException)
            {
                _pendingApproval = null;
                pending.TrySetResult(false);
            }
        })) return false;

        try { return await pending.Task.WaitAsync(ct).ConfigureAwait(false); }
        finally
        {
            _dispatcher.TryEnqueue(() =>
            {
                if (_pendingApproval != pending) return;
                _pendingApproval = null;
                _riskDialog?.Close();
            });
        }
    }

    private void OnRiskDialogDecisionMade(object? sender, bool approved)
    {
        _ = sender;
        if (_disposed)
        {
            return;
        }

        _host.Services.LogSink?.Write(
            LogLevel.Information,
            nameof(MainTrayController),
            approved ? "Risk confirmation approved by user." : "Risk confirmation canceled by user.");

        if (!approved)
        {
            _host.SetUiState(AssistantUiState.Paused);
        }

        _pendingApproval?.TrySetResult(approved);
        _pendingApproval = null;
        RiskDecisionMade?.Invoke(this, approved);
    }

    private void OnRiskDialogClosed(object sender, Microsoft.UI.Xaml.WindowEventArgs args)
    {
        _ = args;
        if (sender is RiskConfirmDialog dialog)
        {
            dialog.DecisionMade -= OnRiskDialogDecisionMade;
            dialog.Closed -= OnRiskDialogClosed;
            if (ReferenceEquals(_riskDialog, dialog))
            {
                _riskDialog = null;
            }
        }
    }

    /// <summary>Toggles the SQLite-backed <see cref="FloatingNotesWindow"/> (<c>260x220 dip</c>).</summary>
    public void ToggleNotesWindow()
    {
        _notesWindow ??= new FloatingNotesWindow(_host);
        _notesWindow.ToggleVisibility();
    }

    /// <summary>Opens the independent Mica Alt <see cref="SettingsWindow"/> (<c>880x620 dip</c>).</summary>
    public void ShowSettingsWindow(string? initialSection = null)
    {
        _settingsWindow ??= new SettingsWindow(_host);
        if (!string.IsNullOrEmpty(initialSection))
        {
            _settingsWindow.NavigateToSection(initialSection);
        }
        _settingsWindow.Activate();
    }

    /// <summary>Displays the 3-step onboarding &amp; 5-check Windows Doctor window.</summary>
    public void ShowOnboardingWindow()
    {
        _onboardingWindow ??= new OnboardingWindow(_host);
        _onboardingWindow.Activate();
    }

    /// <summary>Displays the right-click context menu anchored to the pointer.</summary>
    public void ShowContextMenu()
    {
        if (!OperatingSystem.IsWindows() || _messageHwnd == nint.Zero)
        {
            return;
        }

        nint menu = CreatePopupMenu();
        if (menu == nint.Zero)
        {
            return;
        }

        try
        {
            uint guideFlags = MfString | (_host.CurrentPreferences.GuideMode ? MfChecked : 0u);
            _ = AppendMenuW(menu, MfString, MenuOpenQuickPanel, "打开快捷面板");
            if (_host.TaskActive) _ = AppendMenuW(menu, MfString, MenuStopTask, "停止当前任务");
            _ = AppendMenuW(menu, MfString, MenuToggleVoice, _host.UiState == AssistantUiState.Listening ? "停止聆听" : "开始语音聆听");
            _ = AppendMenuW(menu, MfString, MenuCommandPalette, "呼出指令条\tCtrl+Alt+Space");
            _ = AppendMenuW(menu, MfSeparator, 0, string.Empty);
            _ = AppendMenuW(menu, guideFlags, MenuToggleGuideMode, "只标不点模式 (Guide Mode)");
            _ = AppendMenuW(menu, MfString, MenuToggleNotes, "桌面浮动便签");
            _ = AppendMenuW(menu, MfString, MenuClearAnnotations, "清除屏幕标注");
            _ = AppendMenuW(menu, MfSeparator, 0, string.Empty);
            _ = AppendMenuW(menu, MfString, MenuOpenDoctor, "环境自检 (Doctor)");
            _ = AppendMenuW(menu, MfString, MenuOpenSettings, "设置…");
            _ = AppendMenuW(menu, MfSeparator, 0, string.Empty);
            _ = AppendMenuW(menu, MfString, MenuExit, "退出 AirCue");

            _ = GetCursorPos(out var pt);
            _ = SetForegroundWindow(_messageHwnd);
            uint selected = TrackPopupMenuEx(menu, TpmReturnCmd | TpmRightButton, pt.X, pt.Y, _messageHwnd, nint.Zero);
            // KB135788: post WM_NULL after TrackPopupMenuEx so the tray popup dismisses reliably on focus loss.
            _ = PostMessageW(_messageHwnd, WmNull, 0, 0);
            if (selected != 0)
            {
                ExecuteMenuCommand(selected);
            }
        }
        finally
        {
            _ = DestroyMenu(menu);
        }
    }

    private void ExecuteMenuCommand(uint cmdId)
    {
        switch (cmdId)
        {
            case MenuOpenQuickPanel:
                ToggleQuickPanel();
                break;
            case MenuStopTask:
                _host.RequestStop();
                break;
            case MenuToggleVoice:
                _host.RequestVoiceToggle();
                break;
            case MenuCommandPalette:
                ShowCommandPalette();
                break;
            case MenuToggleGuideMode:
            {
                bool next = !_host.CurrentPreferences.GuideMode;
                _host.UpdatePreferences(_host.CurrentPreferences with { GuideMode = next });
                _host.SetUiState(next ? AssistantUiState.GuideOnly : AssistantUiState.Idle);
                break;
            }
            case MenuToggleNotes:
                ToggleNotesWindow();
                break;
            case MenuClearAnnotations:
                _host.RequestClearAnnotations();
                break;
            case MenuOpenDoctor:
                ShowSettingsWindow("hotkeys_doctor");
                break;
            case MenuOpenSettings:
                ShowSettingsWindow();
                break;
            case MenuExit:
                Dispose();
                (Microsoft.UI.Xaml.Application.Current as App)?.ShutdownServices();
                Microsoft.UI.Xaml.Application.Current.Exit();
                break;
        }
    }

    private void CreateMessageWindow()
    {
        var wc = new WNDCLASSEXW
        {
            cbSize = (uint)Marshal.SizeOf<WNDCLASSEXW>(),
            lpfnWndProc = Marshal.GetFunctionPointerForDelegate(_wndProc),
            hInstance = GetModuleHandleW(null),
            lpszClassName = Marshal.StringToHGlobalUni(TrayWindowClassName),
        };

        try
        {
            _ = RegisterClassExW(ref wc);
        }
        finally
        {
            Marshal.FreeHGlobal(wc.lpszClassName);
        }

        _messageHwnd = CreateWindowExW(
            0,
            TrayWindowClassName,
            "AirCue Tray Host",
            0,
            0,
            0,
            0,
            0,
            nint.Zero,
            nint.Zero,
            GetModuleHandleW(null),
            nint.Zero);
    }

    private void AddTrayIcon()
    {
        if (_messageHwnd == nint.Zero)
        {
            return;
        }

        var data = BuildNotifyIconData($"AirCue — {_host.UiState.GetBadgeText()}（Ctrl+Alt+Space 指令条）");
        _trayAdded = Shell_NotifyIconW(NimAdd, ref data);
    }

    private void UpdateTrayTooltip(AssistantUiState state)
    {
        if (!_trayAdded || _messageHwnd == nint.Zero)
        {
            return;
        }

        var data = BuildNotifyIconData($"AirCue — {state.GetBadgeText()}");
        _ = Shell_NotifyIconW(NimModify, ref data);
    }

    private unsafe NOTIFYICONDATAW BuildNotifyIconData(string tip)
    {
        var data = new NOTIFYICONDATAW
        {
            cbSize = (uint)sizeof(NOTIFYICONDATAW),
            hWnd = _messageHwnd,
            uID = TrayIconId,
            uFlags = NifMessage | NifIcon | NifTip,
            uCallbackMessage = WmAppTrayCallback,
            hIcon = LoadIconW(nint.Zero, new nint((long)IdiApplication)),
        };

        int maxCopy = Math.Min(tip.Length, 127);
        for (int i = 0; i < maxCopy; i++)
        {
            data.szTip[i] = tip[i];
        }
        data.szTip[maxCopy] = '\0';
        return data;
    }

    private void RegisterGlobalHotkeys()
    {
        if (_messageHwnd == nint.Zero)
        {
            return;
        }

        _hotkeyRegistered = RegisterHotKey(
            _messageHwnd,
            HotkeyCommandPaletteId,
            ModControl | ModAlt | ModNoRepeat,
            VkSpace);
        if (!_hotkeyRegistered)
        {
            _host.Services.LogSink?.Write(
                LogLevel.Warning,
                "Hotkeys",
                "Ctrl+Alt+Space could not be registered (possible conflict with another utility).");
        }
    }

    private nint HandleTrayWindowMessage(nint hwnd, uint msg, nuint wParam, nint lParam)
    {
        if (msg == _wmTaskbarCreated && _wmTaskbarCreated != 0)
        {
            AddTrayIcon();
            return 0;
        }

        if (msg == WmAppTrayCallback)
        {
            uint mouseMsg = (uint)(lParam.ToInt64() & 0xFFFF);
            if (mouseMsg == WmLButtonUp)
            {
                ToggleQuickPanel();
                return 0;
            }
            if (mouseMsg is WmRButtonUp or WmContextMenu)
            {
                ShowContextMenu();
                return 0;
            }
        }
        else if (msg == WmHotkey && (int)wParam == HotkeyCommandPaletteId)
        {
            ShowCommandPalette();
            return 0;
        }
        else if (msg == WmCommand)
        {
            ExecuteMenuCommand((uint)(wParam & 0xFFFF));
            return 0;
        }

        return DefWindowProcW(hwnd, msg, wParam, lParam);
    }

    /// <inheritdoc />
    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        _pendingApproval?.TrySetResult(false);
        _pendingApproval = null;

        if (_hotkeyRegistered && _messageHwnd != nint.Zero)
        {
            _ = UnregisterHotKey(_messageHwnd, HotkeyCommandPaletteId);
            _hotkeyRegistered = false;
        }

        if (_trayAdded && _messageHwnd != nint.Zero)
        {
            var data = BuildNotifyIconData(string.Empty);
            _ = Shell_NotifyIconW(NimDelete, ref data);
            _trayAdded = false;
        }

        _host.AnnotationAdded -= OnHostAnnotationAdded;
        _host.ClearAnnotationsRequested -= OnHostClearAnnotationsRequested;

        if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 19041))
        {
            _overlayHost?.Dispose();
        }
        _overlayHost = null;

        _quickPanel?.Close();
        _voiceCapsule?.Close();
        _commandPalette?.Close();
        _riskDialog?.Close();
        _notesWindow?.Close();
        _settingsWindow?.CloseForShutdown();
        _onboardingWindow?.Close();

        if (_messageHwnd != nint.Zero)
        {
            _ = DestroyWindow(_messageHwnd);
            _messageHwnd = nint.Zero;
        }
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate nint WndProcDelegate(nint hwnd, uint msg, nuint wParam, nint lParam);

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WNDCLASSEXW
    {
        public uint cbSize;
        public uint style;
        public nint lpfnWndProc;
        public int cbClsExtra;
        public int cbWndExtra;
        public nint hInstance;
        public nint hIcon;
        public nint hCursor;
        public nint hbrBackground;
        public nint lpszMenuName;
        public nint lpszClassName;
        public nint hIconSm;
    }

    // Full Win32 NOTIFYICONDATAW (Vista+ V3 layout) using fixed buffers for zero-warning LibraryImport.
    [StructLayout(LayoutKind.Sequential)]
    private unsafe struct NOTIFYICONDATAW
    {
        public uint cbSize;
        public nint hWnd;
        public uint uID;
        public uint uFlags;
        public uint uCallbackMessage;
        public nint hIcon;
        public fixed char szTip[128];
        public uint dwState;
        public uint dwStateMask;
        public fixed char szInfo[256];
        public uint uTimeoutOrVersion;
        public fixed char szInfoTitle[64];
        public uint dwInfoFlags;
        public Guid guidItem;
        public nint hBalloonIcon;
    }

    [LibraryImport("shell32.dll", EntryPoint = "Shell_NotifyIconW", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool Shell_NotifyIconW(uint dwMessage, ref NOTIFYICONDATAW lpData);

    [LibraryImport("user32.dll", EntryPoint = "RegisterWindowMessageW", StringMarshalling = StringMarshalling.Utf16)]
    private static partial uint RegisterWindowMessageW(string lpString);

    [LibraryImport("user32.dll", EntryPoint = "RegisterClassExW", SetLastError = true)]
    private static partial ushort RegisterClassExW(ref WNDCLASSEXW lpwcx);

    [LibraryImport("user32.dll", EntryPoint = "CreateWindowExW", StringMarshalling = StringMarshalling.Utf16, SetLastError = true)]
    private static partial nint CreateWindowExW(
        uint dwExStyle,
        string lpClassName,
        string lpWindowName,
        uint dwStyle,
        int x,
        int y,
        int nWidth,
        int nHeight,
        nint hWndParent,
        nint hMenu,
        nint hInstance,
        nint lpParam);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool DestroyWindow(nint hWnd);

    [LibraryImport("user32.dll", EntryPoint = "DefWindowProcW")]
    private static partial nint DefWindowProcW(nint hWnd, uint msg, nuint wParam, nint lParam);

    [LibraryImport("user32.dll", EntryPoint = "LoadIconW")]
    private static partial nint LoadIconW(nint hInstance, nint lpIconName);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool RegisterHotKey(nint hWnd, int id, uint fsModifiers, uint vk);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool UnregisterHotKey(nint hWnd, int id);

    [LibraryImport("user32.dll")]
    private static partial nint CreatePopupMenu();

    [LibraryImport("user32.dll", EntryPoint = "AppendMenuW", StringMarshalling = StringMarshalling.Utf16)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool AppendMenuW(nint hMenu, uint uFlags, nuint uIDNewItem, string lpNewItem);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool DestroyMenu(nint hMenu);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool GetCursorPos(out POINT lpPoint);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetForegroundWindow(nint hWnd);

    [LibraryImport("user32.dll")]
    private static partial uint TrackPopupMenuEx(nint hMenu, uint uFlags, int x, int y, nint hwnd, nint lptpm);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool PostMessageW(nint hWnd, uint msg, nuint wParam, nint lParam);

    [LibraryImport("kernel32.dll", EntryPoint = "GetModuleHandleW", StringMarshalling = StringMarshalling.Utf16)]
    private static partial nint GetModuleHandleW(string? lpModuleName);
}
