using AirCue.App.Services;
using AirCue.Core.Domain;

namespace AirCue.App.ViewModels;

/// <summary>
/// ViewModel for Surface #2: bottom-center <c>VoiceCapsuleWindow</c>
/// (<c>228x38 dip</c> compact / <c>356x40 dip</c> expanded, <c>12 dip</c> above taskbar).
/// </summary>
public sealed class VoiceCapsuleViewModel : ViewModelBase
{
    /// <summary>Compact idle capsule width in DIP.</summary>
    public const double CompactWidthDip = 228.0;
    /// <summary>Compact idle capsule height in DIP.</summary>
    public const double CompactHeightDip = 38.0;
    /// <summary>Expanded active capsule width in DIP.</summary>
    public const double ExpandedWidthDip = 356.0;
    /// <summary>Expanded active capsule height in DIP.</summary>
    public const double ExpandedHeightDip = 40.0;

    /// <summary>Number of waveform bars matching <c>WaveBar0..WaveBar5</c> in <c>VoiceCapsuleWindow.xaml</c>.</summary>
    public const int WaveformBarCount = 6;

    private readonly AirCueAppHost _host;
    private AssistantUiState _status = AssistantUiState.Idle;
    private bool _isExpanded;
    private string _transcriptTail = string.Empty;
    private int _backlogCount;
    private string _replyBubbleText = string.Empty;
    private string _hudBannerText = string.Empty;
    private CapsuleSnapEdge _snapEdge = CapsuleSnapEdge.BottomCenter;
    private double[] _waveformLevels = new double[WaveformBarCount];
    private ScreenPoint? _avoidTargetPx;

    /// <summary>Current assistant UI state.</summary>
    public AssistantUiState Status
    {
        get => _status;
        set
        {
            if (SetProperty(ref _status, value))
            {
                IsExpanded = value is AssistantUiState.Listening or AssistantUiState.Thinking or AssistantUiState.Acting or AssistantUiState.Question
                    || !string.IsNullOrEmpty(TranscriptTail);
                OnPropertyChanged(nameof(CapsuleWidthDip));
                OnPropertyChanged(nameof(CapsuleHeightDip));
                OnPropertyChanged(nameof(StatusLabel));
            }
        }
    }

    /// <summary>True when showing the wider <c>356x40 dip</c> live transcript layout.</summary>
    public bool IsExpanded
    {
        get => _isExpanded;
        private set
        {
            if (SetProperty(ref _isExpanded, value))
            {
                OnPropertyChanged(nameof(CapsuleWidthDip));
                OnPropertyChanged(nameof(CapsuleHeightDip));
            }
        }
    }

    /// <summary>Logical capsule width in DIP.</summary>
    public double CapsuleWidthDip => IsExpanded ? ExpandedWidthDip : CompactWidthDip;

    /// <summary>Logical capsule height in DIP.</summary>
    public double CapsuleHeightDip => IsExpanded ? ExpandedHeightDip : CompactHeightDip;

    /// <summary>Compact localized status text.</summary>
    public string StatusLabel => Status.GetBadgeText();

    /// <summary>Trailing live transcript snippet shown inside the expanded capsule.</summary>
    public string TranscriptTail
    {
        get => _transcriptTail;
        set
        {
            string safe = TextRedaction.Compact(TextRedaction.Redact(value), 42);
            if (SetProperty(ref _transcriptTail, safe))
            {
                IsExpanded = !string.IsNullOrEmpty(safe)
                    || Status is AssistantUiState.Listening or AssistantUiState.Thinking or AssistantUiState.Acting or AssistantUiState.Question;
            }
        }
    }

    /// <summary>Pending queued tasks/utterances rendered as <c>[+N]</c>.</summary>
    public int BacklogCount
    {
        get => _backlogCount;
        set
        {
            int clamped = Math.Max(0, value);
            if (SetProperty(ref _backlogCount, clamped))
            {
                OnPropertyChanged(nameof(HasBacklog));
                OnPropertyChanged(nameof(BacklogBadgeText));
            }
        }
    }

    /// <summary>True when at least one pending item is queued.</summary>
    public bool HasBacklog => BacklogCount > 0;

    /// <summary>Formatted badge text (<c>+N</c>).</summary>
    public string BacklogBadgeText => $"+{BacklogCount}";

    /// <summary>Upward-stacked assistant reply bubble text.</summary>
    public string ReplyBubbleText
    {
        get => _replyBubbleText;
        set
        {
            string safe = TextRedaction.Redact(value);
            if (SetProperty(ref _replyBubbleText, safe))
            {
                OnPropertyChanged(nameof(HasReplyBubble));
            }
        }
    }

    /// <summary>True when the upward-stacked reply bubble should be visible.</summary>
    public bool HasReplyBubble => !string.IsNullOrWhiteSpace(ReplyBubbleText);

    /// <summary>Upward-stacked transient HUD banner text (e.g., screen-share or UIPI notice).</summary>
    public string HudBannerText
    {
        get => _hudBannerText;
        set
        {
            string safe = TextRedaction.Redact(value);
            if (SetProperty(ref _hudBannerText, safe))
            {
                OnPropertyChanged(nameof(HasHudBanner));
            }
        }
    }

    /// <summary>True when the upward-stacked HUD banner should be visible.</summary>
    public bool HasHudBanner => !string.IsNullOrWhiteSpace(HudBannerText);

    /// <summary>Preferred horizontal dock edge after drag-snap.</summary>
    public CapsuleSnapEdge SnapEdge
    {
        get => _snapEdge;
        set => SetProperty(ref _snapEdge, value);
    }

    /// <summary>Normalized 0..1 bar amplitudes for the capsule waveform visualizer.</summary>
    public double[] WaveformLevels
    {
        get => _waveformLevels;
        private set => SetProperty(ref _waveformLevels, value);
    }

    /// <summary>Optional active click target in physical pixels to dodge dynamically.</summary>
    public ScreenPoint? AvoidTargetPx
    {
        get => _avoidTargetPx;
        set => SetProperty(ref _avoidTargetPx, value);
    }

    /// <summary>Initializes the ViewModel bound to <paramref name="host"/>.</summary>
    public VoiceCapsuleViewModel(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        _host = host;
        Status = _host.UiState;
        _host.UiStateChanged += (_, state) => Status = state;
    }

    /// <summary>Updates waveform levels clamped to <c>[0.12, 1.0]</c>.</summary>
    public void UpdateWaveform(ReadOnlySpan<double> samples)
    {
        var next = new double[WaveformBarCount];
        for (int i = 0; i < next.Length; i++)
        {
            double val = i < samples.Length && double.IsFinite(samples[i]) ? samples[i] : 0.12;
            next[i] = Math.Clamp(val, 0.12, 1.0);
        }
        WaveformLevels = next;
    }

    /// <summary>Updates drag-snapped edge from final horizontal center ratio.</summary>
    public void SnapFromHorizontalRatio(double normalizedCenterX)
    {
        SnapEdge = normalizedCenterX < 0.33
            ? CapsuleSnapEdge.BottomLeft
            : normalizedCenterX > 0.67
                ? CapsuleSnapEdge.BottomRight
                : CapsuleSnapEdge.BottomCenter;
    }

    /// <summary>Requests toggling voice capture from clicking the capsule.</summary>
    public void ToggleVoice() => _host.RequestVoiceToggle();
}
