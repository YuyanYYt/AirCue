using System.Collections.ObjectModel;
using AirCue.App.Services;
using AirCue.Core.Domain;

namespace AirCue.App.ViewModels;

/// <summary>
/// ViewModel for Surface #8: <c>OnboardingDoctorView</c>
/// (3-step wizard + 5-check Windows Doctor card + 10s annotate-only first run).
/// </summary>
public sealed class OnboardingDoctorViewModel : ViewModelBase
{
    private readonly AirCueAppHost _host;
    private int _currentStep;
    private bool _isRunningDoctor;
    private bool _isFirstRunActive;
    private int _firstRunSecondsRemaining = 10;
    private string _statusText = "随时开始 3 步快速检查。";

    /// <summary>5-check Windows Doctor items.</summary>
    public ObservableCollection<DoctorCheckItem> DoctorChecks { get; } = [];

    /// <summary>Zero-based step index: 0 = Welcome &amp; Privacy, 1 = Windows Doctor, 2 = 10s Annotate-Only First Run.</summary>
    public int CurrentStep
    {
        get => _currentStep;
        set
        {
            int clamped = Math.Clamp(value, 0, 2);
            if (SetProperty(ref _currentStep, clamped))
            {
                OnPropertyChanged(nameof(IsStep0));
                OnPropertyChanged(nameof(IsStep1));
                OnPropertyChanged(nameof(IsStep2));
                OnPropertyChanged(nameof(CanGoBack));
                OnPropertyChanged(nameof(NextButtonLabel));
            }
        }
    }

    /// <summary>True on Step 1 (Welcome &amp; Privacy).</summary>
    public bool IsStep0 => CurrentStep == 0;

    /// <summary>True on Step 2 (5-check Windows Doctor).</summary>
    public bool IsStep1 => CurrentStep == 1;

    /// <summary>True on Step 3 (10s annotate-only first run).</summary>
    public bool IsStep2 => CurrentStep == 2;

    /// <summary>True when Previous button should be enabled.</summary>
    public bool CanGoBack => CurrentStep > 0;

    /// <summary>Primary footer navigation label.</summary>
    public string NextButtonLabel => CurrentStep switch
    {
        0 => "下一步：环境自检",
        1 => "下一步：安全初体验",
        _ => "完成并开始使用",
    };

    /// <summary>True while Doctor checks are executing.</summary>
    public bool IsRunningDoctor
    {
        get => _isRunningDoctor;
        private set => SetProperty(ref _isRunningDoctor, value);
    }

    /// <summary>True while the 10-second annotate-only demo countdown is active.</summary>
    public bool IsFirstRunActive
    {
        get => _isFirstRunActive;
        private set => SetProperty(ref _isFirstRunActive, value);
    }

    /// <summary>Remaining seconds for the 10s annotate-only first-run preview.</summary>
    public int FirstRunSecondsRemaining
    {
        get => _firstRunSecondsRemaining;
        private set
        {
            if (SetProperty(ref _firstRunSecondsRemaining, value))
            {
                OnPropertyChanged(nameof(FirstRunCountdownLabel));
            }
        }
    }

    /// <summary>Formatted countdown pill text.</summary>
    public string FirstRunCountdownLabel => IsFirstRunActive
        ? $"只标不点体验中 · 剩余 {FirstRunSecondsRemaining} 秒"
        : (FirstRunSecondsRemaining == 0 ? "初体验完成！已自动清除标注。" : "10 秒安全初体验（不执行任何真实点击）");

    /// <summary>Inline status message.</summary>
    public string StatusText
    {
        get => _statusText;
        private set => SetProperty(ref _statusText, value);
    }

    /// <summary>Raised when the user completes onboarding.</summary>
    public event EventHandler? Completed;

    /// <summary>Initializes the ViewModel bound to <paramref name="host"/>.</summary>
    public OnboardingDoctorViewModel(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        _host = host;
        if (host.SettingsLoadWarning.Length > 0) StatusText = host.SettingsLoadWarning;
    }

    /// <summary>Executes the 5-check Windows Doctor diagnostics.</summary>
    public async Task RunDoctorAsync(CancellationToken ct = default)
    {
        if (IsRunningDoctor)
        {
            return;
        }

        IsRunningDoctor = true;
        StatusText = "正在检测麦克风、WGC 自隐身、UIPI 边界、全局热键与坐标探针…";
        try
        {
            var items = await _host.RunDoctorChecksAsync(ct);
            DoctorChecks.Clear();
            foreach (var item in items)
            {
                DoctorChecks.Add(item);
            }

            int fails = items.Count(i => i.Status == DoctorCheckStatus.Fail);
            int warns = items.Count(i => i.Status == DoctorCheckStatus.Warning);
            StatusText = fails > 0
                ? $"检测完成：{fails} 项需处理，{warns} 项提示。"
                : warns > 0
                    ? $"检测完成：无阻塞错误，{warns} 项边界提示。"
                    : "5 项自检全部通过！";
        }
        finally
        {
            IsRunningDoctor = false;
        }
    }

    /// <summary>Runs the 10-second annotate-only Guide Mode walkthrough with zero real clicks.</summary>
    public async Task StartAnnotateOnlyFirstRunAsync(CancellationToken ct = default)
    {
        if (IsFirstRunActive)
        {
            return;
        }

        IsFirstRunActive = true;
        FirstRunSecondsRemaining = 10;
        _host.UpdatePreferences(_host.CurrentPreferences with { GuideMode = true });
        _host.SetUiState(AssistantUiState.GuideOnly);
        StatusText = "正在演示只标不点标注层（WDA_EXCLUDEFROMCAPTURE 已隐身）…";

        _host.EmitAnnotation(AnnotationItem.Create(
            new ScreenRect(420, 220, 260, 68),
            AnnotationShape.Box,
            "示例目标（仅标注不点击）"));

        try
        {
            for (int s = 9; s >= 0; s--)
            {
                await Task.Delay(TimeSpan.FromSeconds(1), ct);
                FirstRunSecondsRemaining = s;
            }
        }
        catch (OperationCanceledException)
        {
            // Cleanly stop countdown when view closes.
        }
        finally
        {
            _host.RequestClearAnnotations();
            IsFirstRunActive = false;
            StatusText = FirstRunSecondsRemaining == 0
                ? "10 秒安全初体验已完成，您可以随时切换正常模式或继续使用只标不点。"
                : "已停止初体验并清除示例标注。";
        }
    }

    /// <summary>Navigates back one wizard step.</summary>
    public void GoBack() => CurrentStep--;

    /// <summary>Advances to the next wizard step or completes onboarding.</summary>
    public async Task GoNextOrCompleteAsync()
    {
        if (CurrentStep < 2)
        {
            CurrentStep++;
            return;
        }

        try
        {
            await _host.CompleteOnboardingAsync();
        }
        catch (Exception ex) when (AirCueAppHost.IsStorageFailure(ex))
        {
            StatusText = _host.SettingsLoadWarning.Length > 0
                ? _host.SettingsLoadWarning
                : "无法保存引导进度，请检查本机存储权限后重试。";
            return;
        }
        Completed?.Invoke(this, EventArgs.Empty);
    }
}
