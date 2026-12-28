using System.Text.Json;
using System.Text.Json.Serialization;

namespace AirCue.Core.Domain;

/// <summary>
/// Deterministic, zero-reflection <see cref="JsonConverter{T}"/> mapping an enum
/// strictly to its exact wire-protocol strings (matching Rust <c>Core/src/lib.rs</c>
/// and macOS <c>Sources/*.swift</c> raw values byte-for-byte).
/// </summary>
/// <typeparam name="TEnum">Enum type to serialize and deserialize.</typeparam>
public abstract class ExactStringEnumConverter<TEnum> : JsonConverter<TEnum>
    where TEnum : struct, Enum
{
    private readonly IReadOnlyDictionary<TEnum, string> _toWire;
    private readonly IReadOnlyDictionary<string, TEnum> _fromWire;

    /// <summary>Initializes converter lookup tables from exact enum-to-wire pairs.</summary>
    protected ExactStringEnumConverter(params (TEnum Value, string Wire)[] mappings)
    {
        var toWire = new Dictionary<TEnum, string>(mappings.Length);
        var fromWire = new Dictionary<string, TEnum>(mappings.Length, StringComparer.Ordinal);
        foreach (var (value, wire) in mappings)
        {
            toWire[value] = wire;
            fromWire[wire] = value;
        }
        _toWire = toWire;
        _fromWire = fromWire;
    }

    /// <inheritdoc />
    public override TEnum Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
    {
        if (reader.TokenType != JsonTokenType.String)
        {
            throw new JsonException($"Expected string token for {typeof(TEnum).Name}, got {reader.TokenType}.");
        }

        string? raw = reader.GetString();
        if (raw is not null && _fromWire.TryGetValue(raw, out var value))
        {
            return value;
        }

        throw new JsonException($"Unknown {typeof(TEnum).Name} value '{raw}'.");
    }

    /// <inheritdoc />
    public override void Write(Utf8JsonWriter writer, TEnum value, JsonSerializerOptions options)
    {
        if (_toWire.TryGetValue(value, out string? wire))
        {
            writer.WriteStringValue(wire);
            return;
        }

        throw new JsonException($"Unsupported {typeof(TEnum).Name} value '{value}'.");
    }
}

/// <summary>Exact JSON converter for <see cref="ActionKind"/>.</summary>
public sealed class ActionKindJsonConverter : ExactStringEnumConverter<ActionKind>
{
    /// <summary>Initializes a new instance.</summary>
    public ActionKindJsonConverter() : base(
        (ActionKind.Click, "click"),
        (ActionKind.ClickElement, "click_element"),
        (ActionKind.Move, "move"),
        (ActionKind.Confirm, "confirm"),
        (ActionKind.Release, "release"),
        (ActionKind.MouseDown, "mouse_down"),
        (ActionKind.MouseUp, "mouse_up"),
        (ActionKind.Drag, "drag"),
        (ActionKind.Scroll, "scroll"),
        (ActionKind.Inspect, "inspect"),
        (ActionKind.Key, "key"),
        (ActionKind.Text, "text"),
        (ActionKind.Search, "search"),
        (ActionKind.Activate, "activate"),
        (ActionKind.Close, "close"),
        (ActionKind.Wait, "wait"),
        (ActionKind.Done, "done"),
        (ActionKind.Ask, "ask"),
        (ActionKind.Annotate, "annotate"),
        (ActionKind.ClearAnnotations, "clear_annotations"),
        (ActionKind.Shell, "shell"),
        (ActionKind.Stroke, "stroke"),
        (ActionKind.Follow, "follow"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="CloseTarget"/>.</summary>
public sealed class CloseTargetJsonConverter : ExactStringEnumConverter<CloseTarget>
{
    /// <summary>Initializes a new instance.</summary>
    public CloseTargetJsonConverter() : base(
        (CloseTarget.Tab, "tab"),
        (CloseTarget.Window, "window"),
        (CloseTarget.App, "app"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="RiskLevel"/>.</summary>
public sealed class RiskLevelJsonConverter : ExactStringEnumConverter<RiskLevel>
{
    /// <summary>Initializes a new instance.</summary>
    public RiskLevelJsonConverter() : base(
        (RiskLevel.Low, "low"),
        (RiskLevel.Medium, "medium"),
        (RiskLevel.High, "high"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="ReviewDecision"/>.</summary>
public sealed class ReviewDecisionJsonConverter : ExactStringEnumConverter<ReviewDecision>
{
    /// <summary>Initializes a new instance.</summary>
    public ReviewDecisionJsonConverter() : base(
        (ReviewDecision.Allow, "allow"),
        (ReviewDecision.Confirm, "confirm"),
        (ReviewDecision.Block, "block"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="ModelSearchScope"/>.</summary>
public sealed class ModelSearchScopeJsonConverter : ExactStringEnumConverter<ModelSearchScope>
{
    /// <summary>Initializes a new instance.</summary>
    public ModelSearchScopeJsonConverter() : base(
        (ModelSearchScope.Web, "web"),
        (ModelSearchScope.Navigate, "navigate"),
        (ModelSearchScope.Page, "page"),
        (ModelSearchScope.App, "app"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="CompletionClaim"/>.</summary>
public sealed class CompletionClaimJsonConverter : ExactStringEnumConverter<CompletionClaim>
{
    /// <summary>Initializes a new instance.</summary>
    public CompletionClaimJsonConverter() : base(
        (CompletionClaim.Verified, "verified"),
        (CompletionClaim.Progress, "progress"),
        (CompletionClaim.Replan, "replan"),
        (CompletionClaim.Unverified, "unverified"),
        (CompletionClaim.AmbientIgnored, "ambient_ignored"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="AnnotationShape"/>.</summary>
public sealed class AnnotationShapeJsonConverter : ExactStringEnumConverter<AnnotationShape>
{
    /// <summary>Initializes a new instance.</summary>
    public AnnotationShapeJsonConverter() : base(
        (AnnotationShape.Box, "box"),
        (AnnotationShape.Circle, "circle"),
        (AnnotationShape.Arrow, "arrow"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="CoordinateSpace"/>.</summary>
public sealed class CoordinateSpaceJsonConverter : ExactStringEnumConverter<CoordinateSpace>
{
    /// <summary>Initializes a new instance.</summary>
    public CoordinateSpaceJsonConverter() : base(
        (CoordinateSpace.Norm1000, "norm1000"),
        (CoordinateSpace.ImagePixels, "imagePixels"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="RealtimeVoiceTransport"/>.</summary>
public sealed class RealtimeVoiceTransportJsonConverter : ExactStringEnumConverter<RealtimeVoiceTransport>
{
    /// <summary>Initializes a new instance.</summary>
    public RealtimeVoiceTransportJsonConverter() : base(
        (RealtimeVoiceTransport.Auto, "auto"),
        (RealtimeVoiceTransport.WebRtc, "webrtc"),
        (RealtimeVoiceTransport.RealtimeWs, "realtimeWS"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="Pace"/>.</summary>
public sealed class PaceJsonConverter : ExactStringEnumConverter<Pace>
{
    /// <summary>Initializes a new instance.</summary>
    public PaceJsonConverter() : base(
        (Pace.Fast, "fast"),
        (Pace.Balanced, "balanced"),
        (Pace.Precise, "precise"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="ApiProtocol"/>.</summary>
public sealed class ApiProtocolJsonConverter : ExactStringEnumConverter<ApiProtocol>
{
    /// <summary>Initializes a new instance.</summary>
    public ApiProtocolJsonConverter() : base(
        (ApiProtocol.WebRtc, "webrtc_realtime"),
        (ApiProtocol.Realtime, "realtime_stream"),
        (ApiProtocol.Responses, "responses"),
        (ApiProtocol.Chat, "chat_completions"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="ThinkingMode"/>.</summary>
public sealed class ThinkingModeJsonConverter : ExactStringEnumConverter<ThinkingMode>
{
    /// <summary>Initializes a new instance.</summary>
    public ThinkingModeJsonConverter() : base(
        (ThinkingMode.Off, "off"),
        (ThinkingMode.ProviderDefault, "providerDefault"),
        (ThinkingMode.On, "on"),
        (ThinkingMode.Low, "low"),
        (ThinkingMode.Medium, "medium"),
        (ThinkingMode.High, "high"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="ThinkingStyle"/>.</summary>
public sealed class ThinkingStyleJsonConverter : ExactStringEnumConverter<ThinkingStyle>
{
    /// <summary>Initializes a new instance.</summary>
    public ThinkingStyleJsonConverter() : base(
        (ThinkingStyle.ReasoningEffort, "reasoningEffort"),
        (ThinkingStyle.EnableThinking, "enableThinking"),
        (ThinkingStyle.ThinkingObject, "thinkingObject"),
        (ThinkingStyle.None, "none"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="SpeechSource"/>.</summary>
public sealed class SpeechSourceJsonConverter : ExactStringEnumConverter<SpeechSource>
{
    /// <summary>Initializes a new instance.</summary>
    public SpeechSourceJsonConverter() : base(
        (SpeechSource.Qwen, "qwen-audio-3.1-asr-flash-streaming"),
        (SpeechSource.Fun, "fun-asr-realtime"),
        (SpeechSource.System, "system"),
        (SpeechSource.Ark, "ark"),
        (SpeechSource.Custom, "custom-speech"))
    {
    }
}

/// <summary>Exact JSON converter for <see cref="CustomSpeechProtocol"/>.</summary>
public sealed class CustomSpeechProtocolJsonConverter : ExactStringEnumConverter<CustomSpeechProtocol>
{
    /// <summary>Initializes a new instance.</summary>
    public CustomSpeechProtocolJsonConverter() : base(
        (CustomSpeechProtocol.OpenAiAudio, "openai_audio"),
        (CustomSpeechProtocol.WebRtcRealtime, "webrtc_realtime"),
        (CustomSpeechProtocol.RealtimeWs, "realtime_ws"))
    {
    }
}
