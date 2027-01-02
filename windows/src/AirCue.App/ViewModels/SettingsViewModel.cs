using System.Collections.ObjectModel;
using AirCue.App.Services;
using AirCue.Core.Domain;
using AirCue.Core.Protocols;
using AirCue.Platform.Windows.Input;

namespace AirCue.App.ViewModels;

/// <summary>
/// ViewModel for Surface #7: independent Mica Alt <c>SettingsWindow</c> (<c>880x620 dip</c>,
/// 5-item left <c>NavigationView</c>: Overview / Vision &amp; Grounding / Voice Channel /
/// Hotkeys &amp; Doctor / Advanced).
/// </summary>
public sealed class SettingsViewModel : ViewModelBase
{
    private readonly AirCueAppHost _host;
    private Preferences _draft;
    private string _selectedSection = "overview";
    private string _activeBaseUrl = string.Empty;
    private string _activeModel = string.Empty;
    private string _activeFallbackModel = string.Empty;
    private string _pendingApiKey = string.Empty;
    private bool _hasUnsavedChanges;
    private string _saveBanner = string.Empty;
    private CalibrationBadgeInfo _calibration = CalibrationBadgeInfo.Pending;
    private CoordinateOverrideMode _coordinateOverride = CoordinateOverrideMode.Auto;
    private bool _highRiskConfirm = true;
    private bool _strictMode;
    private bool _keepHistory = true;
    private bool _longTermMemory = true;
    private bool _privatePointer = true;
    private bool _speakWhileExecuting = true;
    private int _maxSteps = 14;
    private SpeechSource _speechSource = SpeechSource.System;
    private RealtimeVoiceTransport _voiceTransport = RealtimeVoiceTransport.Auto;
    private string _customSpeechEndpoint = string.Empty;
    private string _customSpeechModel = string.Empty;

    /// <summary>5-item navigation keys mirroring RFC/design spec.</summary>
    public static IReadOnlyList<string> SectionKeys { get; } =
    [
        "overview",
        "vision",
        "voice",
        "hotkeys_doctor",
        "advanced",
    ];

    /// <summary>Configured provider presets.</summary>
    public ObservableCollection<ProviderPreset> Presets { get; } = [];

    /// <summary>Latest 5-check Windows Doctor results shown in Hotkeys &amp; Doctor tab.</summary>
    public ObservableCollection<DoctorCheckItem> DoctorChecks { get; } = [];

    /// <summary>Editable hotkey bindings shown in Hotkeys &amp; Doctor tab.</summary>
    public ObservableCollection<HotkeyConfigEntry> Hotkeys { get; } = [];

    /// <summary>Currently active NavigationView tag.</summary>
    public string SelectedSection
    {
        get => _selectedSection;
        set => SetProperty(ref _selectedSection, value);
    }

    /// <summary>Active preset base URL.</summary>
    public string ActiveBaseUrl
    {
        get => _activeBaseUrl;
        set { if (SetProperty(ref _activeBaseUrl, value)) MarkDirty(); }
    }

    /// <summary>Active preset primary model name.</summary>
    public string ActiveModel
    {
        get => _activeModel;
        set { if (SetProperty(ref _activeModel, value)) MarkDirty(); }
    }

    /// <summary>Active preset fallback/grounding model name.</summary>
    public string ActiveFallbackModel
    {
        get => _activeFallbackModel;
        set { if (SetProperty(ref _activeFallbackModel, value)) MarkDirty(); }
    }

    /// <summary>
    /// Transient API key typed by the user. Never written into <c>preferences.json</c>;
    /// persisted strictly through <c>ISecretVaultAndPaths.SetSecretAsync</c> (DPAPI) and cleared immediately.
    /// </summary>
    public string PendingApiKey
    {
        get => _pendingApiKey;
        set { if (SetProperty(ref _pendingApiKey, value)) MarkDirty(); }
    }

    /// <summary><c>v0.6.3</c> clean auto-calibration capsule shown in Vision &amp; Grounding (no confusing dropdown!).</summary>
    public CalibrationBadgeInfo Calibration
    {
        get => _calibration;
        private set
        {
            if (SetProperty(ref _calibration, value))
            {
                OnPropertyChanged(nameof(CalibrationDisplayLabel));
                OnPropertyChanged(nameof(CalibrationTooltip));
            }
        }
    }

    /// <summary>Clean single-line label, e.g. <c>自动（原图像素 1288×728）</c>.</summary>
    public string CalibrationDisplayLabel => Calibration.DisplayLabel;

    /// <summary>Hover tooltip showing A/B Euclidean error stats.</summary>
    public string CalibrationTooltip => Calibration.TooltipSummary;

    /// <summary>Manual coordinate override tucked STRICTLY inside the Advanced section.</summary>
    public CoordinateOverrideMode CoordinateOverride
    {
        get => _coordinateOverride;
        set
        {
            if (SetProperty(ref _coordinateOverride, value))
            {
                OnPropertyChanged(nameof(CoordinateOverrideIndex));
                MarkDirty();
            }
        }
    }

    /// <summary>ComboBox index mapping for Advanced manual coordinate override.</summary>
    public int CoordinateOverrideIndex
    {
        get => (int)CoordinateOverride;
        set => CoordinateOverride = (CoordinateOverrideMode)Math.Clamp(value, 0, 2);
    }

    /// <summary>Speech recognition source selection.</summary>
    public SpeechSource SpeechSource
    {
        get => _speechSource;
        set
        {
            if (SetProperty(ref _speechSource, value))
            {
                OnPropertyChanged(nameof(SpeechSourceIndex));
                MarkDirty();
            }
        }
    }

    /// <summary>Index adapter for Voice Channel ComboBox.</summary>
    public int SpeechSourceIndex
    {
        get => (int)SpeechSource;
        set => SpeechSource = Enum.IsDefined(typeof(SpeechSource), value) ? (SpeechSource)value : SpeechSource.System;
    }

    /// <summary>Realtime voice transport selection.</summary>
    public RealtimeVoiceTransport VoiceTransport
    {
        get => _voiceTransport;
        set
        {
            if (SetProperty(ref _voiceTransport, value))
            {
                OnPropertyChanged(nameof(VoiceTransportIndex));
                MarkDirty();
            }
        }
    }

    /// <summary>Index adapter for realtime transport ComboBox.</summary>
    public int VoiceTransportIndex
    {
        get => (int)VoiceTransport;
        set => VoiceTransport = Enum.IsDefined(typeof(RealtimeVoiceTransport), value) ? (RealtimeVoiceTransport)value : RealtimeVoiceTransport.Auto;
    }

    /// <summary>Custom speech endpoint URL.</summary>
    public string CustomSpeechEndpoint
    {
        get => _customSpeechEndpoint;
        set { if (SetProperty(ref _customSpeechEndpoint, value)) MarkDirty(); }
    }

    /// <summary>Custom speech model ID.</summary>
    public string CustomSpeechModel
    {
        get => _customSpeechModel;
        set { if (SetProperty(ref _customSpeechModel, value)) MarkDirty(); }
    }

    /// <summary>Allow narration audio while executing actions.</summary>
    public bool SpeakWhileExecuting
    {
        get => _speakWhileExecuting;
        set { if (SetProperty(ref _speakWhileExecuting, value)) MarkDirty(); }
    }

    /// <summary>Require explicit manual confirmation for high-risk actions.</summary>
    public bool HighRiskConfirm
    {
        get => _highRiskConfirm;
        set { if (SetProperty(ref _highRiskConfirm, value)) MarkDirty(); }
    }

    /// <summary>Enable strict safety review policy.</summary>
    public bool StrictMode
    {
        get => _strictMode;
        set { if (SetProperty(ref _strictMode, value)) MarkDirty(); }
    }

    /// <summary>Keep local SQLite execution history.</summary>
    public bool KeepHistory
    {
        get => _keepHistory;
        set { if (SetProperty(ref _keepHistory, value)) MarkDirty(); }
    }

    /// <summary>Enable local long-term preference memory.</summary>
    public bool LongTermMemory
    {
        get => _longTermMemory;
        set { if (SetProperty(ref _longTermMemory, value)) MarkDirty(); }
    }

    /// <summary>Prefer private virtual AI cursor overlay where possible.</summary>
    public bool PrivatePointer
    {
        get => _privatePointer;
        set { if (SetProperty(ref _privatePointer, value)) MarkDirty(); }
    }

    /// <summary>Maximum planner steps per task run.</summary>
    public int MaxSteps
    {
        get => _maxSteps;
        set { if (SetProperty(ref _maxSteps, Math.Clamp(value, 1, 100))) MarkDirty(); }
    }

    /// <summary>True when draft differs from committed preferences.</summary>
    public bool HasUnsavedChanges
    {
        get => _hasUnsavedChanges;
        private set => SetProperty(ref _hasUnsavedChanges, value);
    }

    /// <summary>Inline save confirmation or DPAPI warning shown in footer.</summary>
    public string SaveBanner
    {
        get => _saveBanner;
        private set => SetProperty(ref _saveBanner, value);
    }

    /// <summary>Initializes the Settings ViewModel bound to <paramref name="host"/>.</summary>
    public SettingsViewModel(AirCueAppHost host)
    {
        ArgumentNullException.ThrowIfNull(host);
        _host = host;
        _draft = host.CurrentPreferences;
        Calibration = host.CalibrationBadge;
        _host.CalibrationChanged += (_, badge) => Calibration = badge;

        Hotkeys.Add(new HotkeyConfigEntry("palette", "全局指令与中途纠偏条", "Ctrl+Alt+Space", true));
        Hotkeys.Add(new HotkeyConfigEntry("ptt", "按住对讲（WH_KEYBOARD_LL）", VoiceTriggerHotkey.DefaultDisplayLabel, true));
        Hotkeys.Add(new HotkeyConfigEntry("guide", "切换只标不点模式", "Ctrl+Alt+G", true));
        Hotkeys.Add(new HotkeyConfigEntry("clear", "清除屏幕标注", "Ctrl+Alt+C", true));

        LoadFromPreferences(host.CurrentPreferences);
        SaveBanner = host.SettingsLoadWarning;
    }

    /// <summary>Reverts unsaved edits back to the host's committed preferences.</summary>
    public void ResetDraft()
    {
        PendingApiKey = string.Empty;
        LoadFromPreferences(_host.CurrentPreferences);
        SaveBanner = _host.SettingsLoadWarning.Length > 0
            ? _host.SettingsLoadWarning : "已还原为当前生效配置。";
    }

    /// <summary>
    /// Saves DPAPI-protected API key (if entered) and commits preferences, then triggers
    /// background <c>v0.6.3</c> coordinate calibration when auto mode is active.
    /// </summary>
    public async Task SaveAndEnableAsync(CancellationToken ct = default)
    {
        var active = _draft.ActiveProvider with
        {
            BaseUrl = TextRedaction.Trimmed(ActiveBaseUrl),
            Model = TextRedaction.Trimmed(ActiveModel),
            FallbackModel = TextRedaction.Trimmed(ActiveFallbackModel),
        };

        var updatedProviders = _draft.Providers
            .Select(p => p.Id == active.Id ? active : p)
            .ToArray();

        var vault = _host.Services.SecretVaultAndPaths;
        if (vault is null || _host.SettingsStore is null || _host.SettingsLoadWarning.Length > 0)
        {
            SaveBanner = _host.SettingsLoadWarning.Length > 0
                ? _host.SettingsLoadWarning : "本机存储不可用，设置未保存。";
            return;
        }

        string key = PendingApiKey.Trim();
        if (key.Length > 0 && active.BaseUrl.Length == 0)
        {
            SaveBanner = "请先填写接口地址，设置和密钥均未保存。";
            return;
        }

        try
        {
            if (active.BaseUrl.Length > 0) _ = EndpointValidator.Normalize(active.BaseUrl);
            if (!string.IsNullOrWhiteSpace(CustomSpeechEndpoint))
                _ = EndpointValidator.ValidateRealtimeOverride(CustomSpeechEndpoint);
            foreach (string model in new[] { active.Model, active.FallbackModel, CustomSpeechModel })
            {
                if (!string.IsNullOrWhiteSpace(model)) _ = EndpointValidator.ValidateModelName(model);
            }
        }
        catch (DiveError)
        {
            SaveBanner = "设置未保存，请检查接口地址和模型名称。密钥只能填入密钥栏。";
            return;
        }

        var committed = (_draft with
        {
            Providers = updatedProviders,
            Recognition = SpeechSource,
            RealtimeVoiceTransport = VoiceTransport,
            CustomSpeechEndpoint = TextRedaction.Trimmed(CustomSpeechEndpoint),
            CustomSpeechModel = TextRedaction.Trimmed(CustomSpeechModel),
            SpeakWhileExecuting = SpeakWhileExecuting,
            HighRiskConfirm = true,
            Strict = StrictMode,
            KeepHistory = KeepHistory,
            LongTermMemoryEnabled = LongTermMemory,
            PrivatePointer = PrivatePointer,
            MaxSteps = MaxSteps,
        }).Validated();

        CoordinateSpace? manual = CoordinateOverride switch
        {
            CoordinateOverrideMode.Norm1000 => CoordinateSpace.Norm1000,
            CoordinateOverrideMode.ImagePixels => CoordinateSpace.ImagePixels,
            _ => null,
        };
        bool keyStored = false;
        try
        {
            if (key.Length > 0)
            {
                string scope = vault.NormalizeCredentialKey(active.BaseUrl, isSpeech: false);
                await vault.SetSecretAsync(scope, key.AsMemory(), ct);
                keyStored = true;
            }
            await _host.SettingsStore.SaveSettingsAsync(committed, manual, ct);
        }
        catch (Exception ex) when (AirCueAppHost.IsStorageFailure(ex))
        {
            SaveBanner = keyStored
                ? "密钥已加密保存，其他设置未保存。请检查文件权限后重试。"
                : "设置未保存，请检查本机存储权限和磁盘空间后重试。";
            return;
        }

        PendingApiKey = string.Empty;
        _draft = committed;
        _host.SetCoordinateOverride(CoordinateOverride);
        _host.UpdatePreferences(committed);
        HasUnsavedChanges = false;
        SaveBanner = active.BaseUrl.Length == 0 || active.Model.Length == 0
            ? "设置已保存到本机，使用模型前请补全接口地址和模型名称。"
            : "设置已保存到本机，尚未验证模型连接。";

        if (CoordinateOverride == CoordinateOverrideMode.Auto && !string.IsNullOrEmpty(active.BaseUrl))
        {
            _host.RequestRecalibrate();
        }
    }

    /// <summary>Triggers background <c>v0.6.3</c> coordinate recalibration.</summary>
    public void RequestRecalibrate() => _host.RequestRecalibrate();

    /// <summary>Executes the 5-check Windows Doctor suite and updates the list.</summary>
    public async Task RefreshDoctorAsync(CancellationToken ct = default)
    {
        var items = await _host.RunDoctorChecksAsync(ct);
        DoctorChecks.Clear();
        foreach (var item in items)
        {
            DoctorChecks.Add(item);
        }
    }

    private void LoadFromPreferences(Preferences prefs)
    {
        _draft = prefs;
        Presets.Clear();
        foreach (var p in prefs.Providers)
        {
            Presets.Add(p);
        }

        _activeBaseUrl = prefs.ActiveEndpoint;
        _activeModel = prefs.Model;
        _activeFallbackModel = prefs.FallbackModel;
        _speechSource = prefs.Recognition;
        _voiceTransport = prefs.RealtimeVoiceTransport;
        _customSpeechEndpoint = prefs.CustomSpeechEndpoint;
        _customSpeechModel = prefs.CustomSpeechModel;
        _speakWhileExecuting = prefs.SpeakWhileExecuting;
        _highRiskConfirm = prefs.HighRiskConfirm;
        _strictMode = prefs.Strict;
        _keepHistory = prefs.KeepHistory;
        _longTermMemory = prefs.LongTermMemoryEnabled;
        _privatePointer = prefs.PrivatePointer;
        _maxSteps = prefs.MaxSteps;
        _coordinateOverride = _host.CoordinateOverride;

        OnPropertyChanged(nameof(ActiveBaseUrl));
        OnPropertyChanged(nameof(ActiveModel));
        OnPropertyChanged(nameof(ActiveFallbackModel));
        OnPropertyChanged(nameof(SpeechSource));
        OnPropertyChanged(nameof(SpeechSourceIndex));
        OnPropertyChanged(nameof(VoiceTransport));
        OnPropertyChanged(nameof(VoiceTransportIndex));
        OnPropertyChanged(nameof(CustomSpeechEndpoint));
        OnPropertyChanged(nameof(CustomSpeechModel));
        OnPropertyChanged(nameof(SpeakWhileExecuting));
        OnPropertyChanged(nameof(HighRiskConfirm));
        OnPropertyChanged(nameof(StrictMode));
        OnPropertyChanged(nameof(KeepHistory));
        OnPropertyChanged(nameof(LongTermMemory));
        OnPropertyChanged(nameof(PrivatePointer));
        OnPropertyChanged(nameof(MaxSteps));
        OnPropertyChanged(nameof(CoordinateOverride));
        OnPropertyChanged(nameof(CoordinateOverrideIndex));

        HasUnsavedChanges = false;
    }

    private void MarkDirty()
    {
        HasUnsavedChanges = true;
        SaveBanner = _host.SettingsLoadWarning;
    }
}
