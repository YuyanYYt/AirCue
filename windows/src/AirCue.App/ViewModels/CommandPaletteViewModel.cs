using AirCue.App.Services;
using AirCue.Core.Domain;

namespace AirCue.App.ViewModels;

/// <summary>
/// ViewModel for Surface #3: <c>CommandPaletteWindow</c> (<c>520x52 dip</c>, 28% screen height,
/// <c>Ctrl+Alt+Space</c>, auto-switches to steering mode during active run, restores prior HWND on Esc).
/// </summary>
public sealed class CommandPaletteViewModel : ViewModelBase
{
    private readonly AirCueAppHost _host;
    private string _queryText = string.Empty;
    private bool _isSteeringMode;
    private string _activeAppName = string.Empty;
    private nint _priorForegroundHwnd;

    /// <summary>Current text entered in the palette input box.</summary>
    public string QueryText
    {
        get => _queryText;
        set => SetProperty(ref _queryText, value);
    }

    /// <summary>True when a task is actively running and the palette enters steering mode.</summary>
    public bool IsSteeringMode
    {
        get => _isSteeringMode;
        private set
        {
            if (SetProperty(ref _isSteeringMode, value))
            {
                OnPropertyChanged(nameof(ModeBadgeText));
                OnPropertyChanged(nameof(PlaceholderText));
            }
        }
    }

    /// <summary>Foreground app label displayed in the steering mode badge.</summary>
    public string ActiveAppName
    {
        get => _activeAppName;
        private set
        {
            if (SetProperty(ref _activeAppName, value))
            {
                OnPropertyChanged(nameof(ModeBadgeText));
            }
        }
    }

    /// <summary>Compact badge text shown left of the input box.</summary>
    public string ModeBadgeText => IsSteeringMode
        ? (string.IsNullOrEmpty(ActiveAppName) ? "⚡ 纠偏" : $"⚡ 纠偏 · {ActiveAppName}")
        : "AirCue";

    /// <summary>Context-sensitive placeholder text.</summary>
    public string PlaceholderText => IsSteeringMode
        ? "输入新的纠偏指令，Enter 立即热改任务方向（Esc 还原焦点）…"
        : "告诉 AirCue 下一步要做什么（Ctrl+Alt+Space 呼出 / Esc 取消）…";

    /// <summary>Previously focused external <c>HWND</c> restored when canceling or pressing Esc.</summary>
    public nint PriorForegroundHwnd
    {
        get => _priorForegroundHwnd;
        private set => SetProperty(ref _priorForegroundHwnd, value);
    }

    /// <summary>Initializes the ViewModel bound to <paramref name="host"/>.</summary>
    public CommandPaletteViewModel(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        _host = host;
        RefreshModeFromHost();
        _host.UiStateChanged += (_, _) => RefreshModeFromHost();
    }

    /// <summary>Prepares palette state immediately before showing.</summary>
    public void PrepareShow(nint capturedPriorHwnd)
    {
        PriorForegroundHwnd = capturedPriorHwnd;
        QueryText = string.Empty;
        RefreshModeFromHost();
    }

    /// <summary>Submits the entered text as either a new task or a mid-run steering directive.</summary>
    internal async Task<bool> TrySubmitAsync(Func<string, bool> confirm)
    {
        string text = TextRedaction.Trimmed(QueryText);
        if (text.Length == 0)
        {
            return false;
        }

        bool steering = IsSteeringMode;
        if (!await _host.TrySubmitPromptAsync(new(text, PriorForegroundHwnd, confirm), steering))
            return false;
        QueryText = string.Empty;
        return true;
    }

    /// <summary>Clears input and returns the saved foreground <c>HWND</c> for restoration.</summary>
    public nint ConsumePriorHwndForCancel()
    {
        QueryText = string.Empty;
        nint saved = PriorForegroundHwnd;
        PriorForegroundHwnd = nint.Zero;
        return saved;
    }

    private void RefreshModeFromHost()
    {
        IsSteeringMode = _host.UiState is AssistantUiState.Thinking or AssistantUiState.Acting or AssistantUiState.Paused;
        ActiveAppName = TextRedaction.Compact(_host.ActiveAppName, 18);
    }
}
