using System.Text.Json.Serialization;

namespace AirCue.Core.Domain;

/// <summary>Preferred transport for realtime voice sessions mirroring <c>RealtimeVoiceTransport</c>.</summary>
[JsonConverter(typeof(RealtimeVoiceTransportJsonConverter))]
public enum RealtimeVoiceTransport
{
    /// <summary>Automatically prefer WebRTC when available, falling back to Realtime WS.</summary>
    Auto,
    /// <summary>Force WebRTC transport.</summary>
    WebRtc,
    /// <summary>Force Realtime WebSocket transport.</summary>
    RealtimeWs,
}

/// <summary>Capture/image quality preset mirroring <c>Pace</c> in <c>Sources/Connection.swift</c>.</summary>
[JsonConverter(typeof(PaceJsonConverter))]
public enum Pace
{
    /// <summary>Fastest capture and smallest upload.</summary>
    Fast,
    /// <summary>Balanced latency and fidelity.</summary>
    Balanced,
    /// <summary>Highest resolution and JPEG quality.</summary>
    Precise,
}

/// <summary>Helper extensions for <see cref="Pace"/>.</summary>
public static class PaceExtensions
{
    /// <summary>Maximum encoded image dimension in pixels.</summary>
    public static int GetImageLimit(this Pace pace) => pace switch
    {
        Pace.Fast => 1024,
        Pace.Balanced => 1280,
        Pace.Precise => 1568,
        _ => 1280,
    };

    /// <summary>JPEG compression quality in <c>0..1</c>.</summary>
    public static double GetJpegQuality(this Pace pace) => pace switch
    {
        Pace.Fast => 0.64,
        Pace.Balanced => 0.72,
        Pace.Precise => 0.80,
        _ => 0.72,
    };
}

/// <summary>Model endpoint wire protocol mirroring <c>APIProtocol</c> in <c>Sources/Connection.swift</c>.</summary>
[JsonConverter(typeof(ApiProtocolJsonConverter))]
public enum ApiProtocol
{
    /// <summary>WebRTC 1:1 realtime stream (<c>webrtc_realtime</c>).</summary>
    WebRtc,
    /// <summary>WebSocket realtime stream (<c>realtime_stream</c>).</summary>
    Realtime,
    /// <summary>OpenAI Responses API (<c>responses</c>).</summary>
    Responses,
    /// <summary>OpenAI Chat Completions API (<c>chat_completions</c>).</summary>
    Chat,
}

/// <summary>Helper extensions for <see cref="ApiProtocol"/>.</summary>
public static class ApiProtocolExtensions
{
    /// <summary>True for streaming realtime protocols.</summary>
    public static bool IsRealtimeProtocol(this ApiProtocol protocol) =>
        protocol is ApiProtocol.WebRtc or ApiProtocol.Realtime;

    /// <summary>HTTP endpoint path suffix appended to base URL.</summary>
    public static string GetPathSuffix(this ApiProtocol protocol) => protocol switch
    {
        ApiProtocol.Chat => "/chat/completions",
        ApiProtocol.Responses => "/responses",
        _ => string.Empty,
    };

    /// <summary>Localized display title matching macOS <c>APIProtocol.title</c>.</summary>
    public static string GetTitle(this ApiProtocol protocol) => protocol switch
    {
        ApiProtocol.WebRtc => "WebRTC 1:1",
        ApiProtocol.Realtime => "WS 实时流",
        ApiProtocol.Responses => "Responses",
        ApiProtocol.Chat => "Chat",
        _ => protocol.ToString(),
    };
}

/// <summary>Model action emission format mirroring <c>ActionOutputMode</c>.</summary>
public enum ActionOutputMode
{
    /// <summary>Structured tool/function call.</summary>
    ToolCall,
    /// <summary>Raw JSON object in assistant content.</summary>
    JsonObject,
}

/// <summary>Reasoning/thinking level mirroring <c>ThinkingMode</c>.</summary>
[JsonConverter(typeof(ThinkingModeJsonConverter))]
public enum ThinkingMode
{
    /// <summary>Disable thinking tokens.</summary>
    Off,
    /// <summary>Use provider default.</summary>
    ProviderDefault,
    /// <summary>Enable thinking with default budget.</summary>
    On,
    /// <summary>Low reasoning effort.</summary>
    Low,
    /// <summary>Medium reasoning effort.</summary>
    Medium,
    /// <summary>High reasoning effort.</summary>
    High,
}

/// <summary>Provider wire parameter style for reasoning/thinking controls.</summary>
[JsonConverter(typeof(ThinkingStyleJsonConverter))]
public enum ThinkingStyle
{
    /// <summary>OpenAI-style <c>reasoning_effort</c>.</summary>
    ReasoningEffort,
    /// <summary>DashScope/Qwen-style <c>enable_thinking</c>.</summary>
    EnableThinking,
    /// <summary>Volcengine/Doubao-style <c>thinking.type</c>.</summary>
    ThinkingObject,
    /// <summary>Do not emit thinking parameters.</summary>
    None,
}

/// <summary>Speech recognition source mirroring <c>SpeechSource</c> in <c>Sources/BailianSpeech.swift</c>.</summary>
[JsonConverter(typeof(SpeechSourceJsonConverter))]
public enum SpeechSource
{
    /// <summary>DashScope Qwen Audio 3.1 realtime ASR.</summary>
    Qwen,
    /// <summary>DashScope Fun-ASR realtime.</summary>
    Fun,
    /// <summary>Local OS speech dictation.</summary>
    System,
    /// <summary>Ark streaming speech recognition 2.0.</summary>
    Ark,
    /// <summary>User-configured custom speech endpoint.</summary>
    Custom,
}

/// <summary>Protocol selection for custom speech endpoints mirroring <c>CustomSpeechProtocol</c>.</summary>
[JsonConverter(typeof(CustomSpeechProtocolJsonConverter))]
public enum CustomSpeechProtocol
{
    /// <summary>OpenAI-compatible HTTP <c>/v1/audio/transcriptions</c>.</summary>
    OpenAiAudio,
    /// <summary>WebRTC realtime signaling.</summary>
    WebRtcRealtime,
    /// <summary>WebSocket realtime streaming.</summary>
    RealtimeWs,
}

/// <summary>Logical speech route derived from preferences mirroring <c>SpeechRoute</c>.</summary>
public enum SpeechRoute
{
    /// <summary>Local system dictation.</summary>
    System,
    /// <summary>HTTP chunked transcription.</summary>
    Http,
    /// <summary>WebSocket realtime streaming.</summary>
    WebSocket,
    /// <summary>WebRTC realtime session.</summary>
    WebRtc,
}

/// <summary>
/// Capability metadata for a model provider preset mirroring <c>ProviderCapabilities</c>.
/// </summary>
public sealed record ProviderCapabilities
{
    /// <summary>Whether tool/function calling is supported.</summary>
    [JsonPropertyName("supportsToolCalls")]
    public bool SupportsToolCalls { get; init; } = true;

    /// <summary>Whether forced <c>tool_choice</c> is accepted.</summary>
    [JsonPropertyName("forcedToolChoiceSupported")]
    public bool ForcedToolChoiceSupported { get; init; } = true;

    /// <summary>Whether reasoning/thinking controls are supported.</summary>
    [JsonPropertyName("supportsThinking")]
    public bool SupportsThinking { get; init; } = true;

    /// <summary>Wire format used for thinking configuration.</summary>
    [JsonPropertyName("thinkingParameterStyle")]
    public ThinkingStyle ThinkingParameterStyle { get; init; } = ThinkingStyle.ReasoningEffort;

    /// <summary>Whether image/vision inputs are accepted.</summary>
    [JsonPropertyName("supportsVision")]
    public bool SupportsVision { get; init; } = true;

    /// <summary>Whether text action DSL output is supported.</summary>
    [JsonPropertyName("supportsTextActionDSL")]
    public bool SupportsTextActionDsl { get; init; } = true;

    /// <summary>Whether audio output is supported.</summary>
    [JsonPropertyName("audioOutputSupported")]
    public bool AudioOutputSupported { get; init; } = true;

    /// <summary>Optional fixed temperature override required by specific models.</summary>
    [JsonPropertyName("fixedTemperature")]
    public double? FixedTemperature { get; init; }

    /// <summary>Whether thinking can be explicitly disabled.</summary>
    [JsonPropertyName("supportsThinkingDisable")]
    public bool SupportsThinkingDisable { get; init; } = true;

    /// <summary>Coordinate system used by the model's visual grounding outputs.</summary>
    [JsonPropertyName("coordinateSpace")]
    public CoordinateSpace CoordinateSpace { get; init; } = CoordinateSpace.Norm1000;

    /// <summary>Infers thinking parameter style from provider metadata.</summary>
    public static ThinkingStyle InferThinkingStyle(string baseUrl, string model = "", string id = "")
    {
        string lowerId = (id ?? string.Empty).ToLowerInvariant();
        string lowerUrl = (baseUrl ?? string.Empty).ToLowerInvariant();
        string lowerModel = (model ?? string.Empty).ToLowerInvariant();
        if (lowerId.StartsWith("bailian", StringComparison.Ordinal)
            || lowerUrl.Contains("aliyuncs.com", StringComparison.Ordinal)
            || lowerModel.StartsWith("qwen", StringComparison.Ordinal)
            || lowerModel.StartsWith("qvq", StringComparison.Ordinal))
        {
            return ThinkingStyle.EnableThinking;
        }
        if (lowerId.StartsWith("volc", StringComparison.Ordinal)
            || lowerUrl.Contains("volces.com", StringComparison.Ordinal)
            || lowerModel.Contains("doubao", StringComparison.Ordinal))
        {
            return ThinkingStyle.ThinkingObject;
        }
        return ThinkingStyle.ReasoningEffort;
    }

    /// <summary>Builds inferred capability defaults without vendor keys or endpoints.</summary>
    public static ProviderCapabilities CreateDefaults(ApiProtocol protocol, string id = "", string baseUrl = "", string model = "")
    {
        _ = protocol;
        string lowerModel = TextRedaction.Trimmed(model).ToLowerInvariant();
        return new ProviderCapabilities
        {
            ThinkingParameterStyle = InferThinkingStyle(baseUrl, model, id),
            FixedTemperature = lowerModel.Contains("kimi-k3", StringComparison.Ordinal) ? 0.6 : null,
            SupportsThinkingDisable = !lowerModel.Contains("minimax-m4", StringComparison.Ordinal),
            CoordinateSpace = CoordinateSpace.Norm1000,
        };
    }
}

/// <summary>
/// Configurable LLM/vision/realtime provider preset mirroring <c>ProviderPreset</c>.
/// Contains zero hardcoded credentials or vendor endpoints out of the box.
/// </summary>
public sealed record ProviderPreset
{
    /// <summary>Stable preset identifier.</summary>
    [JsonPropertyName("id")]
    public string Id { get; init; } = Guid.NewGuid().ToString();

    /// <summary>Display name.</summary>
    [JsonPropertyName("name")]
    public string Name { get; init; } = string.Empty;

    /// <summary>Service base URL (credentials must never be embedded here).</summary>
    [JsonPropertyName("baseURL")]
    public string BaseUrl { get; init; } = string.Empty;

    /// <summary>Transport/API protocol.</summary>
    [JsonPropertyName("apiProtocol")]
    public ApiProtocol ApiProtocol { get; init; } = ApiProtocol.Chat;

    /// <summary>Primary model identifier.</summary>
    [JsonPropertyName("model")]
    public string Model { get; init; } = string.Empty;

    /// <summary>Optional fallback or grounding model identifier.</summary>
    [JsonPropertyName("fallbackModel")]
    public string FallbackModel { get; init; } = string.Empty;

    /// <summary>Whether to prefer structured tool calling.</summary>
    [JsonPropertyName("useToolCalls")]
    public bool UseToolCalls { get; init; }

    /// <summary>Thinking effort mode.</summary>
    [JsonPropertyName("thinking")]
    public ThinkingMode Thinking { get; init; } = ThinkingMode.Off;

    /// <summary>True for built-in presets.</summary>
    [JsonPropertyName("builtIn")]
    public bool BuiltIn { get; init; }

    /// <summary>Optional realtime WebSocket/WebRTC URL override (never containing query secrets).</summary>
    [JsonPropertyName("realtimeURLOverride")]
    public string? RealtimeUrlOverride { get; init; }

    /// <summary>Optional separate vision WebSocket URL when main channel is WebRTC SDP.</summary>
    [JsonPropertyName("visionWebSocketURL")]
    public string? VisionWebSocketUrl { get; init; }

    /// <summary>Optional grounding provider preset ID.</summary>
    [JsonPropertyName("groundingProviderID")]
    public string? GroundingProviderId { get; init; }

    /// <summary>Endpoint and model capability descriptor.</summary>
    [JsonPropertyName("capabilities")]
    public ProviderCapabilities Capabilities { get; init; } = new();

    /// <summary>Clean empty default provider list matching macOS v0.6.4.</summary>
    public static IReadOnlyList<ProviderPreset> CreateDefaults() =>
    [
        new ProviderPreset
        {
            Id = "manual-default",
            Name = "自定义模型接口",
            BaseUrl = string.Empty,
            ApiProtocol = ApiProtocol.Chat,
            Model = string.Empty,
            FallbackModel = string.Empty,
            UseToolCalls = true,
            Thinking = ThinkingMode.Off,
            BuiltIn = false,
            Capabilities = ProviderCapabilities.CreateDefaults(ApiProtocol.Chat, "manual-default"),
        },
    ];
}

/// <summary>
/// Saved inactive connection profile snapshot mirroring macOS <c>ModelProfile</c>.
/// Credentials never travel with profiles; they stay scoped in DPAPI vault storage.
/// </summary>
public sealed record ModelProfile
{
    /// <summary>Unique profile name (max 40 chars, never containing secrets).</summary>
    [JsonPropertyName("name")]
    public string Name { get; init; } = string.Empty;

    /// <summary>Provider presets saved in this profile.</summary>
    [JsonPropertyName("providers")]
    public IReadOnlyList<ProviderPreset> Providers { get; init; } = [];

    /// <summary>Active provider ID within <see cref="Providers"/>.</summary>
    [JsonPropertyName("activeProviderID")]
    public string ActiveProviderId { get; init; } = "manual-default";

    /// <summary>Speech recognition source.</summary>
    [JsonPropertyName("recognition")]
    public SpeechSource Recognition { get; init; } = SpeechSource.System;

    /// <summary>Optional legacy/imported speech endpoint.</summary>
    [JsonPropertyName("bailianSpeechEndpoint")]
    public string BailianSpeechEndpoint { get; init; } = string.Empty;

    /// <summary>Whether dedicated WebRTC speech channel is enabled.</summary>
    [JsonPropertyName("useWebRTCSpeechChannel")]
    public bool UseWebRtcSpeechChannel { get; init; }

    /// <summary>Per-profile consent for sharing screen frames over WebRTC.</summary>
    [JsonPropertyName("allowWebRTCScreen")]
    public bool? AllowWebRtcScreen { get; init; }

    /// <summary>Preferred realtime voice transport.</summary>
    [JsonPropertyName("realtimeVoiceTransport")]
    public RealtimeVoiceTransport RealtimeVoiceTransport { get; init; } = RealtimeVoiceTransport.Auto;

    /// <summary>Speech model ID.</summary>
    [JsonPropertyName("speechModel")]
    public string SpeechModel { get; init; } = string.Empty;

    /// <summary>Custom speech transport protocol.</summary>
    [JsonPropertyName("customSpeechProtocol")]
    public CustomSpeechProtocol CustomSpeechProtocol { get; init; } = CustomSpeechProtocol.OpenAiAudio;

    /// <summary>Custom speech endpoint base URL.</summary>
    [JsonPropertyName("customSpeechEndpoint")]
    public string CustomSpeechEndpoint { get; init; } = string.Empty;

    /// <summary>Custom speech model ID.</summary>
    [JsonPropertyName("customSpeechModel")]
    public string CustomSpeechModel { get; init; } = string.Empty;

    /// <summary>Optional custom speech realtime URL override.</summary>
    [JsonPropertyName("customSpeechRealtimeURL")]
    public string CustomSpeechRealtimeUrl { get; init; } = string.Empty;

    /// <summary>Optional transcription model ID.</summary>
    [JsonPropertyName("customTranscriptionModel")]
    public string CustomTranscriptionModel { get; init; } = string.Empty;

    /// <summary>Whether System 2 + System 1 dual-brain mode is enabled.</summary>
    [JsonPropertyName("dualBrainEnabled")]
    public bool DualBrainEnabled { get; init; }

    /// <summary>Optional director provider preset ID.</summary>
    [JsonPropertyName("directorProviderID")]
    public string? DirectorProviderId { get; init; }

    /// <summary>Director model ID.</summary>
    [JsonPropertyName("directorModel")]
    public string DirectorModel { get; init; } = string.Empty;

    /// <summary>Director thinking level.</summary>
    [JsonPropertyName("directorThinking")]
    public ThinkingMode DirectorThinking { get; init; } = ThinkingMode.High;

    /// <summary>Whether speech narration may overlap execution.</summary>
    [JsonPropertyName("speakWhileExecuting")]
    public bool SpeakWhileExecuting { get; init; } = true;

    /// <summary>Extracts a profile snapshot from <paramref name="prefs"/>.</summary>
    public static ModelProfile FromPreferences(Preferences prefs) => new()
    {
        Name = prefs.ProfileTitle,
        Providers = prefs.Providers,
        ActiveProviderId = prefs.ActiveProviderId,
        Recognition = prefs.Recognition,
        BailianSpeechEndpoint = prefs.BailianSpeechEndpoint,
        UseWebRtcSpeechChannel = prefs.UseWebRtcSpeechChannel,
        AllowWebRtcScreen = prefs.UsesWebRtcVoiceSession ? prefs.AllowWebRtcScreen : null,
        RealtimeVoiceTransport = prefs.RealtimeVoiceTransport,
        SpeechModel = prefs.SpeechModel,
        CustomSpeechProtocol = prefs.CustomSpeechProtocol,
        CustomSpeechEndpoint = prefs.CustomSpeechEndpoint,
        CustomSpeechModel = prefs.CustomSpeechModel,
        CustomSpeechRealtimeUrl = prefs.CustomSpeechRealtimeUrl,
        CustomTranscriptionModel = prefs.CustomTranscriptionModel,
        DualBrainEnabled = prefs.DualBrainEnabled,
        DirectorProviderId = prefs.DirectorProviderId,
        DirectorModel = prefs.DirectorModel,
        DirectorThinking = prefs.DirectorThinking,
        SpeakWhileExecuting = prefs.SpeakWhileExecuting,
    };

    /// <summary>Applies this profile snapshot onto <paramref name="prefs"/> while preserving global policy fields.</summary>
    public Preferences ApplyTo(Preferences prefs)
    {
        var updated = prefs with
        {
            ProfileName = Name,
            Providers = Providers,
            ActiveProviderId = ActiveProviderId,
            Recognition = Recognition,
            BailianSpeechEndpoint = BailianSpeechEndpoint,
            UseWebRtcSpeechChannel = UseWebRtcSpeechChannel,
            RealtimeVoiceTransport = RealtimeVoiceTransport,
            SpeechModel = SpeechModel,
            CustomSpeechProtocol = CustomSpeechProtocol,
            CustomSpeechEndpoint = CustomSpeechEndpoint,
            CustomSpeechModel = CustomSpeechModel,
            CustomSpeechRealtimeUrl = CustomSpeechRealtimeUrl,
            CustomTranscriptionModel = CustomTranscriptionModel,
            DualBrainEnabled = DualBrainEnabled,
            DirectorProviderId = DirectorProviderId,
            DirectorModel = DirectorModel,
            DirectorThinking = DirectorThinking,
            SpeakWhileExecuting = SpeakWhileExecuting,
        };
        return updated with { AllowWebRtcScreen = updated.UsesWebRtcVoiceSession ? AllowWebRtcScreen : null };
    }
}

/// <summary>
/// Persisted application preferences mirroring macOS <c>Preferences</c> in <c>Sources/Connection.swift</c>.
/// Contains zero bundled secrets or vendor endpoints.
/// </summary>
public sealed record Preferences
{
    /// <summary>Active profile title.</summary>
    [JsonPropertyName("profileName")]
    public string ProfileName { get; init; } = string.Empty;

    /// <summary>Inactive saved profiles.</summary>
    [JsonPropertyName("otherProfiles")]
    public IReadOnlyList<ModelProfile> OtherProfiles { get; init; } = [];

    /// <summary>Optional per-profile WebRTC screen sharing consent.</summary>
    [JsonPropertyName("allowWebRTCScreen")]
    public bool? AllowWebRtcScreen { get; init; }

    /// <summary>Configured provider presets.</summary>
    [JsonPropertyName("providers")]
    public IReadOnlyList<ProviderPreset> Providers { get; init; } = ProviderPreset.CreateDefaults();

    /// <summary>Identifier of the currently active provider preset.</summary>
    [JsonPropertyName("activeProviderID")]
    public string ActiveProviderId { get; init; } = "manual-default";

    /// <summary>Capture/compression pace preset.</summary>
    [JsonPropertyName("pace")]
    public Pace Pace { get; init; } = Pace.Balanced;

    /// <summary>Speech recognition source.</summary>
    [JsonPropertyName("recognition")]
    public SpeechSource Recognition { get; init; } = SpeechSource.System;

    /// <summary>Optional imported speech endpoint URL.</summary>
    [JsonPropertyName("bailianSpeechEndpoint")]
    public string BailianSpeechEndpoint { get; init; } = string.Empty;

    /// <summary>Use private synthetic pointer rendering instead of warping physical cursor where possible.</summary>
    [JsonPropertyName("privatePointer")]
    public bool PrivatePointer { get; init; } = true;

    /// <summary>Show overlay indicator while active.</summary>
    [JsonPropertyName("showIndicator")]
    public bool ShowIndicator { get; init; } = true;

    /// <summary>Enable strict safety confirmation policy.</summary>
    [JsonPropertyName("strict")]
    public bool Strict { get; init; }

    /// <summary>Read step narrations aloud.</summary>
    [JsonPropertyName("narrate")]
    public bool Narrate { get; init; }

    /// <summary>Persist run history locally in SQLite.</summary>
    [JsonPropertyName("keepHistory")]
    public bool KeepHistory { get; init; } = true;

    /// <summary>Maximum planner steps per task run.</summary>
    [JsonPropertyName("maxSteps")]
    public int MaxSteps { get; init; } = 14;

    /// <summary>Default post-action settle delay in milliseconds.</summary>
    [JsonPropertyName("settle")]
    public int SettleMs { get; init; } = 260;

    /// <summary>Automatically escalate to stronger planner on repeated stagnation.</summary>
    [JsonPropertyName("autoEscalate")]
    public bool AutoEscalate { get; init; } = true;

    /// <summary>Enable visual guidance mode (annotations without dispatching clicks).</summary>
    [JsonPropertyName("guideMode")]
    public bool GuideMode { get; init; }

    /// <summary>Require explicit confirmation for high-risk actions.</summary>
    [JsonPropertyName("highRiskConfirm")]
    public bool HighRiskConfirm { get; init; } = true;

    /// <summary>Allow speech output while executing desktop actions.</summary>
    [JsonPropertyName("speakWhileExecuting")]
    public bool SpeakWhileExecuting { get; init; } = true;

    /// <summary>Quiet period after clicks in milliseconds.</summary>
    [JsonPropertyName("clickQuietPeriodMs")]
    public int ClickQuietPeriodMs { get; init; } = 60;

    /// <summary>Quiet period after keyboard chords in milliseconds.</summary>
    [JsonPropertyName("keyboardQuietPeriodMs")]
    public int KeyboardQuietPeriodMs { get; init; } = 40;

    /// <summary>Quiet period after pointer motion in milliseconds.</summary>
    [JsonPropertyName("pointerQuietPeriodMs")]
    public int PointerQuietPeriodMs { get; init; } = 25;

    /// <summary>Per-event spacing for synthetic text injection in milliseconds.</summary>
    [JsonPropertyName("textEventMilliseconds")]
    public double TextEventMilliseconds { get; init; } = 0.25;

    /// <summary>Enable dedicated WebRTC voice session alongside primary planner.</summary>
    [JsonPropertyName("useWebRTCSpeechChannel")]
    public bool UseWebRtcSpeechChannel { get; init; }

    /// <summary>Preferred realtime voice transport mode.</summary>
    [JsonPropertyName("realtimeVoiceTransport")]
    public RealtimeVoiceTransport RealtimeVoiceTransport { get; init; } = RealtimeVoiceTransport.Auto;

    /// <summary>Optional WebRTC speech model ID.</summary>
    [JsonPropertyName("speechModel")]
    public string SpeechModel { get; init; } = string.Empty;

    /// <summary>Custom speech channel wire protocol.</summary>
    [JsonPropertyName("customSpeechProtocol")]
    public CustomSpeechProtocol CustomSpeechProtocol { get; init; } = CustomSpeechProtocol.OpenAiAudio;

    /// <summary>Custom speech service base URL.</summary>
    [JsonPropertyName("customSpeechEndpoint")]
    public string CustomSpeechEndpoint { get; init; } = string.Empty;

    /// <summary>Custom speech model ID.</summary>
    [JsonPropertyName("customSpeechModel")]
    public string CustomSpeechModel { get; init; } = string.Empty;

    /// <summary>Optional custom speech realtime URL override.</summary>
    [JsonPropertyName("customSpeechRealtimeURL")]
    public string CustomSpeechRealtimeUrl { get; init; } = string.Empty;

    /// <summary>Optional custom transcription model ID.</summary>
    [JsonPropertyName("customTranscriptionModel")]
    public string CustomTranscriptionModel { get; init; } = string.Empty;

    /// <summary>Enable dual-brain (Director + Fast Operator) coordination.</summary>
    [JsonPropertyName("dualBrainEnabled")]
    public bool DualBrainEnabled { get; init; }

    /// <summary>Optional director provider preset ID.</summary>
    [JsonPropertyName("directorProviderID")]
    public string? DirectorProviderId { get; init; }

    /// <summary>Director model ID.</summary>
    [JsonPropertyName("directorModel")]
    public string DirectorModel { get; init; } = string.Empty;

    /// <summary>Director thinking level.</summary>
    [JsonPropertyName("directorThinking")]
    public ThinkingMode DirectorThinking { get; init; } = ThinkingMode.High;

    /// <summary>Enable local SQLite long-term user preference memory.</summary>
    [JsonPropertyName("longTermMemoryEnabled")]
    public bool LongTermMemoryEnabled { get; init; } = true;

    /// <summary>Currently active provider preset (falling back safely if missing).</summary>
    [JsonIgnore]
    public ProviderPreset ActiveProvider =>
        Providers.FirstOrDefault(p => p.Id == ActiveProviderId)
        ?? (Providers.Count > 0 ? Providers[0] : ProviderPreset.CreateDefaults()[0]);

    /// <summary>Active provider base URL.</summary>
    [JsonIgnore]
    public string ActiveEndpoint => ActiveProvider.BaseUrl;

    /// <summary>Active provider model ID.</summary>
    [JsonIgnore]
    public string Model => ActiveProvider.Model;

    /// <summary>Active provider fallback/grounding model ID.</summary>
    [JsonIgnore]
    public string FallbackModel => ActiveProvider.FallbackModel;

    /// <summary>Active provider protocol.</summary>
    [JsonIgnore]
    public ApiProtocol ApiProtocol => ActiveProvider.ApiProtocol;

    /// <summary>Effective custom speech base URL, falling back to <see cref="ActiveEndpoint"/>.</summary>
    [JsonIgnore]
    public string EffectiveCustomSpeechEndpoint =>
        TextRedaction.Trimmed(CustomSpeechEndpoint).Length > 0 ? TextRedaction.Trimmed(CustomSpeechEndpoint) : ActiveEndpoint;

    /// <summary>True when custom WebRTC speech mode is selected.</summary>
    [JsonIgnore]
    public bool UsesCustomWebRtcSpeech =>
        Recognition == SpeechSource.Custom && CustomSpeechProtocol == CustomSpeechProtocol.WebRtcRealtime;

    /// <summary>True when any WebRTC voice session path is active.</summary>
    [JsonIgnore]
    public bool UsesWebRtcVoiceSession =>
        ApiProtocol == ApiProtocol.WebRtc || UseWebRtcSpeechChannel || UsesCustomWebRtcSpeech;

    /// <summary>Derived speech route mirroring <c>Preferences.speechRoute</c>.</summary>
    [JsonIgnore]
    public SpeechRoute SpeechRoute =>
        UsesWebRtcVoiceSession ? SpeechRoute.WebRtc
        : Recognition == SpeechSource.System ? SpeechRoute.System
        : Recognition == SpeechSource.Custom && CustomSpeechProtocol == CustomSpeechProtocol.OpenAiAudio ? SpeechRoute.Http
        : SpeechRoute.WebSocket;

    /// <summary>Effective profile title mirroring <c>Preferences.profileTitle</c>.</summary>
    [JsonIgnore]
    public string ProfileTitle
    {
        get
        {
            string trimmed = TextRedaction.Trimmed(ProfileName);
            if (trimmed.Length > 0) return trimmed;
            return UsesWebRtcVoiceSession ? "WebRTC 实时方案" : "ASR 视觉方案";
        }
    }

    /// <summary>Effective speech service URL override for WebRTC sessions.</summary>
    [JsonIgnore]
    public string? EffectiveWebRtcOverride => UsesCustomWebRtcSpeech
        ? (TextRedaction.Trimmed(CustomSpeechRealtimeUrl).Length > 0 ? TextRedaction.Trimmed(CustomSpeechRealtimeUrl) : null)
        : ActiveProvider.RealtimeUrlOverride;

    /// <summary>Effective grounding provider preset when distinct from the active preset.</summary>
    [JsonIgnore]
    public ProviderPreset? ActiveGroundingProvider
    {
        get
        {
            string gid = TextRedaction.Trimmed(ActiveProvider.GroundingProviderId);
            if (gid.Length == 0 || gid == ActiveProviderId) return null;
            return Providers.FirstOrDefault(p => p.Id == gid);
        }
    }

    /// <summary>Effective grounding model ID.</summary>
    [JsonIgnore]
    public string EffectiveGroundingModel
    {
        get
        {
            string explicitModel = TextRedaction.Trimmed(FallbackModel);
            return explicitModel.Length > 0 ? explicitModel : TextRedaction.Trimmed(ActiveGroundingProvider?.Model);
        }
    }

    /// <summary>Effective output mode (tool call vs JSON object).</summary>
    [JsonIgnore]
    public ActionOutputMode EffectiveOutputMode
    {
        get
        {
            if (ApiProtocol.IsRealtimeProtocol())
            {
                var gp = ActiveGroundingProvider;
                if (gp is not null && EffectiveGroundingModel.Length > 0)
                {
                    return (gp.UseToolCalls && gp.Capabilities.SupportsToolCalls) ? ActionOutputMode.ToolCall : ActionOutputMode.JsonObject;
                }
                return ActionOutputMode.ToolCall;
            }
            return (ActiveProvider.UseToolCalls && ActiveProvider.Capabilities.SupportsToolCalls)
                ? ActionOutputMode.ToolCall
                : ActionOutputMode.JsonObject;
        }
    }

    /// <summary>Returns a defensively clamped copy safe to persist or load from legacy files.</summary>
    public Preferences Validated() => this with
    {
        Providers = Providers is { Count: > 0 } ? Providers : ProviderPreset.CreateDefaults(),
        MaxSteps = Math.Clamp(MaxSteps, 1, 100),
        SettleMs = Math.Clamp(SettleMs, 0, 5000),
        ClickQuietPeriodMs = Math.Clamp(ClickQuietPeriodMs, 0, 2000),
        KeyboardQuietPeriodMs = Math.Clamp(KeyboardQuietPeriodMs, 0, 2000),
        PointerQuietPeriodMs = Math.Clamp(PointerQuietPeriodMs, 0, 1000),
        TextEventMilliseconds = double.IsFinite(TextEventMilliseconds) ? Math.Clamp(TextEventMilliseconds, 0.0, 50.0) : 0.25,
    };
}
