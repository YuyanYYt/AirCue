using System.Collections.ObjectModel;
using AirCue.App.Services;
using AirCue.Core.Domain;

namespace AirCue.App.ViewModels;

/// <summary>
/// ViewModel for Surface #1: bottom-right Acrylic <c>QuickPanelWindow</c> (<c>380x468 dip</c>).
/// </summary>
public sealed class QuickPanelViewModel : ViewModelBase
{
    private readonly AirCueAppHost _host;
    private AssistantUiState _status = AssistantUiState.Idle;
    private string _quickInput = string.Empty;
    private string _selectedPresetId = string.Empty;
    private bool _guideMode;
    private bool _notesOpen;
    private bool _isListening;
    private bool _screenSharingDetected;
    private CalibrationBadgeInfo _calibration = CalibrationBadgeInfo.Pending;

    /// <summary>Available provider presets synced from <see cref="Preferences"/>.</summary>
    public ObservableCollection<ProviderPreset> Presets { get; } = [];

    /// <summary>Current assistant status.</summary>
    public AssistantUiState Status
    {
        get => _status;
        private set
        {
            if (SetProperty(ref _status, value))
            {
                OnPropertyChanged(nameof(StatusBadgeText));
                IsListening = value == AssistantUiState.Listening;
            }
        }
    }

    /// <summary>Localized compact status badge text.</summary>
    public string StatusBadgeText => Status.GetBadgeText();

    /// <summary>True while microphone capture is active (drives breathing mic orb).</summary>
    public bool IsListening
    {
        get => _isListening;
        private set => SetProperty(ref _isListening, value);
    }

    /// <summary>Quick command text box contents.</summary>
    public string QuickInput
    {
        get => _quickInput;
        set
        {
            if (SetProperty(ref _quickInput, value))
            {
                SubmitCommand.RaiseCanExecuteChanged();
            }
        }
    }

    /// <summary>Active preset identifier.</summary>
    public string SelectedPresetId
    {
        get => _selectedPresetId;
        set
        {
            if (SetProperty(ref _selectedPresetId, value) && !string.IsNullOrEmpty(value))
            {
                var updated = _host.CurrentPreferences with { ActiveProviderId = value };
                _host.UpdatePreferences(updated);
            }
        }
    }

    /// <summary>True when annotate-only Guide Mode is enabled.</summary>
    public bool GuideMode
    {
        get => _guideMode;
        set
        {
            if (SetProperty(ref _guideMode, value))
            {
                _host.UpdatePreferences(_host.CurrentPreferences with { GuideMode = value });
                _host.SetUiState(value ? AssistantUiState.GuideOnly : AssistantUiState.Idle);
            }
        }
    }

    /// <summary>Tracks Floating Notes toggle button state.</summary>
    public bool NotesOpen
    {
        get => _notesOpen;
        set => SetProperty(ref _notesOpen, value);
    }

    /// <summary>True when meeting/screen-share software was detected heuristically.</summary>
    public bool ScreenSharingDetected
    {
        get => _screenSharingDetected;
        private set => SetProperty(ref _screenSharingDetected, value);
    }

    /// <summary><c>v0.6.3</c> zero-config coordinate auto-calibration badge.</summary>
    public CalibrationBadgeInfo Calibration
    {
        get => _calibration;
        private set
        {
            if (SetProperty(ref _calibration, value))
            {
                OnPropertyChanged(nameof(CalibrationLabel));
                OnPropertyChanged(nameof(CalibrationTooltip));
            }
        }
    }

    /// <summary>Short single-line auto-calibration pill text.</summary>
    public string CalibrationLabel => Calibration.DisplayLabel;

    /// <summary>Hover tooltip summarizing A/B Euclidean error stats.</summary>
    public string CalibrationTooltip => Calibration.TooltipSummary;

    /// <summary>Toggles microphone voice capture.</summary>
    public RelayCommand ToggleVoiceCommand { get; }

    /// <summary>Submits the quick text instruction.</summary>
    public RelayCommand SubmitCommand { get; }

    /// <summary>Toggles Floating Notes window.</summary>
    public RelayCommand ToggleNotesCommand { get; }

    /// <summary>Clears all Direct2D overlay annotations.</summary>
    public RelayCommand ClearAnnotationsCommand { get; }

    /// <summary>Opens the independent Mica Alt Settings window.</summary>
    public RelayCommand OpenSettingsCommand { get; }

    /// <summary>Initializes the ViewModel bound to <paramref name="host"/>.</summary>
    public QuickPanelViewModel(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        _host = host;

        ToggleVoiceCommand = new RelayCommand(() => _host.RequestVoiceToggle());
        SubmitCommand = new RelayCommand(() => TrySubmit(), () => TextRedaction.Trimmed(QuickInput).Length > 0);
        ToggleNotesCommand = new RelayCommand(() =>
        {
            NotesOpen = !NotesOpen;
            _host.RequestToggleNotes();
        });
        ClearAnnotationsCommand = new RelayCommand(() => _host.RequestClearAnnotations());
        OpenSettingsCommand = new RelayCommand(() => _host.RequestOpenSettings());

        SyncFromPreferences(_host.CurrentPreferences);
        Status = _host.UiState;
        Calibration = _host.CalibrationBadge;
        ScreenSharingDetected = _host.IsScreenSharingDetected;

        _host.UiStateChanged += (_, state) => Status = state;
        _host.PreferencesChanged += (_, prefs) => SyncFromPreferences(prefs);
        _host.CalibrationChanged += (_, badge) => Calibration = badge;
    }

    private void SyncFromPreferences(Preferences prefs)
    {
        Presets.Clear();
        foreach (var preset in prefs.Providers)
        {
            Presets.Add(preset);
        }

        _selectedPresetId = prefs.ActiveProviderId;
        OnPropertyChanged(nameof(SelectedPresetId));

        _guideMode = prefs.GuideMode;
        OnPropertyChanged(nameof(GuideMode));

        ScreenSharingDetected = _host.IsScreenSharingDetected;
    }

    internal bool TrySubmit()
    {
        string text = QuickInput;
        if (!_host.TrySubmitPrompt(text, isSteering: false))
        {
            return false;
        }

        if (QuickInput == text) QuickInput = string.Empty;
        return true;
    }
}
