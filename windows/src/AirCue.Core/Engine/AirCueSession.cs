using System.Threading.Channels;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using AirCue.Core.Live;
using AirCue.Core.Memory;
using AirCue.Core.Protocols;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Engine;

/// <summary>High-level runtime phase of <see cref="AirCueSession"/>.</summary>
public enum SessionPhase
{
    /// <summary>Idle and ready for a new goal.</summary>
    Idle,

    /// <summary>Listening for voice commands.</summary>
    Listening,

    /// <summary>Capturing window frame and accessibility tree.</summary>
    Observing,

    /// <summary>Waiting for planner proposal.</summary>
    Thinking,

    /// <summary>Waiting for explicit user confirmation on a <see cref="ReviewCard"/>.</summary>
    Confirming,

    /// <summary>Executing a validated desktop or shell action.</summary>
    Executing,

    /// <summary>Collecting post-action visual/AX feedback.</summary>
    Verifying,

    /// <summary>Temporarily paused (e.g. barge-in or user pause).</summary>
    Paused,

    /// <summary>Escalating or falling back between L1 and L2 planner stages.</summary>
    Escalating,

    /// <summary>Latest goal completed successfully.</summary>
    Completed,

    /// <summary>Stopped by user or Esc emergency stop.</summary>
    Stopped,

    /// <summary>Terminated with an error.</summary>
    Failed,
}

/// <summary>Immutable confirmation card presented to the host UI before non-hard-blocked risky actions.</summary>
public sealed record ReviewCard(
    string Title,
    string Detail,
    string Reason,
    string AppTitle,
    CoreAction Action,
    UnitPoint? Point,
    RiskLevel Risk,
    bool HardBlocked = false,
    bool LocalOnly = false);

/// <summary>Immutable UI telemetry snapshot emitted by <see cref="AirCueSession"/>.</summary>
public sealed record SessionStateSnapshot(
    SessionPhase Phase,
    bool Busy,
    bool Paused,
    bool GuideMode,
    string ActiveGoal,
    int Step,
    int ModelStage,
    string? LastEscalationModel,
    int EscapeInterruptions,
    string StatusBanner,
    string? LastError,
    IReadOnlyList<AnnotationItem> Annotations,
    ProgressState Progress);

/// <summary>Request delivered to an <see cref="ISessionPlanner"/> for the current step.</summary>
public sealed record PlannerRequest(
    Guid AttemptId,
    int Step,
    int ModelStage,
    string Goal,
    Observation Frame,
    IReadOnlyList<string> History,
    string? DeadZoneSummary,
    TemporalKeyframeWindow? TemporalWindow,
    bool GuideMode,
    bool StrictMode);

/// <summary>Response emitted by an <see cref="ISessionPlanner"/>.</summary>
public sealed record PlannerResponse(
    IReadOnlyList<CoreAction> Actions,
    string ModelName = "",
    string Thought = "",
    string? TargetHint = null);

/// <summary>Pluggable planner backend invoked by <see cref="AirCueSession"/>.</summary>
public interface ISessionPlanner
{
    /// <summary>Produces one action or bounded micro-batch for the given step request.</summary>
    Task<PlannerResponse> PlanNextAsync(PlannerRequest request, CancellationToken ct);

    /// <summary>Cancels any in-flight remote planner request.</summary>
    Task CancelActiveTurnAsync();
}

/// <summary>Virtual cursor glide callback mirroring macOS <c>Session.onGlide</c>.</summary>
public delegate Task GlideCallback(
    ScreenPoint fromGlobal,
    ScreenPoint toGlobal,
    int durationMs,
    Func<ScreenPoint, Task>? stepSystem,
    CancellationToken ct);

/// <summary>
/// Core async session state machine coordinating Channel-serialized commands,
/// <see cref="PerformGoalAsync"/>, <see cref="SteerFromLauncherAsync"/>, immediate Esc emergency stop,
/// lightweight pre-verify, L1-to-L2 escalation, Guide Mode annotations, <see cref="OnGlide"/> virtual
/// cursor hook, privacy purges, and lifecycle pause/stop.
/// </summary>
public sealed class AirCueSession : IAsyncDisposable
{
    private const int MaxLauncherInstructionChars = 4000;
    private const int DefaultMaxModelStage = 1;
    private const int PlanningProbePeriodMs = 70; // ~14 Hz strictly during planning when tracking/held
    private const long MinProbeSpacingNs = 33_000_000L; // 33 ms minimum spacing between probe captures
    private const int FollowLoopPeriodMs = 50; // 20 Hz active visual follow loop
    private const int FollowWatchdogPeriodMs = 80; // Detached 80 ms watchdog independent of capture await

    /// <summary>Maximum conditional-wait polls before pausing.</summary>
    public const int ConditionalWaitMaxPolls = ProgressGuard.ConditionalWaitMaxPolls;

    /// <summary>Maximum conditional-wait wall-clock seconds before pausing.</summary>
    public const double ConditionalWaitMaxSeconds = ProgressGuard.ConditionalWaitMaxSeconds;

    private static readonly string[] LowRiskIrreversibleMarkers =
    [
        "发给", "发送", "发出去", "发消息", "发微信", "发邮件", "发短信", "直接发", "私信", "群发", "转发",
        "回复", "评论", "删", "删除", "移除", "清空", "清理", "清除", "废纸篓", "回收站",
        "提交", "发布", "发表", "支付", "付款", "付一下款", "付钱", "去付款", "结账", "结算", "下单", "购买", "买单", "充值",
        "转账", "转给", "转钱", "汇款", "打款", "提现",
        "确认", "批准", "点赞", "收藏", "关注", "拉黑", "举报",
        "关闭", "关掉", "关上", "退出", "卸载", "格式化", "注销", "关机", "重启",
        "运行", "执行", "终端", "shell", "bash", "uninstall",
        "输入", "打字", "写入", "写下", "重命名", "改名",
        "保存", "导出", "下载", "上传", "修改", "编辑", "剪切", "粘贴", "拖动", "拖到",
        "send", "delete", "remove", "submit", "publish", "pay", "purchase", "transfer",
        "close", "quit", "type", "write", "edit", "rename",
    ];

    private static readonly string[] LowRiskReversibleMarkers =
    [
        "播放", "暂停", "继续播放", "开始播放", "打开", "切换", "切到", "切回",
        "往上", "往下", "向上", "向下", "滚动", "翻页", "下一页", "上一页",
        "返回", "后退", "前进", "查看", "看看", "看一下", "搜索", "搜一下", "查找",
        "看第", "全屏", "放大", "缩小",
        "play", "pause", "open", "scroll", "search", "view", "switch",
    ];

    private static readonly string[] DynamicTrackingMarkers =
    [
        "跟随", "追踪", "跟踪", "盯住", "跟着", "按住不放", "按住移动", "随它移动",
        "follow", "track", "moving target", "hold and follow",
    ];

    private readonly IScreenCapture _screenCapture;
    private readonly IAccessibilityTree _accessibilityTree;
    private readonly IInputInjector _inputInjector;
    private readonly IAppWorkspace _workspace;
    private readonly IShellExecutor _shellExecutor;
    private readonly ISecretVaultAndPaths _vault;
    private readonly IImageCodecAndOcr _codec;
    private readonly IPlatformPolicy _platformPolicy;
    private readonly IAudioCaptureAndGuard? _audioGuard;
    private readonly ISessionPlanner _planner;
    private readonly CoreFfiClient _ffiClient;
    private readonly INanoClock _clock;
    private readonly ILogSink _log;

    private readonly Channel<SessionCommand> _commands;
    private readonly CancellationTokenSource _shutdownCts = new();
    private readonly Task _commandLoopTask;
    private readonly object _stateLock = new();

    private readonly StepFence _stepFence = new();
    private readonly ProgressGuard _progressGuard = new();
    private readonly FastBurstCycleDetector _cycleDetector = new();
    private readonly ProgressGuard.ConditionalWaitBudget _conditionalWaitBudget = new();
    private readonly TargetFrameBuffer _targetFrameBuffer = new();
    private readonly VisualFollowController _visualFollowController;
    private readonly DestructiveGuard _destructiveGuard;
    private readonly CrossTurnLedger _crossTurnLedger;
    private readonly VoiceOnsetTimeline _voiceTimeline;
    private readonly WorkingMemory _workingMemory;
    private readonly LongTermMemoryStore _longTermMemory;
    private readonly DualBrainCoordinator _dualBrain;
    private readonly ILongTermMemoryPersistence? _memoryPersistence;
    private readonly IDualBrainPersistence? _dualBrainPersistence;

    private Preferences _preferences;
    private SessionPhase _phase = SessionPhase.Idle;
    private Guid _attemptId = Guid.NewGuid();
    private Guid _activeLogicalSendTaskId = Guid.NewGuid();
    private CancellationTokenSource? _activeRunCts;
    private Task? _activeRunTask;
    private LiveDispatchGate? _dispatchGate;
    private ActionBatch? _activeBatch;
    private TextInputLicense? _textInputLicense;
    private R2DraftState? _r2DraftState;
    private ConservativeR2SendPoint? _lastConservativeR2SendPoint;
    private PendingVoiceWindow? _pendingVoiceWindow;
    private ScreenPoint? _virtualCursorPosition;
    private string _activeGoal = string.Empty;
    private int _step;
    private int _escapeInterruptions;
    private int _voiceEpoch;
    private ulong _voiceReleaseEpoch;
    private string? _pendingVoiceReleaseReceipt;
    private long _lastNonWaitActionTicks;
    private bool _guideMode;
    private bool _oneShotGuideForRun;
    private bool _launcherOpen;
    private bool _paused;
    private bool _preserveLogicalSendTask;
    private string _statusBanner = string.Empty;
    private string? _lastError;
    private string? _lastEscalationModel;
    private readonly List<AnnotationItem> _annotations = [];
    private int _disposed;

    /// <summary>Raised whenever observable session state changes.</summary>
    public event System.Action<SessionStateSnapshot>? StateChanged;

    /// <summary>Optional virtual cursor glide hook.</summary>
    public GlideCallback? OnGlide { get; set; }

    /// <summary>Optional callback invoked to display Guide Mode annotations.</summary>
    public System.Action<IReadOnlyList<AnnotationItem>, ScreenRect>? OnAnnotate { get; set; }

    /// <summary>Optional callback invoked when annotations are cleared.</summary>
    public System.Action? OnClearAnnotations { get; set; }

    /// <summary>Optional user approval callback for non-hard-blocked <see cref="ReviewCard"/> prompts.</summary>
    public Func<ReviewCard, CancellationToken, Task<bool>>? OnRequestApproval { get; set; }

    /// <summary>Monotonic epoch incremented ONLY on confirmed semantic voice mouse release (never blind VAD).</summary>
    public ulong VoiceReleaseEpoch
    {
        get { lock (_stateLock) return _voiceReleaseEpoch; }
    }

    /// <summary>True when a visual follow session is actively running.</summary>
    public bool IsFollowActive => _visualFollowController.IsActive;

    /// <summary>True when the scoped planning frame buffer is armed.</summary>
    public bool IsTargetFrameBufferArmed => _targetFrameBuffer.IsArmed;

    /// <summary>Number of frames currently held in the scoped planning frame buffer (0 when idle).</summary>
    public int TargetFrameBufferCount => _targetFrameBuffer.Count;

    /// <summary>Internal test accessor for retained visual rollback samples in <see cref="FastBurstCycleDetector"/>.</summary>
    internal int CycleDetectorRetainedVisualSampleCount => _cycleDetector.RetainedVisualSampleCount;

    /// <summary>Total bytes currently held in the scoped planning frame buffer (0 when idle).</summary>
    public long TargetFrameBufferBytes => _targetFrameBuffer.TotalBytes;

    /// <summary>Working memory instance scoped to the current session.</summary>
    public WorkingMemory WorkingMemory => _workingMemory;

    /// <summary>Long-term preference memory store.</summary>
    public LongTermMemoryStore LongTermMemory => _longTermMemory;

    /// <summary>Dual-brain coordinator.</summary>
    public DualBrainCoordinator DualBrain => _dualBrain;

    /// <summary>Voice-onset 5-frame temporal keyframe timeline.</summary>
    public VoiceOnsetTimeline VoiceTimeline => _voiceTimeline;

    /// <summary>Cross-turn action/draft/send ledger.</summary>
    public CrossTurnLedger Ledger => _crossTurnLedger;

    /// <summary>Initializes a new <see cref="AirCueSession"/>.</summary>
    public AirCueSession(
        IScreenCapture screenCapture,
        IAccessibilityTree accessibilityTree,
        IInputInjector inputInjector,
        IAppWorkspace workspace,
        IShellExecutor shellExecutor,
        ISecretVaultAndPaths vault,
        IImageCodecAndOcr codec,
        IPlatformPolicy platformPolicy,
        ISessionPlanner planner,
        Preferences? preferences = null,
        CoreFfiClient? ffiClient = null,
        IAudioCaptureAndGuard? audioGuard = null,
        INanoClock? clock = null,
        ILogSink? log = null,
        ILongTermMemoryPersistence? memoryPersistence = null,
        IDualBrainPersistence? dualBrainPersistence = null,
        StructuredCompletionDelegate? directorCompletion = null)
    {
        _screenCapture = screenCapture ?? throw new ArgumentNullException(nameof(screenCapture));
        _accessibilityTree = accessibilityTree ?? throw new ArgumentNullException(nameof(accessibilityTree));
        _inputInjector = inputInjector ?? throw new ArgumentNullException(nameof(inputInjector));
        _workspace = workspace ?? throw new ArgumentNullException(nameof(workspace));
        _shellExecutor = shellExecutor ?? throw new ArgumentNullException(nameof(shellExecutor));
        _vault = vault ?? throw new ArgumentNullException(nameof(vault));
        _codec = codec ?? throw new ArgumentNullException(nameof(codec));
        _platformPolicy = platformPolicy ?? throw new ArgumentNullException(nameof(platformPolicy));
        _planner = planner ?? throw new ArgumentNullException(nameof(planner));
        _preferences = (preferences ?? new Preferences()).Validated();
        _guideMode = _preferences.GuideMode;
        _ffiClient = ffiClient ?? new CoreFfiClient(_platformPolicy.Platform);
        _audioGuard = audioGuard;
        _clock = clock ?? SystemNanoClock.Shared;
        _log = log ?? NullLogSink.Instance;
        _memoryPersistence = memoryPersistence;
        _dualBrainPersistence = dualBrainPersistence;

        _destructiveGuard = new DestructiveGuard(_clock);
        _crossTurnLedger = new CrossTurnLedger(_clock);
        _visualFollowController = new VisualFollowController(_inputInjector, _clock);
        _workingMemory = new WorkingMemory(_clock);
        _longTermMemory = new LongTermMemoryStore(_clock);
        _longTermMemory.Reload(_memoryPersistence);
        _dualBrain = new DualBrainCoordinator(_platformPolicy, completion: directorCompletion);
        _voiceTimeline = new VoiceOnsetTimeline(
            clock: _clock,
            platformPolicy: _platformPolicy,
            audioGuard: _audioGuard,
            isScreenLocked: () => _vault.QuerySecureDesktopStatus().IsSecure);

        _vault.SecureDesktopChanged += HandleSecureDesktopChanged;

        _commands = Channel.CreateUnbounded<SessionCommand>(new UnboundedChannelOptions
        {
            SingleReader = true,
            SingleWriter = false,
            AllowSynchronousContinuations = false,
        });
        _commandLoopTask = Task.Run(RunCommandLoopAsync);
    }

    /// <summary>
    /// Strictly low-risk reversible browsing/media/navigation goal classifier safe for soft-pause.
    /// Includes "付一下款", "关上", and Windows "回收站"; intentionally omits "内容" so goals such as
    /// "查看页面内容" are not falsely blocked while mutation verbs still fail closed.
    /// Empty or whitespace-only goals return <c>false</c>.
    /// </summary>
    public static bool IsLowRiskReversibleGoal(string? goal)
    {
        string trimmed = TextRedaction.Trimmed(goal);
        if (trimmed.Length == 0)
        {
            return false;
        }
        string lower = trimmed.ToLowerInvariant();
        if (LowRiskIrreversibleMarkers.Any(m => lower.Contains(m, StringComparison.Ordinal)))
        {
            return false;
        }
        if (LiveEarlyClauseGate.IsSafeReversibleClause(trimmed))
        {
            return true;
        }
        return LowRiskReversibleMarkers.Any(m => lower.Contains(m, StringComparison.Ordinal));
    }

    /// <summary>Generic motion/tracking goal detector (100% app-agnostic) gating the zero-idle planning frame buffer.</summary>
    public static bool IsDynamicTrackingGoal(string? goal)
    {
        string lower = TextRedaction.Trimmed(goal).ToLowerInvariant();
        if (lower.Length == 0)
        {
            return false;
        }
        return DynamicTrackingMarkers.Any(m => lower.Contains(m, StringComparison.Ordinal));
    }

    /// <summary>
    /// Releases held mouse buttons and stops any active visual follow session on confirmed semantic
    /// voice release speech. Increments <see cref="VoiceReleaseEpoch"/> ONLY when a button was held
    /// or follow tracking was active (ZERO blind acoustic VAD release).
    /// </summary>
    public async Task<bool> ReleaseHeldMouseByVoiceAsync(
        string phrase,
        bool partial,
        bool hasTrailingSpeech,
        CancellationToken ct = default)
    {
        if (!SpeechBargeIn.IsLiveRelease(phrase, partial) && SpeechBargeIn.SplitRelease(phrase, partial) is null)
        {
            return false;
        }
        if (!_inputInjector.HasHeldMouseButton && !_visualFollowController.IsActive)
        {
            return false;
        }

        string cleanPhrase = TextRedaction.Compact(TextRedaction.Redact(phrase), 120);
        LiveDispatchGate? gateToResume = null;
        lock (_stateLock)
        {
            _voiceReleaseEpoch++;
            _activeBatch?.Invalidate();
            _activeBatch = null;
            _pendingVoiceReleaseReceipt = $"【语音实时松手】用户说「{cleanPhrase}」，本机已立即松开鼠标，请结合最新画面核实并继续，无需重复松手。";
            _statusBanner = "已松开鼠标";
            if (!(partial && hasTrailingSpeech) && _dispatchGate?.IsPaused == true)
            {
                gateToResume = _dispatchGate;
            }
        }

        _targetFrameBuffer.Disarm();
        await _visualFollowController.StopAsync(VisualFollowStopReason.SpeechRelease, ct: ct).ConfigureAwait(false);
        await _inputInjector.ReleaseHeldMouseButtonsAsync(ct: ct).ConfigureAwait(false);
        gateToResume?.Resume();
        _log.Write(LogLevel.Information, "VoiceRelease", $"Semantic mouse release ({(partial ? "partial" : "final")}): {cleanPhrase}");
        EmitState();
        return true;
    }

    /// <summary>
    /// Out-of-band confirmed voice STOP handler bypassing the serialized command channel
    /// for 0 ms interruption without incrementing <see cref="SessionStateSnapshot.EscapeInterruptions"/>.
    /// </summary>
    public Task StopByVoiceAsync(string reason = "已按语音指令停止，控制权已交还给你。")
    {
        if (Volatile.Read(ref _disposed) != 0)
        {
            return Task.CompletedTask;
        }
        return StopImmediateAsync(reason, followStopReason: VisualFollowStopReason.SpeechStop);
    }

    /// <summary>
    /// Attaches a <see cref="SkydiveRealtimeCoordinator"/> so confirmed semantic voice mouse release
    /// and voice STOP callbacks execute their synchronous prefix inline without blocking
    /// <see cref="LiveTurnRouter"/>. Replaces <c>OnLiveMouseRelease</c> and <c>OnLiveStop</c>
    /// for the lifetime of the returned subscription and restores the prior delegates on dispose
    /// only if they still point to this subscription's wrappers.
    /// </summary>
    public IDisposable AttachRealtimeCoordinator(SkydiveRealtimeCoordinator coordinator)
    {
        ArgumentNullException.ThrowIfNull(coordinator);
        System.Action<string, bool, bool>? priorRelease = coordinator.OnLiveMouseRelease;
        System.Action? priorStop = coordinator.OnLiveStop;

        System.Action<string, bool, bool> releaseHandler = (phrase, partial, hasTrailingSpeech) =>
            _ = ReleaseHeldMouseByVoiceSafeAsync(phrase, partial, hasTrailingSpeech);
        System.Action stopHandler = () =>
            _ = StopByVoiceSafeAsync();

        coordinator.OnLiveMouseRelease = releaseHandler;
        coordinator.OnLiveStop = stopHandler;

        return new CallbackSubscription(coordinator, releaseHandler, priorRelease, stopHandler, priorStop);
    }

    private async Task ReleaseHeldMouseByVoiceSafeAsync(string phrase, bool partial, bool hasTrailingSpeech)
    {
        if (Volatile.Read(ref _disposed) != 0)
        {
            return;
        }
        try
        {
            await ReleaseHeldMouseByVoiceAsync(phrase, partial, hasTrailingSpeech).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            _log.Write(LogLevel.Warning, "VoiceRelease", $"Voice release callback failed: {TextRedaction.Redact(ex.Message)}");
        }
    }

    private async Task StopByVoiceSafeAsync()
    {
        try
        {
            await StopByVoiceAsync().ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is not OutOfMemoryException)
        {
            _log.Write(LogLevel.Warning, "VoiceStop", $"Voice stop callback failed: {TextRedaction.Redact(ex.Message)}");
        }
    }

    /// <summary>Captures an immutable state snapshot suitable for UI binding.</summary>
    public SessionStateSnapshot GetSnapshot()
    {
        lock (_stateLock)
        {
            return BuildSnapshotLocked();
        }
    }

    /// <summary>Queues a new goal execution onto the serialized session channel.</summary>
    public ValueTask StartGoalAsync(string goal, AppTarget? target = null, bool guideForRun = false, PendingVoiceWindow? voiceWindow = null)
    {
        ThrowIfDisposed();
        return _commands.Writer.WriteAsync(new SessionCommand.StartGoal(goal, target, guideForRun, voiceWindow));
    }

    /// <summary>
    /// Validates and enqueues a mid-run launcher steer command (redaction check, guide toggle handling,
    /// epoch bump, active turn cancellation, and seamless restart).
    /// </summary>
    public ValueTask SteerFromLauncherAsync(string rawText)
    {
        ThrowIfDisposed();
        return _commands.Writer.WriteAsync(new SessionCommand.Steer(rawText));
    }

    /// <summary>Marks whether the command launcher overlay is open (suppresses Esc emergency stop while typing).</summary>
    public void SetLauncherOpen(bool open)
    {
        lock (_stateLock)
        {
            _launcherOpen = open;
        }
    }

    /// <summary>
    /// Out-of-band Esc emergency stop: NEVER waits behind the serialized command channel.
    /// Immediately cancels active dispatch, shell jobs, planner requests, purges voice timeline + audio,
    /// releases held input, and returns control to the user.
    /// </summary>
    public async Task HandleEscapeEmergencyStopAsync()
    {
        bool shouldTrigger;
        lock (_stateLock)
        {
            shouldTrigger = !_launcherOpen && (_activeRunCts is not null || _phase is SessionPhase.Observing or SessionPhase.Thinking or SessionPhase.Confirming or SessionPhase.Executing or SessionPhase.Verifying or SessionPhase.Paused or SessionPhase.Escalating or SessionPhase.Listening);
            if (shouldTrigger)
            {
                _escapeInterruptions++;
            }
        }
        if (!shouldTrigger)
        {
            return;
        }
        await StopImmediateAsync("已按 Esc 紧急停止，控制权已交还给你。").ConfigureAwait(false);
    }

    /// <summary>Pauses mutating side effects via <see cref="LiveDispatchGate"/> without tearing down planning/audio.</summary>
    public ValueTask PauseAsync()
    {
        ThrowIfDisposed();
        return _commands.Writer.WriteAsync(new SessionCommand.Pause());
    }

    /// <summary>Resumes paused side effects.</summary>
    public ValueTask ResumeAsync()
    {
        ThrowIfDisposed();
        return _commands.Writer.WriteAsync(new SessionCommand.Resume());
    }

    /// <summary>Queues a clean session stop.</summary>
    public ValueTask StopAsync(string reason = "已停止，控制权已交还给你。")
    {
        ThrowIfDisposed();
        return _commands.Writer.WriteAsync(new SessionCommand.StopRun(reason));
    }

    /// <summary>Toggles Guide Mode (annotate without dispatching mutating clicks/keys).</summary>
    public ValueTask ToggleGuideModeAsync(bool? enabled = null)
    {
        ThrowIfDisposed();
        return _commands.Writer.WriteAsync(new SessionCommand.ToggleGuideMode(enabled));
    }

    /// <summary>Clears all active Guide Mode annotations.</summary>
    public ValueTask ClearAnnotationsAsync()
    {
        ThrowIfDisposed();
        return _commands.Writer.WriteAsync(new SessionCommand.ClearAnnotations());
    }

    /// <summary>Updates runtime preferences atomically.</summary>
    public void UpdatePreferences(Preferences preferences)
    {
        ArgumentNullException.ThrowIfNull(preferences);
        var validated = preferences.Validated();
        lock (_stateLock)
        {
            _preferences = validated;
            _guideMode = validated.GuideMode;
        }
        EmitState();
    }

    /// <summary>
    /// Executes the full step loop for <paramref name="goal"/> with fresh observation, Rust review,
    /// StepFence, ProgressGuard, ActionBatch, VisualCaretGate, CrossTurnLedger, DestructiveGuard,
    /// Guide Mode, OnGlide, and L1-to-L2 auto-escalation.
    /// </summary>
    public async Task<string?> PerformGoalAsync(
        string goal,
        Guid attemptId,
        AppTarget? target = null,
        bool guideForRun = false,
        PendingVoiceWindow? voiceWindow = null,
        CancellationToken ct = default)
    {
        string cleanGoal = TextRedaction.Trimmed(goal);
        if (cleanGoal.Length == 0)
        {
            return null;
        }

        var prefs = GetPreferences();
        bool effectiveGuide = guideForRun || prefs.GuideMode || _oneShotGuideForRun;
        var runGate = new LiveDispatchGate();
        LiveDispatchGate? previousGate = LiveDispatchGate.Current;
        LiveDispatchGate.Current = runGate;
        try
        {
        var delivered = new List<string>();
        int inAppEffects = 0;
        int itemDeletesCompleted = 0;
        int rejected = 0;
        bool groundingHasPlanned = false;
        bool unverifiedTypedCommand = false;
        string latestInput = string.Empty;
        string lastOutcome = string.Empty;
        string lastThought = string.Empty;
        Observation? lastFrame = null;

        lock (_stateLock)
        {
            _attemptId = attemptId;
            _activeGoal = cleanGoal;
            _step = 0;
            _lastError = null;
            _lastEscalationModel = null;
            _dispatchGate = runGate;
            _activeBatch?.Invalidate();
            _activeBatch = null;
            _textInputLicense = null;
            _r2DraftState = null;
            _lastConservativeR2SendPoint = null;
            _pendingVoiceWindow = voiceWindow;
            if (!_preserveLogicalSendTask)
            {
                _activeLogicalSendTaskId = Guid.NewGuid();
            }
            _preserveLogicalSendTask = false;
            _oneShotGuideForRun = false;
        }

        _progressGuard.Reset();
        _cycleDetector.Reset();
        _conditionalWaitBudget.Reset();
        _stepFence.Reset();
        _targetFrameBuffer.Disarm();

        // Fail-closed secure-desktop check before touching capture or automation.
        var secureStatus = _vault.QuerySecureDesktopStatus();
        if (secureStatus.IsSecure)
        {
            _voiceTimeline.Reset();
            throw new DiveError($"检测到锁屏或安全桌面（{secureStatus.Reason}），已停止执行。");
        }

        _longTermMemory.ObserveUserUtterance(cleanGoal, prefs.LongTermMemoryEnabled, _memoryPersistence);

        var history = _workingMemory.MergedHistory([], cleanGoal);
        string prefSummary = _longTermMemory.RelevantSummary(
            cleanGoal,
            target?.Name ?? string.Empty,
            _workingMemory.KeyEntities,
            prefs.LongTermMemoryEnabled);
        if (prefSummary.Length > 0)
        {
            history.Add($"【按需用户长期偏好（仅供参考，绝不覆盖安全确认）】{prefSummary}");
        }

        if (_destructiveGuard.SummaryForModel() is string closeReceipt)
        {
            history.Add(closeReceipt);
        }

        // Optional Dual-Brain System 2 planning for complex multi-stage goals.
        ulong planEpoch = _dualBrain.Blackboard.CurrentEpoch;
        if (prefs.DualBrainEnabled && !effectiveGuide && _dualBrain.IsAvailable && DualBrainRouter.RequiresDirectorPlan(cleanGoal))
        {
            var initialObs = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
            lastFrame = initialObs;
            try
            {
                var plan = await _dualBrain.PlanAsync(cleanGoal, initialObs, [target?.Name ?? initialObs.AppName], history, prefs.ActiveProvider.Capabilities.CoordinateSpace, ct).ConfigureAwait(false);
                if (_dualBrain.Blackboard.InstallPlan(plan, attemptId.ToString(), planEpoch, _dualBrainPersistence))
                {
                    history.Add($"【双脑总策略】{plan.Strategy}；阶段：{string.Join(" → ", plan.Subgoals.Select(s => s.Title))}");
                }
            }
            catch (DiveError ex)
            {
                _log.Write(LogLevel.Warning, "DualBrain", $"Planning skipped: {ex.Message}");
            }
        }

        var frame = lastFrame ?? await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
        lastFrame = frame;
        int maxSteps = Math.Clamp(prefs.MaxSteps, 1, 100);
        int maxStage = prefs.AutoEscalate ? DefaultMaxModelStage : 0;

        for (int step = 1; step <= maxSteps; step++)
        {
            ct.ThrowIfCancellationRequested();
            EnsureCurrentAttempt(attemptId);
            await runGate.WaitAsync(ct).ConfigureAwait(false);

            lock (_stateLock)
            {
                _step = step;
                _phase = SessionPhase.Observing;
            }
            EmitState();

            var freshWin = await GetSafeFreshWindowAsync(frame.WindowId, ct).ConfigureAwait(false);
            if (freshWin is null || freshWin.IsSecureDesktop || freshWin.IsSelfProcess || freshWin.IsCloaked)
            {
                _voiceTimeline.Reset();
                _cycleDetector.Reset();
                throw new DiveError("前台窗口已不可用、被遮挡或进入安全桌面，已停止。");
            }

            bool windowChanged = freshWin.WindowHandle != frame.WindowId
                || freshWin.ProcessId != frame.ProcessId
                || !string.Equals(freshWin.Title, frame.Accessibility.WindowTitle, StringComparison.Ordinal);
            if (step > 1 || windowChanged)
            {
                frame = await ObserveWindowAsync(freshWin, ct).ConfigureAwait(false);
                lastFrame = frame;
                if (windowChanged)
                {
                    _cycleDetector.Reset();
                }
            }

            _voiceTimeline.RecordObservation(frame, _codec, isCancelled: () => ct.IsCancellationRequested);

            // Advance R2 post-draft observation if the previous step typed and verified echo.
            if (_r2DraftState is { EchoVerified: true } draft)
            {
                var updatedDraft = draft.TryObservePostDraftFrame(frame, step, codec: _codec);
                if (updatedDraft is not null)
                {
                    _r2DraftState = updatedDraft;
                    _crossTurnLedger.MarkPostDraftObserved(
                        _activeLogicalSendTaskId,
                        frame.ProcessId,
                        frame.WindowId,
                        step,
                        VisualCaretGate.ComputeHeaderFingerprint(frame.Picture, frame.EffectiveWindowBounds, frame.Bounds, _codec));
                }
                else if (step > draft.StepTyped)
                {
                    _r2DraftState = null;
                }
            }

            var stepKey = _stepFence.Observe(attemptId, step, frame.CapturedAt);
            ulong turnVoiceReleaseEpoch = VoiceReleaseEpoch;

            // Evaluate L1->L2 auto-escalation & phase-boundary-locked fallback.
            int nextStage = _progressGuard.EvaluateModelStage(
                maxStage: maxStage,
                autoEscalate: prefs.AutoEscalate,
                needsEvidence: false,
                needsDetail: false,
                rejectedCount: rejected,
                practiceMode: false,
                groundingHasPlanned: groundingHasPlanned,
                out string routeReason);
            if (nextStage != _progressGuard.CurrentModelStage)
            {
                bool escalating = nextStage > _progressGuard.CurrentModelStage;
                _progressGuard.ResetForModelEscalation(nextStage);
                _cycleDetector.Reset();
                _activeBatch?.Invalidate();
                _activeBatch = null;
                lock (_stateLock)
                {
                    _phase = SessionPhase.Escalating;
                    if (escalating)
                    {
                        _lastEscalationModel = prefs.EffectiveGroundingModel.Length > 0 ? prefs.EffectiveGroundingModel : "L2-escalated";
                    }
                    _statusBanner = escalating ? "已自动升级模型核实或纠偏" : "已恢复主模型";
                }
                _log.Write(LogLevel.Information, "Routing", $"Model stage -> {nextStage} ({routeReason})");
                EmitState();
            }

            // Try popping next micro-batch step with mandatory fresh WindowSnapshot + CoreFfiClient.Review().
            CoreAction? action = null;
            ReviewResult? preVerifiedReview = null;
            if (_activeBatch is { IsEmpty: false } batch)
            {
                var batchStep = batch.NextVerified(
                    frame,
                    freshWin,
                    _ffiClient,
                    _platformPolicy,
                    runGate.Generation,
                    _textInputLicense,
                    secureEventInput: _vault.QuerySecureDesktopStatus().IsSecure,
                    strictMode: prefs.Strict,
                    explicitText: true);
                if (batchStep.Approved && batchStep.Action is not null)
                {
                    action = batchStep.Action;
                    preVerifiedReview = batchStep.Review;
                }
                else
                {
                    _activeBatch = null;
                    if (!string.IsNullOrEmpty(batchStep.AbortReason))
                    {
                        history.Add($"[批量中断] {batchStep.AbortReason}");
                    }
                }
            }

            if (action is null)
            {
                lock (_stateLock)
                {
                    _phase = SessionPhase.Thinking;
                }
                EmitState();

                TemporalKeyframeWindow? temporal = null;
                if (_pendingVoiceWindow is not null)
                {
                    temporal = _voiceTimeline.BuildWindow(_pendingVoiceWindow, frame, _lastNonWaitActionTicks == 0 ? null : _lastNonWaitActionTicks);
                }

                var req = new PlannerRequest(
                    AttemptId: attemptId,
                    Step: step,
                    ModelStage: _progressGuard.CurrentModelStage,
                    Goal: cleanGoal,
                    Frame: frame,
                    History: history.ToArray(),
                    DeadZoneSummary: _progressGuard.DeadZoneSummary(frame, prefs.ActiveProvider.Capabilities.CoordinateSpace),
                    TemporalWindow: temporal,
                    GuideMode: effectiveGuide,
                    StrictMode: prefs.Strict);

                bool isSensitiveSurface = _vault.QuerySecureDesktopStatus().IsSecure
                    || _platformPolicy.IsProtectedApp(frame.BundleOrAppId)
                    || frame.LimitedSharing
                    || frame.Accessibility.Secure
                    || frame.Accessibility.FocusedRole.IsProtectedInput();
                if (isSensitiveSurface)
                {
                    _targetFrameBuffer.Disarm();
                    _cycleDetector.Reset();
                }

                CancellationTokenSource? planningProbeCts = null;
                Task? planningProbeTask = null;
                if (!effectiveGuide
                    && !isSensitiveSurface
                    && (IsDynamicTrackingGoal(cleanGoal) || _inputInjector.HasHeldMouseButton || _visualFollowController.IsActive)
                    && frame.Picture.Width >= TrackerFrame.MinDimension
                    && frame.Picture.Height >= TrackerFrame.MinDimension)
                {
                    _targetFrameBuffer.Arm();
                    planningProbeCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    var refSize = new ScreenSize(frame.Picture.Width, frame.Picture.Height);
                    planningProbeTask = RunPlanningProbeLoopAsync(freshWin, frame.BundleOrAppId, refSize, planningProbeCts.Token);
                }
                else
                {
                    _targetFrameBuffer.Disarm();
                }

                PlannerResponse resp;
                try
                {
                    resp = await _planner.PlanNextAsync(req, ct).ConfigureAwait(false);
                }
                finally
                {
                    if (planningProbeCts is not null)
                    {
                        await planningProbeCts.CancelAsync().ConfigureAwait(false);
                        if (planningProbeTask is not null)
                        {
                            try { await planningProbeTask.ConfigureAwait(false); }
                            catch (OperationCanceledException) { }
                        }
                        planningProbeCts.Dispose();
                    }
                }
                ct.ThrowIfCancellationRequested();
                EnsureCurrentAttempt(attemptId);

                // VoiceReleaseEpoch Site 1: right after planner returns.
                if (TryConsumeVoiceReleaseInterrupt(turnVoiceReleaseEpoch, history))
                {
                    frame = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
                    lastFrame = frame;
                    continue;
                }

                groundingHasPlanned = true;
                lastThought = resp.Thought;

                if (_r2DraftState is { EchoVerified: true } postPlanDraft)
                {
                    var updatedAfterPlan = postPlanDraft.TryObservePostDraftFrame(frame, step, codec: _codec);
                    if (updatedAfterPlan is not null)
                    {
                        _r2DraftState = updatedAfterPlan;
                    }
                    else if (step > postPlanDraft.StepTyped)
                    {
                        _r2DraftState = null;
                    }
                }

                if (resp.Actions.Count == 0)
                {
                    throw new ModelFormatError("规划器未返回有效动作。");
                }

                action = resp.Actions[0];
                if (action.Kind != ActionKind.Follow)
                {
                    _targetFrameBuffer.Disarm();
                }
                if (resp.Actions.Count >= 2 && !effectiveGuide)
                {
                    _activeBatch = ActionBatch.TryCreate(resp.Actions, frame, runGate.Generation, _vault.QuerySecureDesktopStatus().IsSecure, _platformPolicy);
                }
            }

            // Translate hotkeys strictly BEFORE CoreFfiClient.Validate / CoreFfiClient.Review
            // (skipped for batch steps already translated and reviewed by ActionBatch.NextVerified).
            if (preVerifiedReview is null && action.Kind == ActionKind.Key && action.Keys is { Count: > 0 } rawKeys)
            {
                var translated = _platformPolicy.TranslateHotkeys(rawKeys, frame.BundleOrAppId);
                action = action with { Keys = translated };
            }

            // Terminal actions.
            if (action.Kind == ActionKind.Done)
            {
                lastOutcome = TextRedaction.Redact(action.Summary ?? "已完成。");
                _workingMemory.RecordTurn(cleanGoal, frame.AppName, frame.BundleOrAppId, delivered, RunState.Completed, lastOutcome, lastThought, inAppEffects);
                lock (_stateLock)
                {
                    _phase = SessionPhase.Completed;
                    _statusBanner = lastOutcome;
                }
                EmitState();
                return lastOutcome;
            }
            if (action.Kind == ActionKind.Ask)
            {
                string q = TextRedaction.Redact(action.Question ?? "请补充下一步说明。");
                _workingMemory.RecordTurn(cleanGoal, frame.AppName, frame.BundleOrAppId, delivered, RunState.Question, q, lastThought, inAppEffects);
                lock (_stateLock)
                {
                    _phase = SessionPhase.Paused;
                    _statusBanner = q;
                }
                EmitState();
                return q;
            }

            // Guide Mode annotations (never dispatch mutating effects).
            if (action.Kind == ActionKind.Annotate)
            {
                var item = action.ToAnnotationItem(frame.EffectiveWindowBounds);
                if (item is not null)
                {
                    lock (_stateLock)
                    {
                        _annotations.Add(item);
                    }
                    OnAnnotate?.Invoke([item], frame.EffectiveWindowBounds);
                    EmitState();
                }
                _stepFence.Authorize(action, stepKey, ct);
                _stepFence.Consume(stepKey, action, ct);
                _stepFence.Finish(stepKey);
                continue;
            }
            if (action.Kind == ActionKind.ClearAnnotations)
            {
                ClearAnnotationsInternal();
                _stepFence.Authorize(action, stepKey, ct);
                _stepFence.Consume(stepKey, action, ct);
                _stepFence.Finish(stepKey);
                continue;
            }
            if (effectiveGuide && action.HasEffect)
            {
                rejected++;
                var hintItem = CreateGuideHintAnnotation(action, frame);
                if (hintItem is not null)
                {
                    lock (_stateLock)
                    {
                        _annotations.Add(hintItem);
                    }
                    OnAnnotate?.Invoke([hintItem], frame.EffectiveWindowBounds);
                    EmitState();
                }
                if (rejected > 2)
                {
                    throw new DiveError("当前处于引导模式（只标不点），未执行实际操作。");
                }
                history.Add($"当前处于引导模式（只标不点），不允许执行 {action.Kind}。请改用 annotate 在画面标注目标位置，或用 done / ask 回复用户。");
                continue;
            }

            // Block redundant stagnant repeat clicks.
            if (_progressGuard.UselessRepeat(action, frame))
            {
                var verdict = _progressGuard.RecordBlockedRepeat(action, frame);
                history.Add($"[BLOCKED · 未执行] 该位置点击已多次无变化（{verdict.Kind}），请更换方案或使用快捷键。");
                if (verdict.Kind == BlockedRepeatVerdictKind.Exhausted)
                {
                    throw new DiveError("重复点击同一无效位置已达上限，已停止。");
                }
                continue;
            }

            // Track 2 triple printable-key gate (R0 requiresTextFocus + R2 highRiskOpaqueNow ConfirmRequired).
            TextInputDecision? textDecision = null;
            bool secureNow = _vault.QuerySecureDesktopStatus().IsSecure;
            if (action.Kind == ActionKind.Text)
            {
                if (_textInputLicense is null
                    && !prefs.Strict
                    && OpaqueTaskContext.IsSameTargetContinuation(cleanGoal)
                    && TextInputGate.Classify(frame, secureEventInput: secureNow, platformPolicy: _platformPolicy) == AxSurfaceCapability.R2VerifiedOpaqueZeroAx
                    && !TextInputGate.IsHighRiskOpaqueEnvironment(frame.BundleOrAppId, frame.Accessibility.WindowTitle, cleanGoal, _platformPolicy)
                    && _crossTurnLedger.TryGetValidOpaqueContext(frame, _codec, _inputInjector) is OpaqueTaskContext validCtx)
                {
                    _textInputLicense = TextInputGate.MakeOpaqueEditStateLicense(frame, validCtx.EditorBand);
                }
                textDecision = TextInputGate.Evaluate(
                    action.Text ?? string.Empty,
                    frame,
                    _textInputLicense,
                    secureEventInput: secureNow,
                    strictMode: prefs.Strict,
                    goal: cleanGoal,
                    platformPolicy: _platformPolicy);
                if (!textDecision.Allowed && textDecision.DenyReason != TextInputDenyReason.ConfirmRequired)
                {
                    rejected++;
                    history.Add($"[BLOCKED · 输入门禁] 当前未能确认安全可编辑焦点（{textDecision.DenyReason}），请先点击目标输入框并核实焦点。");
                    if (rejected > 2) throw new DiveError($"无法确认安全输入焦点（{textDecision.DenyReason}），已停止。");
                    continue;
                }
            }
            else if (TextInputGate.RequiresTextFocusForKey(action))
            {
                textDecision = TextInputGate.EvaluateKeyAction(
                    action,
                    frame,
                    _textInputLicense,
                    secureEventInput: secureNow,
                    strictMode: prefs.Strict,
                    goal: cleanGoal,
                    platformPolicy: _platformPolicy);
                if (!textDecision.Allowed && textDecision.DenyReason != TextInputDenyReason.ConfirmRequired)
                {
                    rejected++;
                    history.Add($"[BLOCKED · 按键门禁] 可打印字符或粘贴快捷键要求已验证的可编辑焦点（{textDecision.DenyReason}），已拒绝执行。");
                    if (rejected > 2) throw new DiveError($"可打印字符或粘贴快捷键未获输入焦点授权（{textDecision.DenyReason}），已停止。");
                    continue;
                }
            }

            bool isSending = IsSendingAction(action, frame, lastThought);
            if (isSending && (!TextInputGate.CanSendOnR2(_r2DraftState, out string r2BlockReason)
                || _crossTurnLedger.HasBlockingDraft(_activeLogicalSendTaskId, frame.ProcessId, frame.WindowId)))
            {
                string blockMsg = !string.IsNullOrEmpty(r2BlockReason)
                    ? r2BlockReason
                    : "草稿回显或收件人核对尚未完成，已阻止直接发送。";
                rejected++;
                history.Add($"[BLOCKED · 未执行] {blockMsg}");
                if (rejected > 2) throw new DiveError(blockMsg);
                continue;
            }

            string effectiveDraft = string.IsNullOrWhiteSpace(latestInput) ? (_crossTurnLedger.LastOpaqueContext?.PendingDraft ?? string.Empty) : latestInput;
            string sendScope = CrossTurnLedger.BuildScopeKey(frame.ProcessId, frame.Accessibility.WindowTitle, effectiveDraft);
            if (isSending && !string.IsNullOrWhiteSpace(effectiveDraft) && _crossTurnLedger.HasDuplicateSend(sendScope, _activeLogicalSendTaskId))
            {
                throw new DiveError("相同内容已有一次提交操作，请手动查看结果，未再次提交。");
            }

            // DestructiveGuard close/delete check.
            string targetRole = frame.Accessibility.FocusedCanonicalRole;
            string targetLabel = ResolveActionLabel(action, frame);
            if (action.Kind == ActionKind.Close && action.CloseTargetValue is CloseTarget ctVal)
            {
                var closeCheck = _destructiveGuard.EvaluateClose(
                    ctVal.ToMenuIntent(),
                    DestructiveSnapshot.FromObservation(frame),
                    named: !string.IsNullOrWhiteSpace(action.App),
                    utterance: cleanGoal,
                    voiceEpoch: _voiceEpoch,
                    speechStartedUptimeNs: _pendingVoiceWindow?.OnsetTicks ?? _clock.NowUptimeNs);
                if (!closeCheck.IsAllowed)
                {
                    throw new DiveError(closeCheck.Reason);
                }
            }

            bool isItemDelete = DestructiveGuard.IsItemDeleteAction(action, targetRole, targetLabel);
            var delCheck = DestructiveGuard.EvaluateItemDelete(action, targetRole, targetLabel, itemDeletesCompleted, cleanGoal);
            if (delCheck.IsHardBlocked)
            {
                throw new DiveError(delCheck.Reason);
            }

            // Rust core safety review (re-verified even if batch didn't run).
            bool isTerminalApp = _platformPolicy.IsTerminalApp(frame.BundleOrAppId, freshWin.ExecutablePath);
            var review = preVerifiedReview ?? _ffiClient.Review(new LocalReview
            {
                Action = action,
                Bundle = frame.BundleOrAppId,
                Role = targetRole,
                Label = targetLabel,
                Secure = frame.Accessibility.Secure || _vault.QuerySecureDesktopStatus().IsSecure,
                Strict = prefs.Strict,
                ExpectedApp = true,
                ExplicitText = true,
                UnverifiedTerminal = isTerminalApp || unverifiedTypedCommand,
            }, _platformPolicy.Platform);

            // HARD_BLOCK invariant: userConfirmed NEVER overrides HardBlock / ReviewDecision.Block!
            if (review.IsHardBlocked)
            {
                _voiceTimeline.Reset();
                _cycleDetector.Reset();
                _targetFrameBuffer.Disarm();
                throw new DiveError(string.IsNullOrWhiteSpace(review.Reason) ? "操作已被核心安全策略硬阻止。" : review.Reason);
            }

            bool needsConfirm = review.Decision == ReviewDecision.Confirm
                || delCheck.Kind == DestructiveDecisionKind.BlockDuplicateTurn
                || textDecision?.DenyReason == TextInputDenyReason.ConfirmRequired;
            // User preferences may never suppress a Confirm verdict (including High-risk actions).
            if (needsConfirm)
            {
                lock (_stateLock)
                {
                    _phase = SessionPhase.Confirming;
                }
                EmitState();

                var card = new ReviewCard(
                    Title: isSending ? "确认提交操作" : (isItemDelete ? "确认再次删除" : "确认下一步"),
                    Detail: frame.FormatEvidence(action, prefs.ActiveProvider.Capabilities.CoordinateSpace),
                    Reason: delCheck.Kind == DestructiveDecisionKind.BlockDuplicateTurn ? delCheck.Reason : review.Reason,
                    AppTitle: $"{frame.AppName}  {frame.Accessibility.WindowTitle}",
                    Action: action,
                    Point: action.Point,
                    Risk: isItemDelete ? RiskLevel.High : review.EffectiveRisk,
                    HardBlocked: false);

                bool userConfirmed = OnRequestApproval is not null
                    && await OnRequestApproval(card, ct).ConfigureAwait(false);

                // Re-check immutable hard-block after user confirmation returns.
                var finalDecision = DestructiveGuard.EnforceImmutableHardBlock(review, userConfirmed);
                if (finalDecision != ReviewDecision.Allow)
                {
                    _targetFrameBuffer.Disarm();
                    throw new DiveError("操作未获确认或已被核心安全策略阻止。");
                }

                // Mandatory post-approval fresh observation + CheckMismatch(afterReview: true)
                // for Text, Follow, or any action.HasEffect action (fail closed on any mismatch).
                if (action.Kind is ActionKind.Text or ActionKind.Follow || action.HasEffect)
                {
                    var freshAfterApprovalWin = await GetSafeFreshWindowAsync(frame.WindowId, ct).ConfigureAwait(false);
                    if (freshAfterApprovalWin is null
                        || freshAfterApprovalWin.IsCloaked
                        || freshAfterApprovalWin.IsSelfProcess
                        || freshAfterApprovalWin.IsSecureDesktop)
                    {
                        _targetFrameBuffer.Disarm();
                        throw new DiveError("确认期间目标窗口已失效或进入安全桌面，已取消执行。");
                    }
                    var freshAfterApproval = await ObserveWindowAsync(freshAfterApprovalWin, ct).ConfigureAwait(false);
                    Observation.MismatchKind? postApprovalMismatch = frame.CheckMismatch(freshAfterApproval, action, afterReview: true);
                    if (postApprovalMismatch.HasValue)
                    {
                        _targetFrameBuffer.Disarm();
                        _activeBatch?.Invalidate();
                        _activeBatch = null;
                        throw new DiveError($"确认期间画面或窗口已变化（{postApprovalMismatch.Value}），已取消执行。");
                    }
                    freshWin = freshAfterApprovalWin;
                }
            }

            // Conditional-wait budget check for compound conditional goals.
            if (action.Kind == ActionKind.Wait && ProgressGuard.IsCompoundConditionalGoal(cleanGoal))
            {
                string? timeoutMsg = _conditionalWaitBudget.RecordPoll(_clock.NowUptimeNs);
                if (timeoutMsg is not null)
                {
                    _targetFrameBuffer.Disarm();
                    _workingMemory.RecordTurn(cleanGoal, frame.AppName, frame.BundleOrAppId, delivered, RunState.Question, timeoutMsg, lastThought, inAppEffects);
                    lock (_stateLock)
                    {
                        _phase = SessionPhase.Paused;
                        _statusBanner = timeoutMsg;
                    }
                    EmitState();
                    return timeoutMsg;
                }
            }
            else if (action.Kind != ActionKind.Wait)
            {
                _conditionalWaitBudget.Reset();
            }

            // StepFence authorize -> lightweight pre-verify -> consume.
            _stepFence.Authorize(action, stepKey, ct);
            _progressGuard.BeforeAction(action, frame);

            var preCheckOk = await LightweightPreVerifyAsync(frame, action, runGate, ct).ConfigureAwait(false);
            if (!preCheckOk)
            {
                _targetFrameBuffer.Disarm();
                _activeBatch?.Invalidate();
                _activeBatch = null;
                history.Add("[目标已变动] 派发前轻量校验检测到窗口或焦点变化，本次未派发操作。");
                continue;
            }

            PreDispatchSafetyCheck perChunkGuard = token => CheckPerChunkSafetyAsync(frame, runGate, turnVoiceReleaseEpoch, token);

            // Dedicated fail-closed execution path for ActionKind.Follow (BOTH hold==true and hold==false).
            if (action.Kind == ActionKind.Follow)
            {
                bool holdButton = action.Hold ?? true;
                if (_vault.QuerySecureDesktopStatus().IsSecure
                    || _platformPolicy.IsProtectedApp(frame.BundleOrAppId)
                    || frame.LimitedSharing
                    || frame.Accessibility.Secure
                    || freshWin.IsSecureDesktop
                    || freshWin.IsCloaked
                    || freshWin.IsSelfProcess
                    || freshWin.WindowHandle != frame.WindowId
                    || freshWin.ProcessId != frame.ProcessId)
                {
                    _targetFrameBuffer.Disarm();
                    _voiceTimeline.Reset();
                    _cycleDetector.Reset();
                    throw new DiveError("视觉跟随在凭证库、受保护应用、安全桌面或受限共享下已被阻止。");
                }
                if (action.Point is not UnitPoint anchorUnit)
                {
                    _targetFrameBuffer.Disarm();
                    throw new DiveError("视觉跟随缺少起始坐标。");
                }
                var anchorGlobal = anchorUnit.ToGlobal(frame.Bounds);
                var followHit = await _accessibilityTree.HitTestAsync(freshWin, anchorGlobal, ct).ConfigureAwait(false);
                if (followHit?.IsProtectedInput == true)
                {
                    _targetFrameBuffer.Disarm();
                    _voiceTimeline.Reset();
                    _cycleDetector.Reset();
                    throw new DiveError("目标为受保护密码输入框，已阻止视觉跟随并清理缓存画面。");
                }

                // VoiceReleaseEpoch Site 2: before StepFence consume.
                if (TryConsumeVoiceReleaseInterrupt(turnVoiceReleaseEpoch, history))
                {
                    frame = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
                    lastFrame = frame;
                    continue;
                }

                _stepFence.Consume(stepKey, action, ct);
                await LiveDispatchGate.BeforeInputAsync(frame, anchorGlobal, runGate.Generation, ct: ct).ConfigureAwait(false);
                EnsureCurrentAttempt(attemptId);

                // VoiceReleaseEpoch Site 3: after BeforeInputAsync, before pre-probe & StartAsync.
                if (TryConsumeVoiceReleaseInterrupt(turnVoiceReleaseEpoch, history))
                {
                    _stepFence.Finish(stepKey);
                    frame = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
                    lastFrame = frame;
                    continue;
                }

                TrackerFrame? refTrackerOpt = TrackerFrame.From(frame.Picture, frame.Bounds);
                if (refTrackerOpt is not TrackerFrame refTracker)
                {
                    _targetFrameBuffer.Disarm();
                    _stepFence.Finish(stepKey);
                    throw new DiveError("视觉跟随参考帧无效，未启动追踪。");
                }

                var exactSize = new ScreenSize(refTracker.Width, refTracker.Height);
                var preProbe = await _screenCapture.CaptureExactSizeProbeAsync(freshWin, exactSize, ct).ConfigureAwait(false);
                if (preProbe is null || preProbe.Frame.IsBlankOrProtected)
                {
                    _targetFrameBuffer.Disarm();
                    _stepFence.Finish(stepKey);
                    history.Add($"第{step}步：视觉跟随启动前探针帧不可用（probe_unavailable），未执行按住。请核对最新画面后继续。");
                    frame = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
                    lastFrame = frame;
                    continue;
                }

                TrackerFrame? freshTrackerOpt = TrackerFrame.From(preProbe.Frame, preProbe.FrameBoundsPx);
                if (freshTrackerOpt is not TrackerFrame freshTracker)
                {
                    _targetFrameBuffer.Disarm();
                    _stepFence.Finish(stepKey);
                    history.Add($"第{step}步：视觉跟随启动前探针帧构造失败（probe_unavailable），未执行按住。");
                    frame = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
                    lastFrame = frame;
                    continue;
                }

                if (!_targetFrameBuffer.IsArmed)
                {
                    _targetFrameBuffer.Arm();
                }
                _targetFrameBuffer.Push(freshTracker);
                var bootstrapFrames = _targetFrameBuffer.Snapshot();

                var followButton = action.Button switch
                {
                    "right" => PointerButton.Right,
                    "middle" => PointerButton.Middle,
                    _ => PointerButton.Left,
                };
                double maxDurSec = Math.Clamp(
                    (action.DurationMs ?? (int)(VisualFollowSession.DefaultDurationSeconds * 1000)) / 1000.0,
                    VisualFollowSession.MinDurationSeconds,
                    VisualFollowSession.MaxDurationSeconds);
                double? boxW = action.W.HasValue ? action.W.Value / 1000.0 * frame.Bounds.Width : null;
                double? boxH = action.H.HasValue ? action.H.Value / 1000.0 * frame.Bounds.Height : null;

                lock (_stateLock)
                {
                    _phase = SessionPhase.Executing;
                }
                EmitState();

                VisualFollowStartOutcome startOutcome;
                try
                {
                    startOutcome = await _visualFollowController.StartAsync(
                        refTracker,
                        bootstrapFrames,
                        anchorGlobal,
                        holdButton,
                        followButton,
                        maxDurSec,
                        perChunkGuard,
                        action.Label,
                        boxW,
                        boxH,
                        ct).ConfigureAwait(false);
                }
                catch (DiveError) when (HasVoiceReleaseChanged(turnVoiceReleaseEpoch))
                {
                    await _visualFollowController.StopAsync(VisualFollowStopReason.SpeechRelease, ct: CancellationToken.None).ConfigureAwait(false);
                    TryConsumeVoiceReleaseInterrupt(turnVoiceReleaseEpoch, history);
                    _stepFence.Finish(stepKey);
                    EnsureCurrentAttempt(attemptId);
                    frame = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
                    lastFrame = frame;
                    continue;
                }

                EnsureCurrentAttempt(attemptId);
                // VoiceReleaseEpoch Site 4: immediately after StartAsync returns.
                if (TryConsumeVoiceReleaseInterrupt(turnVoiceReleaseEpoch, history))
                {
                    await _visualFollowController.StopAsync(VisualFollowStopReason.SpeechRelease, startOutcome.Owner, CancellationToken.None).ConfigureAwait(false);
                    _stepFence.Finish(stepKey);
                    frame = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
                    lastFrame = frame;
                    continue;
                }

                if (!startOutcome.Accepted || startOutcome.Owner is not Guid followOwner)
                {
                    _targetFrameBuffer.Disarm();
                    _stepFence.Finish(stepKey);
                    history.Add($"第{step}步：视觉跟随未启动（{startOutcome.RejectReason ?? "rejected"}），已安全回退。");
                    frame = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
                    lastFrame = frame;
                    continue;
                }

                using var watchdogCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                Task watchdogTask = RunFollowWatchdogLoopAsync(followOwner, watchdogCts.Token);
                VisualFollowStopReason? endReason = null;
                try
                {
                    // 20 Hz active follow loop with VoiceReleaseEpoch Site 5 checks before and after probe capture.
                    while (_visualFollowController.IsActive)
                    {
                        if (ct.IsCancellationRequested || !IsCurrentAttempt(attemptId))
                        {
                            endReason = await _visualFollowController.StopAsync(VisualFollowStopReason.GateCancelled, followOwner, CancellationToken.None).ConfigureAwait(false);
                            break;
                        }
                        if (HasVoiceReleaseChanged(turnVoiceReleaseEpoch))
                        {
                            endReason = await _visualFollowController.StopAsync(VisualFollowStopReason.SpeechRelease, followOwner, CancellationToken.None).ConfigureAwait(false);
                            break;
                        }
                        if (!runGate.IsOpen
                            || _vault.QuerySecureDesktopStatus().IsSecure
                            || _platformPolicy.IsProtectedApp(frame.BundleOrAppId))
                        {
                            endReason = await _visualFollowController.StopAsync(VisualFollowStopReason.GateCancelled, followOwner, CancellationToken.None).ConfigureAwait(false);
                            break;
                        }
                        var fgNow = await _workspace.GetForegroundWindowAsync(ct).ConfigureAwait(false);
                        if (fgNow is null
                            || fgNow.IsCloaked
                            || fgNow.IsSelfProcess
                            || fgNow.IsSecureDesktop
                            || fgNow.ProcessId != frame.ProcessId
                            || fgNow.WindowHandle != frame.WindowId)
                        {
                            endReason = await _visualFollowController.StopAsync(VisualFollowStopReason.GeometryChanged, followOwner, CancellationToken.None).ConfigureAwait(false);
                            break;
                        }

                        var probe = await _screenCapture.CaptureExactSizeProbeAsync(fgNow, exactSize, ct).ConfigureAwait(false);
                        if (ct.IsCancellationRequested || !IsCurrentAttempt(attemptId))
                        {
                            endReason = await _visualFollowController.StopAsync(VisualFollowStopReason.GateCancelled, followOwner, CancellationToken.None).ConfigureAwait(false);
                            break;
                        }
                        if (HasVoiceReleaseChanged(turnVoiceReleaseEpoch))
                        {
                            endReason = await _visualFollowController.StopAsync(VisualFollowStopReason.SpeechRelease, followOwner, CancellationToken.None).ConfigureAwait(false);
                            break;
                        }
                        if (probe is null || probe.Frame.IsBlankOrProtected)
                        {
                            endReason = await _visualFollowController.StopAsync(VisualFollowStopReason.InsufficientTexture, followOwner, CancellationToken.None).ConfigureAwait(false);
                            break;
                        }

                        var obsOutcome = await _visualFollowController.OnPictureFrameAsync(probe.Frame, probe.FrameBoundsPx, perChunkGuard, ct).ConfigureAwait(false);
                        if (!obsOutcome.Continued)
                        {
                            endReason = obsOutcome.StopReason;
                            break;
                        }
                        await _clock.DelayAsync(TimeSpan.FromMilliseconds(FollowLoopPeriodMs), ct).ConfigureAwait(false);
                    }
                }
                finally
                {
                    await watchdogCts.CancelAsync().ConfigureAwait(false);
                    try { await watchdogTask.ConfigureAwait(false); }
                    catch (OperationCanceledException) { }
                    _targetFrameBuffer.Disarm();
                    await _visualFollowController.StopAsync(endReason ?? VisualFollowStopReason.Closed, followOwner, CancellationToken.None).ConfigureAwait(false);
                    _stepFence.Finish(stepKey);
                }

                inAppEffects++;
                _lastNonWaitActionTicks = _clock.NowUptimeNs;
                delivered.Add(TextRedaction.Compact(frame.FormatEvidence(action, prefs.ActiveProvider.Capabilities.CoordinateSpace), 48));
                VisualFollowSnapshot followSnap = _visualFollowController.GetSnapshot();
                VisualFollowStopReason resolvedEndReason = endReason ?? followSnap.StopReason ?? VisualFollowStopReason.Closed;
                if (HasVoiceReleaseChanged(turnVoiceReleaseEpoch))
                {
                    TryConsumeVoiceReleaseInterrupt(turnVoiceReleaseEpoch, history);
                }
                else
                {
                    history.Add($"第{step}步：视觉跟随结束（{resolvedEndReason}）。");
                }

                Observation beforeFollowFrame = frame;
                Observation followAfterFrame = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
                frame = followAfterFrame;
                lastFrame = followAfterFrame;

                bool skipFollowAccept = HasVoiceReleaseChanged(turnVoiceReleaseEpoch)
                    || resolvedEndReason is VisualFollowStopReason.SpeechRelease
                        or VisualFollowStopReason.SpeechStop
                        or VisualFollowStopReason.EscapeKey
                        or VisualFollowStopReason.ExternalStop
                        or VisualFollowStopReason.GateCancelled
                        or VisualFollowStopReason.Superseded
                        or VisualFollowStopReason.Closed;
                if (!skipFollowAccept)
                {
                    ActionFeedbackEvidence followEvidence = resolvedEndReason switch
                    {
                        VisualFollowStopReason.Timeout => followSnap.SamplesTracked > 0
                            ? ActionFeedbackEvidence.Target
                            : ActionFeedbackEvidence.Unchanged,
                        VisualFollowStopReason.Lost
                            or VisualFollowStopReason.Ambiguous
                            or VisualFollowStopReason.Stall
                            or VisualFollowStopReason.OutOfBounds
                            or VisualFollowStopReason.GeometryChanged => followSnap.SamplesTracked >= 2
                                ? ActionFeedbackEvidence.Target
                                : ActionFeedbackEvidence.Unchanged,
                        VisualFollowStopReason.DispatchError
                            or VisualFollowStopReason.InsufficientTexture
                            or VisualFollowStopReason.StaleReference => ActionFeedbackEvidence.Unchanged,
                        _ => ActionFeedbackEvidence.Unchanged,
                    };
                    var followFeedback = new ActionFeedbackResult(
                        followAfterFrame,
                        followEvidence,
                        Samples: Math.Max(1, followSnap.SamplesTracked),
                        Change: followEvidence == ActionFeedbackEvidence.Target ? 1.0 : 0.0,
                        Kind: ActionKind.Follow);
                    bool followProgressed = _progressGuard.Accept(
                        followFeedback,
                        beforeFollowFrame,
                        action,
                        shellExitCode: null,
                        riskLevel: review.EffectiveRisk,
                        targetRole: targetRole,
                        targetLabel: targetLabel,
                        hitFrame: followHit?.Frame,
                        isWindowControlHit: followHit?.WindowControl == true,
                        axTargetDisabled: false,
                        isWindowChrome: followHit?.WindowControl == true);

                    bool followScrubVisualSample = _vault.QuerySecureDesktopStatus().IsSecure
                        || _platformPolicy.IsProtectedApp(beforeFollowFrame.BundleOrAppId)
                        || _platformPolicy.IsProtectedApp(followAfterFrame.BundleOrAppId)
                        || beforeFollowFrame.LimitedSharing
                        || followAfterFrame.LimitedSharing
                        || beforeFollowFrame.Accessibility.Secure
                        || followAfterFrame.Accessibility.Secure
                        || beforeFollowFrame.Accessibility.FocusedRole.IsProtectedInput()
                        || followAfterFrame.Accessibility.FocusedRole.IsProtectedInput()
                        || beforeFollowFrame.Picture.IsBlankOrProtected
                        || followAfterFrame.Picture.IsBlankOrProtected
                        || followAfterFrame.Picture.SampleLuma.Length == 0
                        || followAfterFrame.Picture.SampleLuma.Length > CoreNative.MaxDeltaBytes;
                    if (followScrubVisualSample)
                    {
                        _cycleDetector.Reset();
                    }
                    bool followIsHighRisk = review.EffectiveRisk == RiskLevel.High
                        || needsConfirm
                        || isSending
                        || isItemDelete
                        || holdButton
                        || isTerminalApp
                        || followHit?.WindowControl == true
                        || ProgressGuard.IsDeleteOrSendingClick(action, beforeFollowFrame, targetLabel)
                        || TextInputGate.IsHighRiskOpaqueEnvironment(beforeFollowFrame.BundleOrAppId, beforeFollowFrame.Accessibility.WindowTitle, cleanGoal, _platformPolicy)
                        || TextInputGate.IsHighRiskOpaqueEnvironment(followAfterFrame.BundleOrAppId, followAfterFrame.Accessibility.WindowTitle, cleanGoal, _platformPolicy);
                    int followCycle = _cycleDetector.Record(
                        action,
                        progressed: followProgressed,
                        windowKey: FastBurstCycleDetector.ComputeWindowKey(followAfterFrame),
                        axDigest: FastBurstCycleDetector.ComputeAxDigest(followAfterFrame.Accessibility),
                        visualSample: followScrubVisualSample ? null : followAfterFrame.Picture.SampleLuma,
                        isHighRisk: followIsHighRisk);
                    if (followCycle > 0)
                    {
                        _activeBatch?.Invalidate();
                        _activeBatch = null;
                        rejected++;
                        history.Add($"[循环检测 · 周期 {followCycle}] 检测到连续重复视觉跟随（已推进={followProgressed}），已暂停批量并触发核实。");
                    }
                }
                continue;
            }

            // VoiceReleaseEpoch Site 6: before consuming/gliding pointer press/move actions.
            if (action.Kind is ActionKind.MouseDown or ActionKind.Drag or ActionKind.Stroke or ActionKind.Move
                && TryConsumeVoiceReleaseInterrupt(turnVoiceReleaseEpoch, history))
            {
                frame = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
                lastFrame = frame;
                continue;
            }

            _stepFence.Consume(stepKey, action, ct);

            lock (_stateLock)
            {
                _phase = SessionPhase.Executing;
            }
            EmitState();

            int? shellExitCode = null;
            AccessibilityItem? hitItem = null;
            bool axTargetDisabled = false;
            if (action.Point is UnitPoint up)
            {
                var ptGlobal = up.ToGlobal(frame.Bounds);
                hitItem = await _accessibilityTree.HitTestAsync(freshWin, ptGlobal, ct).ConfigureAwait(false);
                if (hitItem?.IsProtectedInput == true)
                {
                    _voiceTimeline.Reset();
                    _cycleDetector.Reset();
                    _targetFrameBuffer.Disarm();
                    throw new DiveError("目标为受保护密码输入框，已阻止操作并清理缓存画面。");
                }
                if (action.Kind is ActionKind.Click or ActionKind.ClickElement)
                {
                    axTargetDisabled = await _accessibilityTree.IsDisabledControlAsync(freshWin, ptGlobal, ct).ConfigureAwait(false);
                }
                await MaybeGlideVirtualCursorAsync(ptGlobal, ct).ConfigureAwait(false);
            }

            // VoiceReleaseEpoch Site 7: post-glide final guard right before dispatching pointer press/move actions.
            if (action.Kind is ActionKind.MouseDown or ActionKind.Drag or ActionKind.Stroke or ActionKind.Move
                && TryConsumeVoiceReleaseInterrupt(turnVoiceReleaseEpoch, history))
            {
                _stepFence.Finish(stepKey);
                frame = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
                lastFrame = frame;
                continue;
            }

            try
            {
                await DispatchActionAsync(action, frame, freshWin, perChunkGuard, ct, code => shellExitCode = code).ConfigureAwait(false);
            }
            catch (DiveError) when (HasVoiceReleaseChanged(turnVoiceReleaseEpoch))
            {
                TryConsumeVoiceReleaseInterrupt(turnVoiceReleaseEpoch, history);
                _stepFence.Finish(stepKey);
                EnsureCurrentAttempt(attemptId);
                frame = await ObserveActiveWindowAsync(target, ct).ConfigureAwait(false);
                lastFrame = frame;
                continue;
            }
            _stepFence.Finish(stepKey);

            // Track 2 post-dispatch state updates: terminal unverifiedTypedCommand + R2 draft echo invalidation.
            if (action.Kind == ActionKind.Text)
            {
                unverifiedTypedCommand = !(action.Text is string typedText && cleanGoal.Contains(typedText, StringComparison.Ordinal));
            }
            else if (action.Kind == ActionKind.Key && HasReturnOrEnterKey(action.Keys))
            {
                unverifiedTypedCommand = false;
            }
            else if (action.Kind == ActionKind.Key && action.MutatesTerminalLine && isTerminalApp)
            {
                unverifiedTypedCommand = true;
            }

            if (!isSending
                && action.Kind == ActionKind.Key
                && (action.IsPrintableCharacterKey || action.IsPasteShortcut)
                && _r2DraftState is { } currentDraft
                && currentDraft.ProcessId == frame.ProcessId
                && currentDraft.WindowId == frame.WindowId)
            {
                // Preserve draft identity while clearing echo verification so sending stays blocked until re-observed.
                _r2DraftState = currentDraft with { EchoVerified = false, ObservedPostDraftStep = null };
            }

            if (action.Kind != ActionKind.Wait)
            {
                _lastNonWaitActionTicks = _clock.NowUptimeNs;
            }

            if (action.HasEffect)
            {
                inAppEffects++;
                delivered.Add(TextRedaction.Compact(frame.FormatEvidence(action, prefs.ActiveProvider.Capabilities.CoordinateSpace), 48));
                if (isItemDelete) itemDeletesCompleted++;
                if (isSending && !string.IsNullOrWhiteSpace(effectiveDraft))
                {
                    _crossTurnLedger.RecordSend(sendScope, _activeLogicalSendTaskId, frame.ProcessId, frame.WindowId, frame.FormatEvidence(action));
                    if (action.Kind is ActionKind.Click or ActionKind.ClickElement
                        && action.Point is UnitPoint sendUnit
                        && TextInputGate.Classify(frame, platformPolicy: _platformPolicy) == AxSurfaceCapability.R2VerifiedOpaqueZeroAx)
                    {
                        var sendHdr = VisualCaretGate.ComputeHeaderFingerprint(frame.Picture, frame.EffectiveWindowBounds, frame.Bounds, _codec);
                        _lastConservativeR2SendPoint = new ConservativeR2SendPoint(frame.ProcessId, frame.WindowId, sendHdr, sendUnit.ToGlobal(frame.Bounds));
                    }
                }
            }

            // Collect post-action feedback.
            lock (_stateLock)
            {
                _phase = SessionPhase.Verifying;
            }
            EmitState();

            var feedback = await ActionFeedback.CollectAsync(
                before: frame,
                action: action,
                settleMs: prefs.SettleMs,
                practice: false,
                observeAsync: token => ObserveActiveWindowAsync(target, token),
                clock: _clock,
                hit: hitItem,
                editorBand: _textInputLicense?.EditorBand ?? _r2DraftState?.EditorBand,
                codec: _codec,
                ct: ct).ConfigureAwait(false);

            _activeBatch?.Observed(feedback, action);
            _textInputLicense = TextInputGate.UpdatedLicense(
                _textInputLicense, action, frame, feedback.Frame, feedback, hitItem, textDecision,
                secureEventInput: _vault.QuerySecureDesktopStatus().IsSecure,
                platformPolicy: _platformPolicy);

            if (_textInputLicense is null
                && action.Kind is ActionKind.Click or ActionKind.ClickElement
                && action.Point is UnitPoint clickUp
                && !frame.Picture.PixelData.IsEmpty
                && !feedback.Frame.Picture.PixelData.IsEmpty
                && frame.Bounds.Width > 0 && frame.Bounds.Height > 0
                && feedback.Frame.Bounds.Width > 0 && feedback.Frame.Bounds.Height > 0
                && TextInputGate.Classify(feedback.Frame, platformPolicy: _platformPolicy) == AxSurfaceCapability.R2VerifiedOpaqueZeroAx)
            {
                var clickPtGlobal = clickUp.ToGlobal(frame.Bounds);
                var roiGlobal = VisualCaretGate.SuggestedCaptureRoi(clickPtGlobal, feedback.Frame.EffectiveWindowBounds);
                if (!roiGlobal.IsEmpty)
                {
                    var beforeRoiPx = new ScreenRect(
                        (roiGlobal.MinX - frame.Bounds.MinX) * frame.Picture.Width / frame.Bounds.Width,
                        (roiGlobal.MinY - frame.Bounds.MinY) * frame.Picture.Height / frame.Bounds.Height,
                        roiGlobal.Width * frame.Picture.Width / frame.Bounds.Width,
                        roiGlobal.Height * frame.Picture.Height / frame.Bounds.Height);
                    var afterRoiPx = new ScreenRect(
                        (roiGlobal.MinX - feedback.Frame.Bounds.MinX) * feedback.Frame.Picture.Width / feedback.Frame.Bounds.Width,
                        (roiGlobal.MinY - feedback.Frame.Bounds.MinY) * feedback.Frame.Picture.Height / feedback.Frame.Bounds.Height,
                        roiGlobal.Width * feedback.Frame.Picture.Width / feedback.Frame.Bounds.Width,
                        roiGlobal.Height * feedback.Frame.Picture.Height / feedback.Frame.Bounds.Height);
                    byte[] bCrop = _codec.CropRgbaRoi(
                        frame.Picture.PixelData.Span, frame.Picture.Width, frame.Picture.Height, beforeRoiPx,
                        out int bw, out int bh,
                        isBgra: string.Equals(frame.Picture.PixelFormat, "BGRA8", StringComparison.OrdinalIgnoreCase));
                    byte[] aCrop = _codec.CropRgbaRoi(
                        feedback.Frame.Picture.PixelData.Span, feedback.Frame.Picture.Width, feedback.Frame.Picture.Height, afterRoiPx,
                        out int aw, out int ah,
                        isBgra: string.Equals(feedback.Frame.Picture.PixelFormat, "BGRA8", StringComparison.OrdinalIgnoreCase));
                    if (bCrop.Length > 0 && aCrop.Length > 0 && bw == aw && bh == ah)
                    {
                        var beforeRoiFrame = new PictureFrame(bw, bh, [], bCrop, "RGBA8", frame.Picture.CapturedUptimeNs);
                        var afterRoiFrame = new PictureFrame(aw, ah, [], aCrop, "RGBA8", feedback.Frame.Picture.CapturedUptimeNs);
                        _textInputLicense = VisualCaretGate.VerifyAndMintLicense(
                            feedback.Frame, beforeRoiFrame, afterRoiFrame, roiGlobal, clickPtGlobal,
                            feedback.Change, cleanGoal, modelHintGlobal: null,
                            strictMode: prefs.Strict,
                            secureEventInput: _vault.QuerySecureDesktopStatus().IsSecure,
                            platformPolicy: _platformPolicy);
                    }
                }
            }

            if (action.Kind == ActionKind.Text && !string.IsNullOrWhiteSpace(action.Text))
            {
                latestInput = action.Text;
                if (TextInputGate.Classify(frame, platformPolicy: _platformPolicy) == AxSurfaceCapability.R2VerifiedOpaqueZeroAx)
                {
                    var hdr = VisualCaretGate.ComputeHeaderFingerprint(feedback.Frame.Picture, feedback.Frame.EffectiveWindowBounds, feedback.Frame.Bounds, _codec);
                    var band = _textInputLicense?.EditorBand ?? feedback.Frame.EffectiveWindowBounds;
                    bool echoVerified = feedback.Changed;
                    _r2DraftState = new R2DraftState(
                        attemptId, feedback.Frame.ProcessId, feedback.Frame.WindowId,
                        feedback.Frame.EffectiveWindowBounds, band,
                        StringComparer.Ordinal.GetHashCode(action.Text),
                        hdr, echoVerified, step, ObservedPostDraftStep: null);
                    _crossTurnLedger.RecordDraftTyped(_activeLogicalSendTaskId, feedback.Frame.ProcessId, feedback.Frame.WindowId,
                        feedback.Frame.Accessibility.WindowTitle, action.Text, echoVerified, step, hdr);
                    if (echoVerified && hdr is not null)
                    {
                        _crossTurnLedger.SaveOpaqueContext(new OpaqueTaskContext(
                            feedback.Frame.ProcessId,
                            feedback.Frame.WindowId,
                            feedback.Frame.EffectiveWindowBounds,
                            hdr,
                            band,
                            feedback.Frame.Accessibility.WindowTitle,
                            TextRedaction.Redact(action.Text),
                            TextRedaction.Compact(frame.FormatEvidence(action), 80),
                            _clock.UtcNow,
                            _activeLogicalSendTaskId));
                    }
                }
            }

            if (action.Kind == ActionKind.Close && action.CloseTargetValue is CloseTarget closeTarget)
            {
                bool closedVerified = feedback.Evidence is ActionFeedbackEvidence.Window or ActionFeedbackEvidence.Title;
                _destructiveGuard.RecordClose(
                    closeTarget.ToMenuIntent(),
                    DestructiveSnapshot.FromObservation(frame),
                    closedVerified,
                    _voiceEpoch,
                    _pendingVoiceWindow?.OnsetTicks ?? _clock.NowUptimeNs);
            }

            bool majorBoundary = _progressGuard.RecordPhaseBoundary(frame, feedback.Frame, feedback.Evidence);
            if (majorBoundary)
            {
                _crossTurnLedger.ClearOpaqueContext();
                ClearAnnotationsInternal();
            }
            bool feedbackWindowChanged = feedback.Frame.WindowId != frame.WindowId
                || feedback.Frame.ProcessId != frame.ProcessId
                || !string.Equals(feedback.Frame.Accessibility.WindowTitle, frame.Accessibility.WindowTitle, StringComparison.Ordinal)
                || !string.Equals(feedback.Frame.BundleOrAppId, frame.BundleOrAppId, StringComparison.Ordinal);
            if (feedbackWindowChanged)
            {
                _cycleDetector.Reset();
            }

            bool stepProgressed = _progressGuard.Accept(
                feedback, frame, action, shellExitCode,
                review.EffectiveRisk, targetRole, targetLabel, hitItem?.Frame,
                isWindowControlHit: hitItem?.WindowControl == true,
                axTargetDisabled: axTargetDisabled,
                isWindowChrome: hitItem?.WindowControl == true);

            bool scrubVisualSample = _vault.QuerySecureDesktopStatus().IsSecure
                || _platformPolicy.IsProtectedApp(frame.BundleOrAppId)
                || _platformPolicy.IsProtectedApp(feedback.Frame.BundleOrAppId)
                || frame.LimitedSharing
                || feedback.Frame.LimitedSharing
                || frame.Accessibility.Secure
                || feedback.Frame.Accessibility.Secure
                || frame.Accessibility.FocusedRole.IsProtectedInput()
                || feedback.Frame.Accessibility.FocusedRole.IsProtectedInput()
                || frame.Picture.IsBlankOrProtected
                || feedback.Frame.Picture.IsBlankOrProtected
                || feedback.Frame.Picture.SampleLuma.Length == 0
                || feedback.Frame.Picture.SampleLuma.Length > CoreNative.MaxDeltaBytes;
            if (scrubVisualSample)
            {
                _cycleDetector.Reset();
            }
            bool isHighRisk = review.EffectiveRisk == RiskLevel.High
                || needsConfirm
                || isSending
                || isItemDelete
                || action.Kind is ActionKind.Close or ActionKind.Shell
                || (action.Kind == ActionKind.Follow && (action.Hold ?? true))
                || isTerminalApp
                || hitItem?.WindowControl == true
                || ProgressGuard.IsDeleteOrSendingClick(action, frame, targetLabel)
                || TextInputGate.IsHighRiskOpaqueEnvironment(frame.BundleOrAppId, frame.Accessibility.WindowTitle, cleanGoal, _platformPolicy)
                || TextInputGate.IsHighRiskOpaqueEnvironment(feedback.Frame.BundleOrAppId, feedback.Frame.Accessibility.WindowTitle, cleanGoal, _platformPolicy);
            int detectedCycle = _cycleDetector.Record(
                action,
                progressed: stepProgressed,
                windowKey: FastBurstCycleDetector.ComputeWindowKey(feedback.Frame),
                axDigest: FastBurstCycleDetector.ComputeAxDigest(feedback.Frame.Accessibility),
                visualSample: scrubVisualSample ? null : feedback.Frame.Picture.SampleLuma,
                isHighRisk: isHighRisk);
            if (detectedCycle > 0)
            {
                _activeBatch?.Invalidate();
                _activeBatch = null;
                rejected++;
                history.Add($"[循环检测 · 周期 {detectedCycle}] 检测到连续重复操作（已推进={stepProgressed}），已暂停批量并触发核实。");
            }

            if (ActionFeedback.GetPlannerHint(feedback) is string hint)
            {
                history.Add(hint);
            }
            if (detectedCycle == 0 && (action.Kind == ActionKind.Text || action.HasEffect))
            {
                rejected = 0;
            }
            frame = feedback.Frame;
            lastFrame = frame;
        }

        string exhaustedMsg = "已达到最大步骤上限，已暂停以便你核实进度。";
        _workingMemory.RecordTurn(cleanGoal, frame.AppName, frame.BundleOrAppId, delivered, RunState.Question, exhaustedMsg, lastThought, inAppEffects);
        lock (_stateLock)
        {
            _phase = SessionPhase.Paused;
            _statusBanner = exhaustedMsg;
        }
        EmitState();
        return exhaustedMsg;
        }
        finally
        {
            _targetFrameBuffer.Disarm();
            _cycleDetector.Reset();
            LiveDispatchGate.Current = previousGate;
        }
    }

    /// <inheritdoc />
    public async ValueTask DisposeAsync()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }

        _vault.SecureDesktopChanged -= HandleSecureDesktopChanged;
        await StopImmediateAsync("会话已关闭。", clearWorkingMemory: true, resetCrossTurnGuards: true).ConfigureAwait(false);
        _commands.Writer.TryComplete();
        await _shutdownCts.CancelAsync().ConfigureAwait(false);
        try
        {
            await _commandLoopTask.ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
        }
        _shutdownCts.Dispose();
    }

    private async Task RunCommandLoopAsync()
    {
        try
        {
            await foreach (var cmd in _commands.Reader.ReadAllAsync(_shutdownCts.Token).ConfigureAwait(false))
            {
                try
                {
                    await ProcessCommandAsync(cmd, _shutdownCts.Token).ConfigureAwait(false);
                }
                catch (OperationCanceledException) when (_shutdownCts.IsCancellationRequested)
                {
                    break;
                }
                catch (Exception ex) when (ex is DiveError or ModelFormatError or TargetMovedException or InvalidOperationException or OperationCanceledException)
                {
                    _log.Write(LogLevel.Warning, "Session", $"Command {cmd.GetType().Name} ended: {ex.Message}");
                    lock (_stateLock)
                    {
                        _lastError = TextRedaction.Redact(ex.Message);
                        _phase = ex is OperationCanceledException ? SessionPhase.Stopped : SessionPhase.Failed;
                        _statusBanner = _lastError;
                    }
                    EmitState();
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
    }

    private async Task ProcessCommandAsync(SessionCommand cmd, CancellationToken ct)
    {
        switch (cmd)
        {
            case SessionCommand.StartGoal sg:
                await LaunchGoalAsync(sg.Goal, sg.Target, sg.GuideForRun, sg.VoiceWindow).ConfigureAwait(false);
                break;

            case SessionCommand.Steer st:
                await HandleSteerFromLauncherAsync(st.RawText).ConfigureAwait(false);
                break;

            case SessionCommand.Pause:
                lock (_stateLock)
                {
                    _paused = true;
                    _dispatchGate?.Pause();
                    _phase = SessionPhase.Paused;
                    _statusBanner = "已暂停";
                }
                EmitState();
                break;

            case SessionCommand.Resume:
                lock (_stateLock)
                {
                    _paused = false;
                    _dispatchGate?.Resume();
                    if (_activeRunCts is not null) _phase = SessionPhase.Observing;
                    _statusBanner = "已恢复";
                }
                EmitState();
                break;

            case SessionCommand.StopRun sr:
                await StopImmediateAsync(sr.Reason).ConfigureAwait(false);
                break;

            case SessionCommand.ToggleGuideMode tg:
            {
                bool next;
                lock (_stateLock)
                {
                    next = tg.Enabled ?? !_guideMode;
                    _guideMode = next;
                    _preferences = _preferences with { GuideMode = next };
                    _statusBanner = next ? "已开启引导模式（只标不点）" : "已关闭引导模式";
                }
                if (!next) ClearAnnotationsInternal();
                EmitState();
                break;
            }

            case SessionCommand.ClearAnnotations:
                ClearAnnotationsInternal();
                EmitState();
                break;
        }
        _ = ct;
    }

    private async Task HandleSteerFromLauncherAsync(string rawText)
    {
        string trimmed = TextRedaction.Trimmed(rawText);
        if (trimmed.Length == 0) return;
        if (trimmed.Length > MaxLauncherInstructionChars || !string.Equals(trimmed, TextRedaction.Redact(trimmed), StringComparison.Ordinal))
        {
            lock (_stateLock)
            {
                _lastError = "请缩短指令并移除密钥、密码或验证码。";
                _statusBanner = _lastError;
            }
            EmitState();
            return;
        }

        var (handled, oneShotGuide) = HandleGuideCommandIfNeeded(trimmed);
        if (handled) return;

        bool discard = OpaqueTaskContext.ShouldDiscard(trimmed, _activeGoal);
        if (discard)
        {
            _crossTurnLedger.ClearOpaqueContext();
            _preserveLogicalSendTask = false;
        }
        else if (_activeRunCts is not null)
        {
            _preserveLogicalSendTask = true;
        }

        _dualBrain.Blackboard.BumpEpoch();
        await StopImmediateAsync("已通过指令条调整方向。", notifyStopped: false).ConfigureAwait(false);
        _oneShotGuideForRun = oneShotGuide;
        await LaunchGoalAsync(trimmed, target: null, guideForRun: oneShotGuide, voiceWindow: null).ConfigureAwait(false);
    }

    private (bool Handled, bool OneShotGuide) HandleGuideCommandIfNeeded(string raw)
    {
        string s = raw.TrimEnd('。', '！', '!', '.', '，', ',');
        if (s is "清除标注" or "清空标注" or "取消标注" or "去掉标注")
        {
            ClearAnnotationsInternal();
            EmitState();
            return (true, false);
        }
        if (s is "开启引导模式" or "打开引导模式" or "进入引导模式" or "只标不点")
        {
            lock (_stateLock) { _guideMode = true; _preferences = _preferences with { GuideMode = true }; _statusBanner = "已开启引导模式（只标不点）"; }
            EmitState();
            return (true, false);
        }
        if (s is "关闭引导模式" or "退出引导模式" or "取消引导模式")
        {
            lock (_stateLock) { _guideMode = false; _preferences = _preferences with { GuideMode = false }; _statusBanner = "已关闭引导模式"; }
            ClearAnnotationsInternal();
            EmitState();
            return (true, false);
        }
        string[] oneShotPrefixes = ["教我怎么", "教我如何", "教我", "指给我看", "标给我看", "标注一下", "标注出", "标注"];
        return (false, oneShotPrefixes.Any(p => s.StartsWith(p, StringComparison.Ordinal)));
    }

    private async Task LaunchGoalAsync(string goal, AppTarget? target, bool guideForRun, PendingVoiceWindow? voiceWindow)
    {
        await StopImmediateAsync("已切换新任务。", notifyStopped: false).ConfigureAwait(false);

        var runCts = new CancellationTokenSource();
        var attempt = Guid.NewGuid();
        lock (_stateLock)
        {
            _attemptId = attempt;
            _activeRunCts = runCts;
            _voiceEpoch++;
            _paused = false;
            _phase = SessionPhase.Observing;
            _statusBanner = string.Empty;
            _lastError = null;
        }
        EmitState();

        var task = Task.Run(async () =>
        {
            try
            {
                await PerformGoalAsync(goal, attempt, target, guideForRun, voiceWindow, runCts.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                lock (_stateLock)
                {
                    if (_attemptId == attempt && _phase is not SessionPhase.Stopped)
                    {
                        _phase = SessionPhase.Stopped;
                    }
                }
                EmitState();
            }
            catch (Exception ex) when (ex is not OutOfMemoryException)
            {
                // Platform capture/encoding can fail outside the domain exception types.
                // Always settle the UI, without surfacing untrusted native or HTTP details.
                string safe = ex is DiveError or ModelFormatError or TargetMovedException
                    ? TextRedaction.Redact(ex.Message)
                    : "任务执行失败，已停止。请检查目标窗口和设备状态。";
                lock (_stateLock)
                {
                    if (_attemptId == attempt)
                    {
                        _lastError = safe;
                        _phase = SessionPhase.Failed;
                        _statusBanner = safe;
                    }
                }
                _log.Write(LogLevel.Error, "Session", $"Goal failed: {safe}");
                EmitState();
            }
            finally
            {
                lock (_stateLock)
                {
                    if (ReferenceEquals(_activeRunCts, runCts))
                    {
                        _activeRunCts = null;
                        _dispatchGate = null;
                    }
                }
                runCts.Dispose();
            }
        });

        lock (_stateLock)
        {
            _activeRunTask = task;
        }
    }

    private async Task StopImmediateAsync(
        string reason,
        bool clearWorkingMemory = false,
        bool resetCrossTurnGuards = false,
        VisualFollowStopReason followStopReason = VisualFollowStopReason.Closed,
        bool notifyStopped = true)
    {
        CancellationTokenSource? cts;
        LiveDispatchGate? gate;
        Guid oldAttempt;
        Task? runTask;

        lock (_stateLock)
        {
            oldAttempt = _attemptId;
            _attemptId = Guid.NewGuid();
            cts = _activeRunCts;
            _activeRunCts = null;
            gate = _dispatchGate;
            _dispatchGate = null;
            runTask = _activeRunTask;
            _activeRunTask = null;
            _activeBatch?.Invalidate();
            _activeBatch = null;
            _textInputLicense = null;
            _r2DraftState = null;
            _lastConservativeR2SendPoint = null;
            _pendingVoiceWindow = null;
            _paused = false;
            _phase = SessionPhase.Stopped;
            _statusBanner = reason;
        }

        _stepFence.Invalidate(oldAttempt);
        _dualBrain.Blackboard.BumpEpoch();
        _voiceTimeline.Reset();
        _cycleDetector.Reset();
        _targetFrameBuffer.Disarm();
        await _visualFollowController.StopAsync(followStopReason, ct: CancellationToken.None).ConfigureAwait(false);
        if (resetCrossTurnGuards)
        {
            _crossTurnLedger.Reset();
            _destructiveGuard.Reset();
        }
        _shellExecutor.CancelActive();
        gate?.Cancel();
        if (clearWorkingMemory)
        {
            _workingMemory.ClearSession();
        }
        cts?.Cancel();
        await _planner.CancelActiveTurnAsync().ConfigureAwait(false);
        await _inputInjector.ReleaseAllAsync().ConfigureAwait(false);
        ClearAnnotationsInternal();
        if (notifyStopped) EmitState();

        if (runTask is not null && !runTask.IsCompleted)
        {
            try
            {
                await runTask.ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
            }
        }
    }

    private void HandleSecureDesktopChanged(SecureDesktopStatus status)
    {
        if (status.IsSecure)
        {
            _voiceTimeline.Reset();
            _cycleDetector.Reset();
            _ = StopImmediateAsync($"检测到安全桌面或锁屏（{status.Reason}），已立即停止并清理缓存。", clearWorkingMemory: true, resetCrossTurnGuards: true);
        }
    }

    private async Task<Observation> ObserveActiveWindowAsync(AppTarget? target, CancellationToken ct)
    {
        _ = target;
        var win = await _workspace.GetForegroundWindowAsync(ct).ConfigureAwait(false)
            ?? throw new DiveError("未检测到可操作的前台窗口。");
        return await ObserveWindowAsync(win, ct).ConfigureAwait(false);
    }

    private async Task<Observation> ObserveWindowAsync(WindowSnapshot win, CancellationToken ct)
    {
        if (win.IsSelfProcess || _workspace.IsSelfWindow(win.ProcessId, win.WindowHandle))
        {
            throw new DiveError("已阻止自动化 AirCue 自身窗口。");
        }
        if (win.IsSecureDesktop || _vault.QuerySecureDesktopStatus().IsSecure)
        {
            _voiceTimeline.Reset();
            _cycleDetector.Reset();
            throw new DiveError("当前为安全桌面或锁屏，已停止抓屏。");
        }
        var pic = await _screenCapture.CaptureWindowAsync(win, GetPreferences().Pace.GetImageLimit(), ct).ConfigureAwait(false);
        var ax = await _accessibilityTree.InspectWindowAsync(win, ct: ct).ConfigureAwait(false);
        if (ax.Secure || ax.FocusedRole.IsProtectedInput() || pic.IsBlankOrProtected || _platformPolicy.IsProtectedApp(win.AppId))
        {
            _voiceTimeline.Reset();
            _cycleDetector.Reset();
            _targetFrameBuffer.Disarm();
        }
        return new Observation(
            win.ProcessId,
            win.AppId,
            win.AppName,
            win.WindowHandle,
            win.EffectiveBoundsPx,
            ax,
            pic,
            _clock.UtcNow,
            CaptureRoute: "monitor",
            LimitedSharing: pic.IsBlankOrProtected,
            IsDesktop: win.IsDesktop,
            WindowBounds: win.EffectiveBoundsPx,
            IsElevated: win.IsElevated,
            IntegrityLevel: win.IntegrityLevel,
            DpiScale: win.DpiScale);
    }

    private async Task<WindowSnapshot?> GetSafeFreshWindowAsync(long windowHandle, CancellationToken ct)
    {
        var fresh = await _workspace.GetWindowAsync(windowHandle, ct).ConfigureAwait(false)
            ?? await _workspace.GetForegroundWindowAsync(ct).ConfigureAwait(false);
        if (fresh is null) return null;
        if (_workspace.IsSelfWindow(fresh.ProcessId, fresh.WindowHandle)) return null;
        return fresh;
    }

    private async Task<bool> LightweightPreVerifyAsync(Observation before, CoreAction action, LiveDispatchGate gate, CancellationToken ct)
    {
        if (!action.HasEffect) return true;
        if (!gate.IsOpen || _vault.QuerySecureDesktopStatus().IsSecure) return false;
        var freshWin = await _workspace.GetForegroundWindowAsync(ct).ConfigureAwait(false);
        if (freshWin is null
            || freshWin.IsCloaked
            || freshWin.IsSelfProcess
            || freshWin.IsSecureDesktop
            || freshWin.ProcessId != before.ProcessId
            || freshWin.WindowHandle != before.WindowId
            || !string.Equals(freshWin.Title, before.Accessibility.WindowTitle, StringComparison.Ordinal)
            || !freshWin.EffectiveBoundsPx.CloseTo(before.EffectiveWindowBounds, 2.0))
        {
            return false;
        }
        return gate.IsOpen;
    }

    private async ValueTask<bool> CheckPerChunkSafetyAsync(
        Observation expectedFrame,
        LiveDispatchGate gate,
        ulong turnVoiceReleaseEpoch,
        CancellationToken ct)
    {
        if (ct.IsCancellationRequested
            || !gate.IsOpen
            || HasVoiceReleaseChanged(turnVoiceReleaseEpoch)
            || _vault.QuerySecureDesktopStatus().IsSecure)
        {
            return false;
        }
        var fresh = await _workspace.GetForegroundWindowAsync(ct).ConfigureAwait(false);
        return fresh is not null
            && !fresh.IsCloaked
            && !fresh.IsSelfProcess
            && !fresh.IsSecureDesktop
            && fresh.ProcessId == expectedFrame.ProcessId
            && fresh.WindowHandle == expectedFrame.WindowId;
    }

    private async Task MaybeGlideVirtualCursorAsync(ScreenPoint targetGlobal, CancellationToken ct)
    {
        var prefs = GetPreferences();
        var glide = OnGlide;
        if (glide is null || !prefs.ShowIndicator || _inputInjector.HasHeldMouseButton)
        {
            _virtualCursorPosition = targetGlobal;
            return;
        }
        var from = _virtualCursorPosition ?? targetGlobal;
        double dist = from.DistanceTo(targetGlobal);
        if (dist >= 2.0)
        {
            int durationMs = (int)Math.Clamp(dist * 0.25, 60.0, 260.0);
            await glide(from, targetGlobal, durationMs, null, ct).ConfigureAwait(false);
        }
        _virtualCursorPosition = targetGlobal;
    }

    private async Task DispatchActionAsync(
        CoreAction action,
        Observation frame,
        WindowSnapshot? window,
        PreDispatchSafetyCheck safetyCheck,
        CancellationToken ct,
        System.Action<int> onShellExit)
    {
        var prefs = GetPreferences();
        switch (action.Kind)
        {
            case ActionKind.Click or ActionKind.ClickElement:
            {
                var pt = frame.ResolveTarget(action) ?? throw new DiveError("无法解析点击坐标。");
                var button = action.Button switch
                {
                    "right" => PointerButton.Right,
                    "middle" => PointerButton.Middle,
                    _ => PointerButton.Left,
                };
                if (action.Kind == ActionKind.ClickElement && action.Id is int id && window is not null)
                {
                    var item = frame.Accessibility.Items.FirstOrDefault(i => i.Id == id);
                    if (item is not null && await _accessibilityTree.TryInvokeAsync(window, item, ct).ConfigureAwait(false))
                    {
                        return;
                    }
                }
                await _inputInjector.ClickAsync(pt, button, action.Count ?? 1, ct).ConfigureAwait(false);
                return;
            }
            case ActionKind.Move:
                await _inputInjector.MovePointerAsync(action.Point?.ToGlobal(frame.Bounds) ?? ScreenPoint.Zero, action.Relative == true, action.Dx ?? 0, action.Dy ?? 0, action.Speed, ct).ConfigureAwait(false);
                return;
            case ActionKind.MouseDown:
            {
                var button = action.Button switch
                {
                    "right" => PointerButton.Right,
                    "middle" => PointerButton.Middle,
                    _ => PointerButton.Left,
                };
                await _inputInjector.DispatchMouseDownOwnedAsync(
                    frame.ResolveTarget(action) ?? ScreenPoint.Zero,
                    button,
                    _attemptId,
                    safetyCheck,
                    ct).ConfigureAwait(false);
                return;
            }
            case ActionKind.MouseUp:
            {
                var button = action.Button switch
                {
                    "right" => PointerButton.Right,
                    "middle" => PointerButton.Middle,
                    _ => PointerButton.Left,
                };
                await _inputInjector.MouseUpAsync(frame.ResolveTarget(action) ?? ScreenPoint.Zero, button, ct).ConfigureAwait(false);
                return;
            }
            case ActionKind.Release:
                await _inputInjector.ReleaseHeldMouseButtonsAsync(ct: ct).ConfigureAwait(false);
                return;
            case ActionKind.Drag:
                if (action.From is UnitPoint from && action.To is UnitPoint to)
                {
                    await _inputInjector.DragAsync(from.ToGlobal(frame.Bounds), to.ToGlobal(frame.Bounds), action.DurationMs ?? 300, PointerButton.Left, ct).ConfigureAwait(false);
                }
                return;
            case ActionKind.Stroke:
                if (action.Points is { Count: >= 2 } pts)
                {
                    var globalPts = pts.Select(p => p.ToGlobal(frame.Bounds)).ToArray();
                    await _inputInjector.StrokeAsync(globalPts, action.DurationMs ?? 450, PointerButton.Left, action.Smooth ?? true, action.HoldEndMs, ct).ConfigureAwait(false);
                }
                return;
            case ActionKind.Scroll:
                await _inputInjector.ScrollAsync(action.Point?.ToGlobal(frame.Bounds) ?? frame.EffectiveWindowBounds.Center, action.Dx ?? 0, action.Dy ?? 0, ct).ConfigureAwait(false);
                return;
            case ActionKind.Key:
                if (action.Keys is { Count: > 0 } keys)
                {
                    if (action.HoldMs is int holdMs)
                    {
                        await _inputInjector.SendKeyChordAsync(keys, holdMs, safetyCheck, ct).ConfigureAwait(false);
                    }
                    else
                    {
                        await _inputInjector.SendKeyChordAsync(keys, safetyCheck, ct).ConfigureAwait(false);
                    }
                }
                return;
            case ActionKind.Text:
                await _inputInjector.TypeTextAsync(action.Text ?? string.Empty, prefs.TextEventMilliseconds, allowClipboardFallback: true, safetyCheck, ct).ConfigureAwait(false);
                return;
            case ActionKind.Close:
                if (window is not null && action.CloseTargetValue is CloseTarget closeTarget)
                {
                    await _workspace.CloseAsync(window, closeTarget, ct).ConfigureAwait(false);
                }
                return;
            case ActionKind.Activate:
                if (!string.IsNullOrWhiteSpace(action.App))
                {
                    var apps = await _workspace.DiscoverAppsAsync(ct).ConfigureAwait(false);
                    var found = apps.FirstOrDefault(a => string.Equals(a.Id, action.App, StringComparison.OrdinalIgnoreCase)
                        || string.Equals(a.Name, action.App, StringComparison.OrdinalIgnoreCase));
                    if (found is not null)
                    {
                        await _workspace.ActivateAppAsync(found, ct).ConfigureAwait(false);
                    }
                }
                return;
            case ActionKind.Shell:
                if (!string.IsNullOrWhiteSpace(action.Command))
                {
                    var result = await _shellExecutor.ExecuteAsync(new ShellExecutionRequest(
                        action.Command,
                        ShellKind.Pwsh,
                        Math.Clamp(action.TimeoutS ?? IShellExecutor.DefaultTimeoutSeconds, 1, IShellExecutor.MaxTimeoutSeconds),
                        action.Cwd,
                        _shellExecutor.CurrentLaunchEpoch), ct).ConfigureAwait(false);
                    onShellExit(result.ExitCode);
                }
                return;
            case ActionKind.Wait:
                await _clock.DelayAsync(TimeSpan.FromMilliseconds(Math.Clamp(action.Ms ?? 250, 0, 10_000)), ct).ConfigureAwait(false);
                return;
            default:
                return;
        }
    }

    private void ClearAnnotationsInternal()
    {
        lock (_stateLock)
        {
            _annotations.Clear();
        }
        OnClearAnnotations?.Invoke();
    }

    private async Task RunPlanningProbeLoopAsync(
        WindowSnapshot window,
        string appId,
        ScreenSize exactSize,
        CancellationToken ct)
    {
        long lastProbeNs = 0;
        while (!ct.IsCancellationRequested)
        {
            if (_vault.QuerySecureDesktopStatus().IsSecure || _platformPolicy.IsProtectedApp(appId))
            {
                _targetFrameBuffer.Disarm();
                return;
            }
            long nowNs = _clock.NowUptimeNs;
            if (lastProbeNs > 0 && nowNs - lastProbeNs < MinProbeSpacingNs)
            {
                long waitMs = Math.Max(1, (MinProbeSpacingNs - (nowNs - lastProbeNs) + 999_999L) / 1_000_000L);
                await _clock.DelayAsync(TimeSpan.FromMilliseconds(waitMs), ct).ConfigureAwait(false);
                continue;
            }
            lastProbeNs = _clock.NowUptimeNs;
            var probe = await _screenCapture.CaptureExactSizeProbeAsync(window, exactSize, ct).ConfigureAwait(false);
            if (ct.IsCancellationRequested)
            {
                return;
            }
            if (probe is null || probe.Frame.IsBlankOrProtected)
            {
                _targetFrameBuffer.Disarm();
                return;
            }
            if (TrackerFrame.From(probe.Frame, probe.FrameBoundsPx) is TrackerFrame tf)
            {
                _targetFrameBuffer.Push(tf);
            }
            await _clock.DelayAsync(TimeSpan.FromMilliseconds(PlanningProbePeriodMs), ct).ConfigureAwait(false);
        }
    }

    private async Task RunFollowWatchdogLoopAsync(Guid expectedOwner, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            await _clock.DelayAsync(TimeSpan.FromMilliseconds(FollowWatchdogPeriodMs), ct).ConfigureAwait(false);
            if (ct.IsCancellationRequested)
            {
                return;
            }
            var stopReason = await _visualFollowController.CheckWatchdogAsync(expectedOwner, ct).ConfigureAwait(false);
            if (stopReason.HasValue)
            {
                _targetFrameBuffer.Disarm();
                return;
            }
        }
    }

    private bool HasVoiceReleaseChanged(ulong turnVoiceReleaseEpoch)
    {
        lock (_stateLock)
        {
            return _voiceReleaseEpoch != turnVoiceReleaseEpoch || _pendingVoiceReleaseReceipt is not null;
        }
    }

    private bool TryConsumeVoiceReleaseInterrupt(
        ulong turnVoiceReleaseEpoch,
        List<string> history)
    {
        string? receipt;
        lock (_stateLock)
        {
            if (_voiceReleaseEpoch == turnVoiceReleaseEpoch && _pendingVoiceReleaseReceipt is null)
            {
                return false;
            }
            receipt = _pendingVoiceReleaseReceipt;
            _pendingVoiceReleaseReceipt = null;
            _textInputLicense = null;
            _activeBatch?.Invalidate();
            _activeBatch = null;
        }
        _targetFrameBuffer.Disarm();
        if (!string.IsNullOrEmpty(receipt))
        {
            history.Add(receipt);
        }
        return true;
    }

    private bool IsCurrentAttempt(Guid expectedAttempt)
    {
        lock (_stateLock)
        {
            return _attemptId == expectedAttempt;
        }
    }

    private static bool HasReturnOrEnterKey(IReadOnlyList<string>? keys)
    {
        if (keys is null || keys.Count == 0)
        {
            return false;
        }
        for (int i = 0; i < keys.Count; i++)
        {
            string tok = TextRedaction.Trimmed(keys[i]);
            if (string.Equals(tok, "RETURN", StringComparison.OrdinalIgnoreCase)
                || string.Equals(tok, "ENTER", StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }
        return false;
    }

    private void EnsureCurrentAttempt(Guid expectedAttempt)
    {
        lock (_stateLock)
        {
            if (_attemptId != expectedAttempt)
            {
                throw new OperationCanceledException("Session attempt was superseded.");
            }
        }
    }

    private Preferences GetPreferences()
    {
        lock (_stateLock) return _preferences;
    }

    private void EmitState()
    {
        SessionStateSnapshot snapshot;
        lock (_stateLock)
        {
            snapshot = BuildSnapshotLocked();
        }
        StateChanged?.Invoke(snapshot);
    }

    private SessionStateSnapshot BuildSnapshotLocked() => new(
        Phase: _phase,
        Busy: _activeRunCts is not null,
        Paused: _paused,
        GuideMode: _guideMode,
        ActiveGoal: _activeGoal,
        Step: _step,
        ModelStage: _progressGuard.CurrentModelStage,
        LastEscalationModel: _lastEscalationModel,
        EscapeInterruptions: _escapeInterruptions,
        StatusBanner: _statusBanner,
        LastError: _lastError,
        Annotations: _annotations.ToArray(),
        Progress: _progressGuard.Snapshot(MapPhase(_phase), _step, lastError: _lastError, updatedUptimeNs: _clock.NowUptimeNs));

    private static ProgressPhase MapPhase(SessionPhase phase) => phase switch
    {
        SessionPhase.Observing => ProgressPhase.Observing,
        SessionPhase.Thinking => ProgressPhase.Planning,
        SessionPhase.Confirming => ProgressPhase.Authorizing,
        SessionPhase.Executing => ProgressPhase.Dispatching,
        SessionPhase.Verifying => ProgressPhase.Verifying,
        SessionPhase.Escalating => ProgressPhase.Escalating,
        SessionPhase.Paused => ProgressPhase.Paused,
        SessionPhase.Completed => ProgressPhase.Completed,
        SessionPhase.Failed => ProgressPhase.Failed,
        _ => ProgressPhase.Idle,
    };

    private bool IsSendingAction(CoreAction action, Observation frame, string thought)
    {
        if (action.Kind == ActionKind.Key && action.Keys is { Count: > 0 } keys)
        {
            string chord = string.Join('+', ProgressGuard.NormalizeChordTokens(keys));
            if (chord is "RETURN" or "ENTER" or "CTRL+RETURN" or "CTRL+ENTER" or "CMD+RETURN" or "CMD+SHIFT+D")
            {
                return true;
            }
        }
        if (action.Kind is ActionKind.Click or ActionKind.ClickElement)
        {
            string label = ResolveActionLabel(action, frame).ToLowerInvariant();
            if (label.Contains("发送", StringComparison.Ordinal)
                || label.Contains("send", StringComparison.Ordinal)
                || label.Contains("提交", StringComparison.Ordinal)
                || label.Contains("submit", StringComparison.Ordinal)
                || label.Contains("发布", StringComparison.Ordinal)
                || label.Contains("publish", StringComparison.Ordinal))
            {
                return true;
            }
            if (action.Point is UnitPoint up)
            {
                var ptGlobal = up.ToGlobal(frame.Bounds);
                if (_lastConservativeR2SendPoint is { } prevSend
                    && prevSend.Matches(frame, codec: _codec)
                    && prevSend.Point.DistanceTo(ptGlobal) <= 28.0)
                {
                    return true;
                }
                if (thought.Length > 0)
                {
                    return TextInputGate.IsPlausibleR2SendClick(
                        ptGlobal,
                        _r2DraftState?.EditorBand ?? frame.EffectiveWindowBounds,
                        frame.EffectiveWindowBounds,
                        label,
                        null,
                        thought);
                }
            }
        }
        return false;
    }

    private static string ResolveActionLabel(CoreAction action, Observation frame)
    {
        if (action.Id is int id)
        {
            return frame.Accessibility.Items.FirstOrDefault(i => i.Id == id)?.Label ?? string.Empty;
        }
        if (!string.IsNullOrEmpty(action.Label))
        {
            return action.Label;
        }
        if (action.Point is UnitPoint up)
        {
            var pt = up.ToGlobal(frame.Bounds);
            return frame.Accessibility.Items.FirstOrDefault(i => i.Frame.Contains(pt) && !string.IsNullOrEmpty(i.Label))?.Label ?? string.Empty;
        }
        return string.Empty;
    }

    private static AnnotationItem? CreateGuideHintAnnotation(CoreAction action, Observation frame)
    {
        if (action.Point is not UnitPoint up) return null;
        var pt = up.ToGlobal(frame.Bounds);
        return AnnotationItem.Create(new ScreenRect(pt.X - 36, pt.Y - 36, 72, 72), AnnotationShape.Circle, TextRedaction.Redact(action.Describe()));
    }

    private void ThrowIfDisposed()
    {
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
    }

    private sealed class CallbackSubscription : IDisposable
    {
        private readonly SkydiveRealtimeCoordinator _coordinator;
        private readonly System.Action<string, bool, bool> _releaseHandler;
        private readonly System.Action<string, bool, bool>? _priorRelease;
        private readonly System.Action _stopHandler;
        private readonly System.Action? _priorStop;
        private int _disposed;

        public CallbackSubscription(
            SkydiveRealtimeCoordinator coordinator,
            System.Action<string, bool, bool> releaseHandler,
            System.Action<string, bool, bool>? priorRelease,
            System.Action stopHandler,
            System.Action? priorStop)
        {
            _coordinator = coordinator;
            _releaseHandler = releaseHandler;
            _priorRelease = priorRelease;
            _stopHandler = stopHandler;
            _priorStop = priorStop;
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) != 0)
            {
                return;
            }
            if (ReferenceEquals(_coordinator.OnLiveMouseRelease, _releaseHandler))
            {
                _coordinator.OnLiveMouseRelease = _priorRelease;
            }
            if (ReferenceEquals(_coordinator.OnLiveStop, _stopHandler))
            {
                _coordinator.OnLiveStop = _priorStop;
            }
        }
    }

    private abstract record SessionCommand
    {
        public sealed record StartGoal(string Goal, AppTarget? Target, bool GuideForRun, PendingVoiceWindow? VoiceWindow) : SessionCommand;
        public sealed record Steer(string RawText) : SessionCommand;
        public sealed record Pause : SessionCommand;
        public sealed record Resume : SessionCommand;
        public sealed record StopRun(string Reason) : SessionCommand;
        public sealed record ToggleGuideMode(bool? Enabled) : SessionCommand;
        public sealed record ClearAnnotations : SessionCommand;
    }
}
