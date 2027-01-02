using AirCue.Core.Domain;
using AirCue.Core.Engine;
using AirCue.Core.Protocols;

namespace AirCue.App.Services;

internal sealed record PromptSubmission(string Text, long TargetWindow, Func<string, bool> ConfirmSharing);

/// <summary>One owner per host, independent of how often either input window opens.</summary>
internal sealed class PromptSession : IDisposable
{
    private readonly AirCueAppHost _host;
    private readonly ModelClient _client;
    private readonly Func<System.Action, bool> _post;
    private readonly Func<ReviewCard, CancellationToken, Task<bool>> _approve;
    private readonly CancellationTokenSource _lifetime = new();
    private AirCueSession? _session;
    private WindowSnapshot? _target;
    private bool _disposed;

    internal PromptSession(AirCueAppHost host, ModelClient client, Func<System.Action, bool> post,
        Func<ReviewCard, CancellationToken, Task<bool>> approve)
    {
        _host = host;
        _client = client;
        _post = post;
        _approve = approve;
        host.PromptSubmitted += StartAsync;
        host.SteeringSubmitted += SteerAsync;
        host.StopRequested += Stop;
        host.PreferencesChanged += OnPreferencesChanged;
    }

    private async Task StartAsync(PromptSubmission submission)
    {
        if (_host.TaskActive) throw new DiveError("任务正在运行，请用指令条补充或先停止。");
        var services = _host.Services;
        var ct = _lifetime.Token;
        if (_host.LastSelfTestResult?.Passed != true)
            throw new DiveError("核心自检未通过，已阻止执行。");
        if (services.ScreenCapture is null || services.AccessibilityTree is null || services.InputInjector is null
            || services.AppWorkspace is not { } workspace || services.ShellExecutor is null
            || services.SecretVaultAndPaths is not { } vault || services.ImageCodecAndOcr is null
            || services.PlatformPolicy is not { } policy)
            throw new DiveError("Windows 任务服务未就绪，请重新启动 AirCue。");

        // Freeze provider, capability and guide settings for this task. Never change endpoint mid-run.
        var selected = _host.CurrentPreferences;
        var preferences = selected with { AutoEscalate = false };
        Uri endpoint = await ModelSessionPlanner.ValidateAsync(preferences, vault, ct);
        var target = await workspace.GetWindowAsync(submission.TargetWindow, ct);
        if (target is null || target.IsDesktop || target.IsSelfProcess || target.IsSecureDesktop
            || target.IsElevated || target.IsCloaked || target.IsMinimized || target.WindowHandle == 0
            || workspace.IsSelfWindow(target.ProcessId, target.WindowHandle)
            || policy.IsProtectedApp(target.AppId, target.ExecutablePath)
            || policy.IsCredentialVaultApp(target.AppId, target.ExecutablePath)
            || vault.QuerySecureDesktopStatus().IsSecure)
            throw new DiveError("请先选中普通目标窗口，再唤起 AirCue。");

        ct.ThrowIfCancellationRequested();
        string mode = preferences.GuideMode ? "只标不点" : "可执行鼠标键盘操作";
        string notice = $"目标应用　{TextRedaction.Compact(target.AppName, 60)}\n"
            + $"模型　{preferences.Model}\n服务　{endpoint.Authority}\n"
            + $"本次任务最多 {preferences.MaxSteps} 步，{mode}。\n\n"
            + "将向该服务发送指令和目标窗口区域的可见画面，可能包含遮挡内容并产生费用。"
            + "请先移开私人信息。可从托盘菜单停止任务。\n\n允许本次任务？";
        if (!submission.ConfirmSharing(notice)) throw new OperationCanceledException();
        ct.ThrowIfCancellationRequested();
        if (!ReferenceEquals(selected, _host.CurrentPreferences))
            throw new DiveError("设置已修改，请重新确认任务。");
        if (_session is { } previous)
        {
            _session = null;
            await previous.DisposeAsync();
        }
        await FocusAsync(target, ct);
        ct.ThrowIfCancellationRequested();
        if (!ReferenceEquals(selected, _host.CurrentPreferences))
            throw new DiveError("设置已修改，请重新确认任务。");
        var planner = new ModelSessionPlanner(_client, preferences, target, workspace, vault, policy, _host.CoreClient);
        var session = new AirCueSession(services.ScreenCapture, services.AccessibilityTree, services.InputInjector,
            workspace, services.ShellExecutor, vault, services.ImageCodecAndOcr, policy, planner, preferences,
            _host.CoreClient, services.AudioCaptureAndGuard, services.Clock, services.LogSink,
            _host.MemoryPersistence, _host.DualBrainPersistence);
        _target = target;
        _session = session;
        session.StateChanged += state => Post(session, () => Display(state));
        session.OnAnnotate = (items, _) => Post(session, () =>
        {
            foreach (var item in items) _host.EmitAnnotation(item);
        });
        session.OnClearAnnotations = () => Post(session, _host.RequestClearAnnotations);
        session.OnRequestApproval = async (card, token) =>
        {
            if (card.HardBlocked || !await _approve(card, token).ConfigureAwait(false)) return false;
            await FocusAsync(target, token).ConfigureAwait(false);
            return true;
        };

        await session.StartGoalAsync(submission.Text);
        _host.ReportTask(AssistantUiState.Thinking, "正在启动任务…", true);
    }

    private async Task FocusAsync(WindowSnapshot target, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var workspace = _host.Services.AppWorkspace!;
        var fresh = await workspace.GetWindowAsync(target.WindowHandle, ct).ConfigureAwait(false);
        if (fresh is null || fresh.ProcessId != target.ProcessId || fresh.AppId != target.AppId
            || !await workspace.ActivateWindowAsync(fresh, ct).ConfigureAwait(false))
            throw new DiveError("无法恢复目标窗口，请重新选择。");
        var foreground = await workspace.GetForegroundWindowAsync(ct).ConfigureAwait(false);
        if (foreground?.WindowHandle != target.WindowHandle || foreground.ProcessId != target.ProcessId)
            throw new DiveError("目标窗口已变化，请重新选择。");
    }

    private async Task SteerAsync(PromptSubmission submission)
    {
        if (_session is not { } current || !_host.TaskActive || _target is not { } target)
            throw new DiveError("没有正在运行的任务。请重新打开指令条。");
        if (current.GetSnapshot().Phase == SessionPhase.Confirming)
            throw new DiveError("请先处理当前操作的确认请求。");
        await FocusAsync(target, _lifetime.Token);
        await current.SteerFromLauncherAsync(submission.Text);
    }

    private void Post(AirCueSession session, System.Action action) =>
        _post(() => { if (!_disposed && _session == session) action(); });

    private void Display(SessionStateSnapshot state)
    {
        var (status, message, active) = state.Phase switch
        {
            SessionPhase.Completed => (AssistantUiState.Idle, "已完成 · " + state.StatusBanner, false),
            SessionPhase.Stopped => (AssistantUiState.Idle, state.StatusBanner, false),
            SessionPhase.Failed => (AssistantUiState.Error, state.LastError ?? "任务失败，请重试。", false),
            SessionPhase.Paused when state.Paused => (AssistantUiState.Paused, state.StatusBanner, true),
            SessionPhase.Paused => (AssistantUiState.Question, state.StatusBanner, false),
            SessionPhase.Confirming => (AssistantUiState.Paused, "请确认下一步操作。", true),
            SessionPhase.Executing => (AssistantUiState.Acting, $"正在执行第 {state.Step} 步", true),
            SessionPhase.Verifying => (AssistantUiState.Acting, "正在核对操作结果…", true),
            _ => (AssistantUiState.Thinking, "正在分析目标窗口…", true)
        };
        _host.ReportTask(status, TextRedaction.Compact(TextRedaction.Redact(message), 500), active);
    }

    private void OnPreferencesChanged(object? sender, Preferences preferences) =>
        Stop(sender, EventArgs.Empty);

    private async void Stop(object? sender, EventArgs args)
    {
        if (_session is not { } current || !_host.TaskActive) return;
        try { await current.StopAsync(); }
        catch (ObjectDisposedException) { }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _host.PromptSubmitted -= StartAsync;
        _host.SteeringSubmitted -= SteerAsync;
        _host.StopRequested -= Stop;
        _host.PreferencesChanged -= OnPreferencesChanged;
        _lifetime.Cancel();
        _session?.DisposeAsync().AsTask().GetAwaiter().GetResult();
        _session = null;
        _lifetime.Dispose();
    }
}
