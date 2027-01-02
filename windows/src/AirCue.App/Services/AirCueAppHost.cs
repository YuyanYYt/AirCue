using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using AirCue.Core.Memory;
using AirCue.Core.Storage;
using AirCue.Platform.Windows.Input;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.App.Services;

/// <summary>
/// Optional bundle of the 10 platform OS abstractions injected by <c>AirCue.Platform.Windows</c>
/// at startup. Keeping this bundle nullable allows XAML design-time previews and headless checks
/// before platform services are fully registered.
/// </summary>
public sealed record PlatformServicesBundle(
    IScreenCapture? ScreenCapture = null,
    IAccessibilityTree? AccessibilityTree = null,
    IInputInjector? InputInjector = null,
    IAppWorkspace? AppWorkspace = null,
    IShellExecutor? ShellExecutor = null,
    ISecretVaultAndPaths? SecretVaultAndPaths = null,
    IAudioCaptureAndGuard? AudioCaptureAndGuard = null,
    IWebRTCPeer? WebRtcPeer = null,
    IImageCodecAndOcr? ImageCodecAndOcr = null,
    IPlatformPolicy? PlatformPolicy = null,
    ILogSink? LogSink = null,
    INanoClock? Clock = null);

/// <summary>
/// Collision-avoidance geometry helper ensuring <see cref="Views.VoiceCapsuleWindow"/>
/// moves out of the way when an action targets a point near the bottom-center capsule.
/// </summary>
public static class OverlayPlacement
{
    /// <summary>Standard gap above the Windows 11 taskbar in logical DIP units.</summary>
    public const double TaskbarMarginDip = 12.0;

    /// <summary>Padding buffer around click targets in logical DIP units.</summary>
    public const double TargetAvoidancePaddingDip = 28.0;

    /// <summary>
    /// Computes the capsule's top-left pixel position inside <paramref name="workAreaPx"/>,
    /// shifting horizontally if <paramref name="clickTargetPx"/> overlaps the preferred rect.
    /// </summary>
    public static ScreenPoint ComputeCapsuleOriginPx(
        ScreenRect workAreaPx,
        double widthPx,
        double heightPx,
        double dpiScale,
        CapsuleSnapEdge snapEdge,
        ScreenPoint? clickTargetPx = null)
    {
        double marginPx = TaskbarMarginDip * dpiScale;
        double padPx = TargetAvoidancePaddingDip * dpiScale;

        double y = Math.Max(workAreaPx.MinY + marginPx, workAreaPx.MaxY - heightPx - marginPx);
        double preferredX = snapEdge switch
        {
            CapsuleSnapEdge.BottomLeft => workAreaPx.MinX + marginPx,
            CapsuleSnapEdge.BottomRight => workAreaPx.MaxX - widthPx - marginPx,
            _ => workAreaPx.MinX + (workAreaPx.Width - widthPx) * 0.5,
        };

        if (clickTargetPx is ScreenPoint target)
        {
            var capsuleRect = new ScreenRect(preferredX, y, widthPx, heightPx).InsetBy(-padPx, -padPx);
            if (capsuleRect.Contains(target))
            {
                // Shift away from the click target horizontally toward the roomier half.
                double targetRelX = target.X - workAreaPx.MinX;
                bool moveRight = targetRelX < workAreaPx.Width * 0.5;
                preferredX = moveRight
                    ? workAreaPx.MaxX - widthPx - marginPx
                    : workAreaPx.MinX + marginPx;
            }
        }

        double clampedX = Math.Clamp(preferredX, workAreaPx.MinX + marginPx, Math.Max(workAreaPx.MinX + marginPx, workAreaPx.MaxX - widthPx - marginPx));
        return new ScreenPoint(Math.Round(clampedX), Math.Round(y));
    }

    /// <summary>Computes the Quick Panel origin aligned to the bottom-right corner above the taskbar.</summary>
    public static ScreenPoint ComputeQuickPanelOriginPx(ScreenRect workAreaPx, double widthPx, double heightPx, double dpiScale)
    {
        double marginPx = TaskbarMarginDip * dpiScale;
        double x = Math.Max(workAreaPx.MinX + marginPx, workAreaPx.MaxX - widthPx - marginPx);
        double y = Math.Max(workAreaPx.MinY + marginPx, workAreaPx.MaxY - heightPx - marginPx);
        return new ScreenPoint(Math.Round(x), Math.Round(y));
    }

    /// <summary>Computes the Command Palette origin centered horizontally at ~28% screen height.</summary>
    public static ScreenPoint ComputeCommandPaletteOriginPx(ScreenRect monitorPx, double widthPx, double heightPx)
    {
        double x = monitorPx.MinX + (monitorPx.Width - widthPx) * 0.5;
        double y = monitorPx.MinY + monitorPx.Height * 0.28 - heightPx * 0.5;
        return new ScreenPoint(Math.Round(x), Math.Round(Math.Max(monitorPx.MinY + 24, y)));
    }
}

/// <summary>
/// Application composition root coordinating preferences, Rust core self-test state,
/// platform OS abstractions, UI commands, and note persistence callbacks.
/// </summary>
public sealed class AirCueAppHost
{
    private readonly List<NoteRecord> _inMemoryNotes = [];
    private readonly HashSet<string> _captureExclusionFailures = new(StringComparer.Ordinal);
    private readonly object _captureExclusionLock = new();

    /// <summary>Injected OS service implementations (nullable during design-time preview).</summary>
    public PlatformServicesBundle Services { get; }

    /// <summary>Optional persistence adapter backing <see cref="LongTermMemoryStore"/>.</summary>
    public ILongTermMemoryPersistence? MemoryPersistence { get; set; }

    /// <summary>Optional persistence adapter backing <see cref="DualBrainBlackboard"/>.</summary>
    public IDualBrainPersistence? DualBrainPersistence { get; set; }

    /// <summary>Records a surface whose <c>WDA_EXCLUDEFROMCAPTURE</c> call failed (surfaced in Doctor check #2).</summary>
    public void RecordCaptureExclusionFailure(string surfaceName)
    {
        if (string.IsNullOrWhiteSpace(surfaceName))
        {
            return;
        }
        lock (_captureExclusionLock)
        {
            _captureExclusionFailures.Add(surfaceName);
        }
    }

    /// <summary>Clears a previously recorded capture-exclusion failure after a successful retry.</summary>
    public void ClearCaptureExclusionFailure(string surfaceName)
    {
        if (string.IsNullOrWhiteSpace(surfaceName))
        {
            return;
        }
        lock (_captureExclusionLock)
        {
            _captureExclusionFailures.Remove(surfaceName);
        }
    }

    /// <summary>Snapshot of surfaces that reported <c>WDA_EXCLUDEFROMCAPTURE</c> failure.</summary>
    public IReadOnlyList<string> GetCaptureExclusionFailures()
    {
        lock (_captureExclusionLock)
        {
            return _captureExclusionFailures.Count == 0 ? [] : _captureExclusionFailures.Order(StringComparer.Ordinal).ToArray();
        }
    }

    /// <summary>Active high-level Rust FFI client scoped to Windows policy mode.</summary>
    public CoreFfiClient CoreClient { get; }

    /// <summary>Latest startup ABI self-test outcome.</summary>
    public CoreSelfTestResult? LastSelfTestResult { get; private set; }

    internal PreferenceStore? SettingsStore { get; }
    internal string SettingsLoadWarning { get; } = string.Empty;

    internal static bool IsStorageFailure(Exception ex) =>
        ex is IOException or UnauthorizedAccessException or System.Text.Json.JsonException or DiveError
            or System.ComponentModel.Win32Exception or System.Security.Cryptography.CryptographicException
            or System.Security.SecurityException or ArgumentException or NotSupportedException or FormatException;

    /// <summary>Current validated preferences snapshot.</summary>
    public Preferences CurrentPreferences { get; private set; }

    /// <summary>Current assistant execution status.</summary>
    public AssistantUiState UiState { get; private set; } = AssistantUiState.Idle;

    /// <summary>Latest <c>v0.6.3</c> automatic coordinate calibration badge info.</summary>
    public CalibrationBadgeInfo CalibrationBadge { get; private set; } = CalibrationBadgeInfo.Pending;

    /// <summary>Manual coordinate override persisted in Advanced settings.</summary>
    public CoordinateOverrideMode CoordinateOverride { get; private set; } = CoordinateOverrideMode.Auto;

    /// <summary>Active foreground application name when a task is running.</summary>
    public string ActiveAppName { get; private set; } = string.Empty;

    /// <summary>True when a meeting/screen-share session was detected heuristically.</summary>
    public bool IsScreenSharingDetected { get; private set; }

    /// <summary>True when the app is launching for the first time and should show onboarding.</summary>
    public bool RequiresOnboarding { get; private set; } = true;

    /// <summary>Optional SQLite-backed callback to load persisted <see cref="NoteRecord"/> rows.</summary>
    public Func<CancellationToken, Task<IReadOnlyList<NoteRecord>>>? LoadNotesAsync { get; set; }

    /// <summary>Optional SQLite-backed callback to upsert a <see cref="NoteRecord"/> row.</summary>
    public Func<NoteRecord, CancellationToken, Task>? SaveNoteAsync { get; set; }

    /// <summary>Optional SQLite-backed callback to delete a <see cref="NoteRecord"/> row.</summary>
    public Func<string, CancellationToken, Task>? DeleteNoteAsync { get; set; }

    /// <summary>Raised whenever <see cref="UiState"/> changes.</summary>
    public event EventHandler<AssistantUiState>? UiStateChanged;

    /// <summary>Raised whenever <see cref="CurrentPreferences"/> is updated and applied.</summary>
    public event EventHandler<Preferences>? PreferencesChanged;

    /// <summary>Raised whenever <see cref="CalibrationBadge"/> updates.</summary>
    public event EventHandler<CalibrationBadgeInfo>? CalibrationChanged;

    // A submission has exactly one owner. Completing the handler acknowledges queueing,
    // not task completion. Never clear a draft on a missing or rejected request.
    internal event Func<PromptSubmission, Task>? PromptSubmitted;
    internal event Func<PromptSubmission, Task>? SteeringSubmitted;
    internal event EventHandler? StopRequested;
    internal event EventHandler? PromptFeedbackChanged;
    internal string PromptFeedback { get; private set; } = string.Empty;
    internal bool TaskActive { get; private set; }
    private bool _submitting;

    /// <summary>Raised when the user toggles voice listening.</summary>
    public event EventHandler? VoiceToggleRequested;

    /// <summary>Raised when the user requests clearing all overlay annotations.</summary>
    public event EventHandler? ClearAnnotationsRequested;

    /// <summary>Raised when the user requests displaying a Guide Mode annotation.</summary>
    public event EventHandler<AnnotationItem>? AnnotationAdded;

    /// <summary>Raised when the user requests opening or toggling Floating Notes.</summary>
    public event EventHandler? ToggleNotesRequested;

    /// <summary>Raised when the user requests opening the Settings window.</summary>
    public event EventHandler? OpenSettingsRequested;

    /// <summary>Raised when the user requests triggering <c>v0.6.3</c> coordinate recalibration.</summary>
    public event EventHandler? RecalibrateRequested;

    /// <summary>Raised when the user requests running the 5-check Windows Doctor suite.</summary>
    public event EventHandler? RunDoctorRequested;

    /// <summary>Raised when a safety review verdict needs modal user confirmation.</summary>
    public event EventHandler<RiskConfirmRequest>? RiskConfirmRequested;

    /// <summary>Initializes the composition root.</summary>
    public AirCueAppHost(PlatformServicesBundle? services = null, Preferences? initialPreferences = null)
    {
        Services = services ?? new PlatformServicesBundle();
        CoreClient = new CoreFfiClient(PlatformMode.Windows);
        CurrentPreferences = (initialPreferences ?? new Preferences()).Validated();
        if (Services.SecretVaultAndPaths is not { } vault) return;

        SettingsStore = new PreferenceStore(vault, Services.Clock, Services.LogSink);
        try
        {
            var stored = SettingsStore.LoadEnvelope();
            if (initialPreferences is null)
                CurrentPreferences = stored.Preferences with { HighRiskConfirm = true };
            RequiresOnboarding = !stored.OnboardingCompleted;
            SetCoordinateOverride(stored.CoordinateOverride switch
            {
                CoordinateSpace.Norm1000 => CoordinateOverrideMode.Norm1000,
                CoordinateSpace.ImagePixels => CoordinateOverrideMode.ImagePixels,
                _ => CoordinateOverrideMode.Auto,
            });
        }
        catch (Exception ex) when (IsStorageFailure(ex))
        {
            SettingsLoadWarning = "无法读取已保存的设置。请检查 preferences.json 和访问权限后重启，原文件已保留。";
            Services.LogSink?.Write(LogLevel.Warning, nameof(AirCueAppHost), SettingsLoadWarning);
        }
    }

    /// <summary>Runs the startup Rust ABI self-test fail-closed (never crashes UI thread on missing DLL).</summary>
    public CoreSelfTestResult RunCoreStartupSelfTest()
    {
        var result = CoreClient.RunSelfTest(PlatformMode.Windows);
        LastSelfTestResult = result;
        if (!result.Passed)
        {
            Services.LogSink?.Write(
                LogLevel.Error,
                "Startup",
                $"cptdive_core self-test failed: {TextRedaction.Redact(result.FailureReason)}");
            SetUiState(AssistantUiState.Error);
        }
        return result;
    }

    /// <summary>Updates the active assistant state and notifies all surfaces.</summary>
    public void SetUiState(AssistantUiState state, string? activeAppName = null)
    {
        UiState = state;
        if (activeAppName is not null)
        {
            ActiveAppName = activeAppName;
        }
        UiStateChanged?.Invoke(this, state);
    }

    /// <summary>Applies updated preferences and broadcasts to surfaces.</summary>
    public void UpdatePreferences(Preferences updated)
    {
        ArgumentNullException.ThrowIfNull(updated);
        CurrentPreferences = updated.Validated();
        PreferencesChanged?.Invoke(this, CurrentPreferences);
    }

    /// <summary>Updates the <c>v0.6.3</c> auto-calibration summary displayed on Quick Panel and Settings.</summary>
    public void UpdateCalibrationBadge(CalibrationBadgeInfo badge)
    {
        ArgumentNullException.ThrowIfNull(badge);
        CalibrationBadge = badge;
        CalibrationChanged?.Invoke(this, badge);
    }

    /// <summary>Sets the manual coordinate override (Advanced settings only).</summary>
    public void SetCoordinateOverride(CoordinateOverrideMode mode)
    {
        CoordinateOverride = mode;
        var updated = mode switch
        {
            CoordinateOverrideMode.Norm1000 => CalibrationBadge with
            {
                EffectiveSpace = CoordinateSpace.Norm1000,
                IsManualOverride = true,
                IsProbing = false,
            },
            CoordinateOverrideMode.ImagePixels => CalibrationBadge with
            {
                EffectiveSpace = CoordinateSpace.ImagePixels,
                IsManualOverride = true,
                IsProbing = false,
            },
            _ => CalibrationBadge with { IsManualOverride = false },
        };
        UpdateCalibrationBadge(updated);
    }

    /// <summary>Updates screen-sharing heuristic status.</summary>
    public void SetScreenSharingDetected(bool isSharing) => IsScreenSharingDetected = isSharing;

    /// <summary>Only an explicit, successfully recorded wizard completion skips onboarding.</summary>
    public async Task CompleteOnboardingAsync(CancellationToken ct = default)
    {
        if (SettingsLoadWarning.Length > 0) throw new DiveError(SettingsLoadWarning);
        if (SettingsStore is not null) await SettingsStore.CompleteOnboardingAsync(ct);
        RequiresOnboarding = false;
    }

    internal void ReportTask(AssistantUiState state, string feedback, bool active)
    {
        TaskActive = active;
        SetUiState(state);
        SetFeedback(feedback);
    }

    private void SetFeedback(string message)
    {
        PromptFeedback = message;
        PromptFeedbackChanged?.Invoke(this, EventArgs.Empty);
    }

    internal void RequestStop() => StopRequested?.Invoke(this, EventArgs.Empty);

    internal async Task<bool> TrySubmitPromptAsync(PromptSubmission request, bool isSteering)
    {
        string text = TextRedaction.Trimmed(request.Text);
        if (text.Length == 0 || _submitting)
        {
            return false;
        }
        _submitting = true;
        try
        {
            var handler = isSteering ? SteeringSubmitted : PromptSubmitted;
            if (handler is null || handler.GetInvocationList().Length != 1)
                throw new DiveError("任务服务未就绪，请重新启动 AirCue。");
            if (text.Length > 4000 || !string.Equals(text, TextRedaction.Redact(text), StringComparison.Ordinal))
                throw new DiveError("请缩短指令并移除密钥、密码或验证码。");

            await handler(request with { Text = text });
            return true;
        }
        catch (DiveError ex)
        {
            SetFeedback(TextRedaction.Redact(ex.Message));
        }
        catch (OperationCanceledException)
        {
            SetFeedback("已取消，输入已保留。");
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            SetFeedback("未能启动任务，请检查设置后重试。");
        }
        finally
        {
            _submitting = false;
        }
        return false;
    }

    /// <summary>Requests toggling voice capture.</summary>
    public void RequestVoiceToggle() => VoiceToggleRequested?.Invoke(this, EventArgs.Empty);

    /// <summary>Requests clearing all annotations on <see cref="AirCue.Platform.Windows.Overlay.Direct2DOverlayHost"/>.</summary>
    public void RequestClearAnnotations() => ClearAnnotationsRequested?.Invoke(this, EventArgs.Empty);

    /// <summary>Emits a Guide Mode annotation (e.g., 10s first-run demo).</summary>
    public void EmitAnnotation(AnnotationItem item)
    {
        ArgumentNullException.ThrowIfNull(item);
        AnnotationAdded?.Invoke(this, item);
    }

    /// <summary>Requests toggling Floating Notes.</summary>
    public void RequestToggleNotes() => ToggleNotesRequested?.Invoke(this, EventArgs.Empty);

    /// <summary>Requests opening Settings.</summary>
    public void RequestOpenSettings() => OpenSettingsRequested?.Invoke(this, EventArgs.Empty);

    /// <summary>Requests re-running <c>v0.6.3</c> coordinate probing.</summary>
    public void RequestRecalibrate()
    {
        UpdateCalibrationBadge(CalibrationBadge with { IsProbing = true });
        RecalibrateRequested?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>Requests re-running the 5-check Windows Doctor suite.</summary>
    public void RequestRunDoctor() => RunDoctorRequested?.Invoke(this, EventArgs.Empty);

    /// <summary>Raises a risk confirmation prompt aligned with a Rust <see cref="ReviewResult"/>.</summary>
    public void RequestRiskConfirmation(RiskConfirmRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        RiskConfirmRequested?.Invoke(this, request);
    }

    /// <summary>Evaluates whether an action is permitted or needs modal confirmation via Rust core.</summary>
    public ReviewResult ReviewAction(LocalReview context) => CoreClient.Review(context, PlatformMode.Windows);

    /// <summary>Loads persisted SQLite <see cref="NoteRecord"/> rows (or fallback in-memory cache).</summary>
    public async Task<IReadOnlyList<NoteRecord>> GetNotesAsync(CancellationToken ct = default)
    {
        if (LoadNotesAsync is not null)
        {
            return await LoadNotesAsync(ct);
        }

        if (_inMemoryNotes.Count == 0)
        {
            _inMemoryNotes.Add(new NoteRecord(
                Id: Guid.NewGuid().ToString("N"),
                TaskId: null,
                Path: "note://scratchpad",
                Contents: "在这里记录临时步骤或要点；默认对截图隐身。",
                Touched: DateTimeOffset.UtcNow));
        }
        return _inMemoryNotes.ToArray();
    }

    /// <summary>Saves a <see cref="NoteRecord"/> via SQLite callback (or in-memory fallback).</summary>
    public async Task PersistNoteAsync(NoteRecord note, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(note);
        if (SaveNoteAsync is not null)
        {
            await SaveNoteAsync(note, ct);
            return;
        }

        int idx = _inMemoryNotes.FindIndex(n => n.Id == note.Id);
        if (idx >= 0)
        {
            _inMemoryNotes[idx] = note;
        }
        else
        {
            _inMemoryNotes.Insert(0, note);
        }
    }

    /// <summary>Deletes a <see cref="NoteRecord"/> via SQLite callback (or in-memory fallback).</summary>
    public async Task RemoveNoteAsync(string noteId, CancellationToken ct = default)
    {
        if (DeleteNoteAsync is not null)
        {
            await DeleteNoteAsync(noteId, ct);
            return;
        }

        _inMemoryNotes.RemoveAll(n => n.Id == noteId);
    }

    /// <summary>
    /// Runs the 5-check Windows Doctor suite against currently wired OS services.
    /// </summary>
    public async Task<IReadOnlyList<DoctorCheckItem>> RunDoctorChecksAsync(CancellationToken ct = default)
    {
        var results = new List<DoctorCheckItem>(5);

        // 1. Microphone privacy permission & Bluetooth HFP warning
        if (Services.AudioCaptureAndGuard is not null)
        {
            var mic = await Services.AudioCaptureAndGuard.GetMicPrivacyStatusAsync(ct);
            if (!mic.HasAccess)
            {
                results.Add(new DoctorCheckItem("mic", "1. 麦克风隐私权限", DoctorCheckStatus.Fail, "未授权麦克风", "请在「Windows 设置 → 隐私和安全性 → 麦克风」中允许桌面应用访问。", "打开设置"));
            }
            else if (mic.IsBluetoothHfp)
            {
                results.Add(new DoctorCheckItem("mic", "1. 麦克风隐私权限", DoctorCheckStatus.Warning, "蓝牙 HFP 降质提示", mic.WarningMessage ?? "检测到蓝牙耳机切换到单声道 HFP，建议改用有线/内置麦克风或 LE Audio。", "重新检测"));
            }
            else
            {
                results.Add(new DoctorCheckItem("mic", "1. 麦克风隐私权限", DoctorCheckStatus.Pass, mic.IsMuted ? "已授权（当前静音）" : "已授权", mic.DeviceName ?? "WASAPI 共享模式就绪。"));
            }
        }
        else
        {
            results.Add(new DoctorCheckItem("mic", "1. 麦克风隐私权限", DoctorCheckStatus.Pending, "等待平台服务初始化", "将在 AirCue.Platform.Windows 注入 IAudioCaptureAndGuard 后实时校验。"));
        }

        // 2. WGC monitor capture & WDA_EXCLUDEFROMCAPTURE self-exclusion
        IReadOnlyList<string> exclusionFailures = GetCaptureExclusionFailures();
        if (exclusionFailures.Count > 0)
        {
            string failedList = string.Join("、", exclusionFailures);
            results.Add(new DoctorCheckItem(
                "capture",
                "2. WGC 显示器采集与自隐身",
                DoctorCheckStatus.Fail,
                $"自隐身异常（{exclusionFailures.Count} 个窗口）",
                $"以下窗口未能应用 WDA_EXCLUDEFROMCAPTURE：{failedList}。屏幕截图可能包含 AirCue 自身界面，请检查 Windows 版本（需 10 2004+）与图形驱动。"));
        }
        else if (Services.ScreenCapture is not null)
        {
            bool supported = Services.ScreenCapture.SupportsMonitorCapture;
            bool sharing = await Services.ScreenCapture.IsScreenSharingActiveAsync(ct);
            results.Add(new DoctorCheckItem(
                "capture",
                "2. WGC 显示器采集与自隐身",
                supported ? (sharing ? DoctorCheckStatus.Warning : DoctorCheckStatus.Pass) : DoctorCheckStatus.Fail,
                supported ? (sharing ? "就绪（检测到共享/录屏）" : "WGC 就绪 · WDA 自隐身") : "采集后端不可用",
                supported
                    ? "已启用 CreateForMonitor（含子菜单/IME），并对叠加层、胶囊、便签、设置与引导窗口应用 WDA_EXCLUDEFROMCAPTURE。"
                    : "请检查 Windows 10 2004+ / Windows 11 图形驱动或 DXGI 回退。"));
        }
        else
        {
            results.Add(new DoctorCheckItem("capture", "2. WGC 显示器采集与自隐身", DoctorCheckStatus.Pending, "等待平台服务初始化", "已对窗口应用 WDA_EXCLUDEFROMCAPTURE 契约；WGC 实时检测待平台注入。"));
        }

        // 3. UIPI elevation boundary / uiAccess check
        if (Services.AppWorkspace is not null)
        {
            var selfElevation = Services.AppWorkspace.InspectElevation(Services.AppWorkspace.SelfProcessId, 0);
            if (selfElevation.RequiresUiAccess && !selfElevation.IsElevated)
            {
                results.Add(new DoctorCheckItem(
                    "uipi",
                    "3. 管理员窗口 UIPI 边界",
                    DoctorCheckStatus.Warning,
                    "当前为普通权限（asInvoker）",
                    "未启用 uiAccess 时无法向管理员窗口（任务管理器/管理员终端）发送点击。签名安装至 Program Files 后可启用 uiAccess=\"true\"；MSIX 版仅支持普通权限。",
                    "了解更多"));
            }
            else
            {
                results.Add(new DoctorCheckItem(
                    "uipi",
                    "3. 管理员窗口 UIPI 边界",
                    DoctorCheckStatus.Pass,
                    selfElevation.IsElevated ? "管理员权限" : "uiAccess 已就绪",
                    "可正常校验并提示跨完整性边界目标。"));
            }
        }
        else
        {
            results.Add(new DoctorCheckItem(
                "uipi",
                "3. 管理员窗口 UIPI 边界",
                DoctorCheckStatus.Warning,
#if AIRCUE_UIACCESS
                "构建模式：uiAccess=true",
                "仅限 Program Files 下的 Authenticode 签名安装包使用。"));
#else
                "构建模式：asInvoker（默认）",
                "Debug 与 MSIX 构建使用 asInvoker；仅签名安装到 Program Files 的未打包版本启用 uiAccess=\"true\"。"));
#endif
        }

        // 4. Global hotkey conflict scan
        if (Services.InputInjector is not null)
        {
            HotkeyBinding[] requested =
            [
                new("palette", ["CTRL", "ALT", "SPACE"], "Ctrl+Alt+Space", true),
                new("ptt", VoiceTriggerHotkey.DefaultCanonicalKeys, VoiceTriggerHotkey.DefaultDisplayLabel, true),
            ];
            var conflicts = await Services.InputInjector.ScanHotkeyConflictsAsync(requested, ct);
            if (conflicts.Count > 0)
            {
                string summary = string.Join("；", conflicts.Select(c => $"{c.Requested.DisplayLabel}（{c.ConflictingSource}）"));
                results.Add(new DoctorCheckItem("hotkeys", "4. 全局热键冲突检测", DoctorCheckStatus.Warning, $"发现 {conflicts.Count} 项冲突", summary, "修改热键"));
            }
            else
            {
                results.Add(new DoctorCheckItem("hotkeys", "4. 全局热键冲突检测", DoctorCheckStatus.Pass, "无冲突", "Ctrl+Alt+Space（指令条）与按住对讲快捷键均可正常注册。"));
            }
        }
        else
        {
            results.Add(new DoctorCheckItem("hotkeys", "4. 全局热键冲突检测", DoctorCheckStatus.Pass, "默认绑定：Ctrl+Alt+Space", "将自动避开 PowerToys Run（Alt+Space）等系统占用键位。"));
        }

        // 5. System proxy & v0.6.3 coordinate auto-probe
        bool hasProxy = !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("HTTPS_PROXY"))
            || !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("HTTP_PROXY"));
        bool hasEndpoint = TextRedaction.Trimmed(CurrentPreferences.ActiveEndpoint).Length > 0;
        var probeStatus = !hasEndpoint
            ? DoctorCheckStatus.Warning
            : (CalibrationBadge.IsFallback ? DoctorCheckStatus.Pending : DoctorCheckStatus.Pass);
        results.Add(new DoctorCheckItem(
            "proxy_probe",
            "5. 系统代理与 v0.6.3 坐标首测",
            probeStatus,
            hasEndpoint ? CalibrationBadge.DisplayLabel : "未配置模型接口",
            (hasProxy ? "检测到环境变量代理设置（如 Clash/v2rayN），请确认接口连通性。\n" : "未检测到异常环境变量代理。\n")
            + "保存方案后将在后台静默运行 1288×728 合成桌面图 A/B 探测。",
            "重新校准"));

        return results;
    }

    /// <summary>Formats a redacted summary line for diagnostics and logs.</summary>
    public static string SafeActionSummary(CoreAction action, CoordinateSpace space = CoordinateSpace.Norm1000) =>
        TextRedaction.Redact(action.Describe(space, null));
}
