using System.Globalization;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using AirCue.Core.Domain;

namespace AirCue.Core.Protocols;

/// <summary>
/// Vision/realtime capability classification for discovered model IDs,
/// mirroring <c>DiscoveredModel.Capability</c> in <c>Sources/Connection.swift</c>.
/// </summary>
public enum ModelCapability
{
    /// <summary>Full-duplex realtime audio/video streaming model.</summary>
    Realtime = 0,

    /// <summary>Multimodal vision-capable HTTP model.</summary>
    Vision = 1,

    /// <summary>General reasoning/chat model (vision capability unconfirmed).</summary>
    General = 2,

    /// <summary>Known text-only, embedding, coder, or audio-only model.</summary>
    TextOnly = 3,
}

/// <summary>Display and predicate helpers for <see cref="ModelCapability"/>.</summary>
public static class ModelCapabilityExtensions
{
    /// <summary>True when the capability supports image/video inputs.</summary>
    public static bool SupportsVision(this ModelCapability capability) =>
        capability is ModelCapability.Realtime or ModelCapability.Vision;

    /// <summary>Localized badge mirroring macOS <c>DiscoveredModel.Capability.badge</c>.</summary>
    public static string GetBadge(this ModelCapability capability) => capability switch
    {
        ModelCapability.Realtime => "实时流",
        ModelCapability.Vision => "视觉",
        ModelCapability.General => "通用",
        ModelCapability.TextOnly => "纯文本",
        _ => "通用",
    };
}

/// <summary>Filter selection for model catalog search UIs mirroring <c>ModelCapabilityFilter</c>.</summary>
public enum ModelCapabilityFilter
{
    /// <summary>Show all models.</summary>
    All,
    /// <summary>Show realtime and vision models.</summary>
    VisionCapable,
    /// <summary>Show realtime models only.</summary>
    Realtime,
    /// <summary>Show HTTP vision models only.</summary>
    Vision,
    /// <summary>Show general models only.</summary>
    General,
    /// <summary>Show text-only models only.</summary>
    TextOnly,
}

/// <summary>Helper extensions for <see cref="ModelCapabilityFilter"/>.</summary>
public static class ModelCapabilityFilterExtensions
{
    /// <summary>Localized filter tab title.</summary>
    public static string GetTitle(this ModelCapabilityFilter filter) => filter switch
    {
        ModelCapabilityFilter.All => "全部",
        ModelCapabilityFilter.VisionCapable => "支持视觉",
        ModelCapabilityFilter.Realtime => "实时流",
        ModelCapabilityFilter.Vision => "视觉",
        ModelCapabilityFilter.General => "通用",
        ModelCapabilityFilter.TextOnly => "纯文本",
        _ => "全部",
    };

    /// <summary>Returns <c>true</c> if <paramref name="capability"/> matches <paramref name="filter"/>.</summary>
    public static bool Matches(this ModelCapabilityFilter filter, ModelCapability capability) => filter switch
    {
        ModelCapabilityFilter.All => true,
        ModelCapabilityFilter.VisionCapable => capability.SupportsVision(),
        ModelCapabilityFilter.Realtime => capability == ModelCapability.Realtime,
        ModelCapabilityFilter.Vision => capability == ModelCapability.Vision,
        ModelCapabilityFilter.General => capability == ModelCapability.General,
        ModelCapabilityFilter.TextOnly => capability == ModelCapability.TextOnly,
        _ => true,
    };
}

/// <summary>Thinking-parameter capability summary mirroring <c>DiscoveredModel.ThinkingSupportInfo</c>.</summary>
public sealed record ThinkingSupportInfo(
    bool Supported,
    string ParameterBadge,
    string Guidance);

/// <summary>
/// Discovered model entry and multimodal capability classifier mirroring <c>DiscoveredModel</c>.
/// </summary>
public sealed record DiscoveredModel(string Id, ModelCapability Capability)
{
    private static readonly string[] NonVisionPrefixes =
    [
        "text-embedding", "embedding", "embed", "bge", "rerank", "gte",
        "whisper", "tts", "cosyvoice", "paraformer", "sambert", "qwen-mt",
        "dall-e", "wanx", "flux", "codellama", "starcoder", "asr", "sauc",
        "realtime-asr", "imagen-", "veo-", "gpt-3.5", "o1-", "o3-", "o4-", "qwen-max",
        "qwen-audio", "livetranslate",
    ];

    private static readonly string[] VisionHints =
    [
        "vl", "omni", "qvq", "vision", "gpt-4o", "gpt-4.1", "gpt-5", "gpt-6",
        "gemini", "claude-3", "claude-4", "claude-sonnet-4", "claude-opus-4", "claude-haiku-4",
        "qwen3.5", "qwen3.8", "qwen4", "glm-4v", "glm-5", "doubao-seed",
        "kimi-k2.5", "step-1v", "internvl", "minicpm-v", "pixtral", "llava",
        "gemma-3", "llama-4", "gui-plus",
    ];

    /// <summary>True when this model handles speech ASR or realtime voice.</summary>
    public bool IsSpeechModel => IsSpeechAsr(Id) || Capability == ModelCapability.Realtime;

    /// <summary>True when this model can be selected as the main vision planner.</summary>
    public bool CanImportAsMainBrain => Capability is ModelCapability.Vision or ModelCapability.Realtime or ModelCapability.General;

    /// <summary>Localized import badge mirroring macOS <c>DiscoveredModel.importBadgeText</c>.</summary>
    public string ImportBadgeText
    {
        get
        {
            if (Capability == ModelCapability.Realtime) return "✓ 可导入 · 实时音视频流";
            if (IsSpeechAsr(Id)) return "✓ 可导入 · 语音识别ASR";
            return Capability switch
            {
                ModelCapability.Vision => "✓ 可导入 · 多模态视觉",
                ModelCapability.General => "可导入 · 通用推理",
                ModelCapability.TextOnly => "纯文本 · 不支持看图",
                _ => "可导入 · 通用推理",
            };
        }
    }

    /// <summary>True for realtime multimodal audio/video streaming models.</summary>
    public static bool IsRealtimeVision(string? rawId)
    {
        string m = TextRedaction.Trimmed(rawId).ToLowerInvariant();
        return (m.Contains("omni", StringComparison.Ordinal) && m.Contains("realtime", StringComparison.Ordinal))
            || m.StartsWith("gpt-4o-realtime", StringComparison.Ordinal)
            || m.StartsWith("gpt-realtime", StringComparison.Ordinal)
            || m.Contains("gemini-live", StringComparison.Ordinal);
    }

    /// <summary>True for streaming or batch speech-to-text models.</summary>
    public static bool IsSpeechAsr(string? rawId)
    {
        string m = TextRedaction.Trimmed(rawId).ToLowerInvariant();
        return m.Contains("asr", StringComparison.Ordinal)
            || m.Contains("whisper", StringComparison.Ordinal)
            || m.Contains("transcribe", StringComparison.Ordinal)
            || m.Contains("sensevoice", StringComparison.Ordinal)
            || m.Contains("paraformer", StringComparison.Ordinal)
            || m.Contains("qwen-audio", StringComparison.Ordinal)
            || m.Contains("sauc", StringComparison.Ordinal);
    }

    /// <summary>Classifies a model ID into its multimodal capability bucket.</summary>
    public static ModelCapability Classify(string? rawId)
    {
        string m = TextRedaction.Trimmed(rawId).ToLowerInvariant();
        if (m.Length == 0)
        {
            return ModelCapability.General;
        }
        if (m.Contains("-translation", StringComparison.Ordinal)
            || m.Contains("livetranslate", StringComparison.Ordinal)
            || m.Contains("-asr", StringComparison.Ordinal)
            || m.Contains("-tts", StringComparison.Ordinal)
            || m.Contains("-s2s", StringComparison.Ordinal)
            || NonVisionPrefixes.Any(p => HasBoundaryPrefix(m, p)))
        {
            return ModelCapability.TextOnly;
        }
        if (IsQwenCoderOrDense(m))
        {
            return ModelCapability.TextOnly;
        }
        if (HasBoundaryPrefix(m, "deepseek")
            && !m.Contains("vl", StringComparison.Ordinal)
            && !m.Contains("janus", StringComparison.Ordinal)
            && !IsDeepSeekV4OrNewer(m))
        {
            return ModelCapability.TextOnly;
        }
        if (HasBoundaryPrefix(m, "kimi-k2")
            && !m.Contains("kimi-k2.5", StringComparison.Ordinal)
            && !m.Contains("vl", StringComparison.Ordinal))
        {
            return ModelCapability.TextOnly;
        }
        if (IsRealtimeVision(m))
        {
            return ModelCapability.Realtime;
        }
        if (IsDeepSeekV4OrNewer(m)
            || VisionHints.Any(h => m.Contains(h, StringComparison.Ordinal))
            || HasGlm4DotV(m))
        {
            return ModelCapability.Vision;
        }
        return ModelCapability.General;
    }

    /// <summary>Resolves thinking-parameter support details for a provider preset.</summary>
    public static ThinkingSupportInfo GetThinkingSupport(
        ProviderPreset preset,
        ProviderPreset? groundingPreset = null,
        string groundingModel = "")
    {
        ArgumentNullException.ThrowIfNull(preset);
        if (preset.ApiProtocol.IsRealtimeProtocol())
        {
            string cleanGrounding = TextRedaction.Trimmed(groundingModel);
            if (cleanGrounding.Length > 0 && !IsRealtimeVision(cleanGrounding))
            {
                ProviderPreset targetPreset = groundingPreset ?? preset;
                ThinkingStyle inferredStyle = ProviderCapabilities.InferThinkingStyle(
                    targetPreset.BaseUrl, cleanGrounding, targetPreset.Id);
                return new ThinkingSupportInfo(
                    Supported: targetPreset.Capabilities.SupportsThinking && targetPreset.Capabilities.ThinkingParameterStyle != ThinkingStyle.None,
                    ParameterBadge: $"定位模型支持思考 · {GetThinkingStyleLabel(inferredStyle)}",
                    Guidance: $"实时主模型负责零延迟听音，思考等级将作用于定位模型（{cleanGrounding}）。");
            }
            return new ThinkingSupportInfo(
                Supported: false,
                ParameterBadge: "实时流直出 · 无独立思考开关",
                Guidance: "纯实时音视频模型为低延迟直出，不支持推理思考等级；如需深度思考可填写非实时「定位模型」或切换 Chat/Responses。");
        }

        string m = TextRedaction.Trimmed(preset.Model).ToLowerInvariant();
        if (IsSpeechAsr(m) || m.StartsWith("gpt-3.5", StringComparison.Ordinal) || m.Contains("embedding", StringComparison.Ordinal))
        {
            return new ThinkingSupportInfo(
                Supported: false,
                ParameterBadge: "该模型不支持思考等级",
                Guidance: "当前填写的模型不支持深度思考参数。");
        }

        if (!preset.Capabilities.SupportsThinking || preset.Capabilities.ThinkingParameterStyle == ThinkingStyle.None)
        {
            return new ThinkingSupportInfo(
                Supported: false,
                ParameterBadge: "思考参数已禁用",
                Guidance: "当前接口已设为不附带思考字段，兼容不支持思考参数的第三方中转。");
        }

        ThinkingStyle style = preset.Capabilities.ThinkingParameterStyle;
        string fieldDesc = style switch
        {
            ThinkingStyle.EnableThinking => "enable_thinking + reasoning_effort",
            ThinkingStyle.ThinkingObject => "thinking.type",
            ThinkingStyle.ReasoningEffort => "reasoning_effort / reasoning.effort",
            _ => "无",
        };
        return new ThinkingSupportInfo(
            Supported: true,
            ParameterBadge: $"可设置思考等级 · {GetThinkingStyleLabel(style)}",
            Guidance: $"请求将自动携带 {fieldDesc} 参数（调高有助于深层选集与视觉自我纠偏，关闭则响应最快）。");
    }

    private static string GetThinkingStyleLabel(ThinkingStyle style) => style switch
    {
        ThinkingStyle.ReasoningEffort => "reasoning_effort",
        ThinkingStyle.EnableThinking => "enable_thinking",
        ThinkingStyle.ThinkingObject => "thinking.type",
        ThinkingStyle.None => "不传思考字段",
        _ => "reasoning_effort",
    };

    private static bool HasBoundaryPrefix(string s, string prefix)
    {
        for (int idx = 0; idx < s.Length; idx++)
        {
            bool atBoundary = idx == 0 || s[idx - 1] is '-' or '_' or '/';
            if (atBoundary && s.AsSpan(idx).StartsWith(prefix, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    private static bool IsQwenCoderOrDense(string m)
    {
        for (int idx = 0; idx < m.Length; idx++)
        {
            bool atBoundary = idx == 0 || m[idx - 1] is '-' or '_' or '/';
            if (!atBoundary)
            {
                continue;
            }
            ReadOnlySpan<char> tail = m.AsSpan(idx);
            if (tail.StartsWith("qwen", StringComparison.Ordinal))
            {
                int pos = 4;
                while (pos < tail.Length && (char.IsAsciiDigit(tail[pos]) || tail[pos] == '.'))
                {
                    pos++;
                }
                if (tail[pos..].StartsWith("-coder", StringComparison.Ordinal))
                {
                    return true;
                }
            }
            if (tail.StartsWith("qwen3-", StringComparison.Ordinal))
            {
                int pos = 6;
                while (pos < tail.Length && char.IsAsciiDigit(tail[pos]))
                {
                    pos++;
                }
                if (pos > 6 && pos < tail.Length && tail[pos] == 'b' && !m.Contains("vl", StringComparison.Ordinal))
                {
                    return true;
                }
            }
        }
        return false;
    }

    private static bool HasGlm4DotV(string m)
    {
        int idx = m.IndexOf("glm-4.", StringComparison.Ordinal);
        if (idx < 0)
        {
            return false;
        }
        int pos = idx + 6;
        while (pos < m.Length && char.IsAsciiDigit(m[pos]))
        {
            pos++;
        }
        return pos < m.Length && m[pos] == 'v';
    }

    private static bool IsDeepSeekV4OrNewer(string m)
    {
        const string prefix = "deepseek-v";
        for (int idx = 0; idx < m.Length; idx++)
        {
            bool atBoundary = idx == 0 || m[idx - 1] is '-' or '_' or '/';
            if (!atBoundary || !m.AsSpan(idx).StartsWith(prefix, StringComparison.Ordinal))
            {
                continue;
            }
            int pos = idx + prefix.Length;
            int start = pos;
            while (pos < m.Length && char.IsAsciiDigit(m[pos]))
            {
                pos++;
            }
            if (pos > start && int.TryParse(m.AsSpan(start, pos - start), NumberStyles.None, CultureInfo.InvariantCulture, out int major) && major >= 4)
            {
                return true;
            }
        }
        return false;
    }
}

/// <summary>
/// Exception thrown by <see cref="ModelCatalogClient"/> when <c>GET /models</c> rejects authentication.
/// </summary>
public sealed class CatalogAuthException : Exception
{
    /// <summary>HTTP status code (401 or 403).</summary>
    public int StatusCode { get; }

    /// <summary>True when the endpoint is a Volcengine Plan endpoint lacking <c>/models</c> auth.</summary>
    public bool IsVolcesPlan { get; }

    /// <summary>Initializes a new <see cref="CatalogAuthException"/>.</summary>
    public CatalogAuthException(int statusCode, bool isVolcesPlan)
        : base(isVolcesPlan
            ? $"该 Volces Plan 接口不支持 /models 列表鉴权（{statusCode}），可直接选择常用模型或手动填写模型 ID。"
            : $"鉴权失败（{statusCode}），请检查 API 密钥。")
    {
        StatusCode = statusCode;
        IsVolcesPlan = isVolcesPlan;
    }
}

/// <summary>
/// OpenAI-compatible <c>GET /models</c> discovery client with multimodal capability classification.
/// </summary>
public static class ModelCatalogClient
{
    /// <summary>Fallback quick-pick models for Volcengine Plan endpoints where <c>/models</c> is restricted.</summary>
    public static IReadOnlyList<DiscoveredModel> VolcesPlanQuickPickModels { get; } =
    [
        new("doubao-seed-2.1-lite", DiscoveredModel.Classify("doubao-seed-2.1-lite")),
        new("doubao-seed-2.0-pro", DiscoveredModel.Classify("doubao-seed-2.0-pro")),
        new("doubao-seed-2.0-lite", DiscoveredModel.Classify("doubao-seed-2.0-lite")),
        new("kimi-k2.5", DiscoveredModel.Classify("kimi-k2.5")),
        new("glm-4.7", DiscoveredModel.Classify("glm-4.7")),
    ];

    /// <summary>
    /// Fetches and classifies models from <c>GET &lt;apiBase&gt;/models</c> using a redirect-free client.
    /// </summary>
    public static async Task<IReadOnlyList<DiscoveredModel>> FetchAsync(
        string baseUrl,
        string apiKey,
        HttpClient? httpClient = null,
        CancellationToken ct = default)
    {
        Uri uri = EndpointValidator.BuildModelsUri(baseUrl);
        bool ownsClient = httpClient is null;
        HttpClient client = httpClient ?? EndpointValidator.CreateRedirectFreeClient(TimeSpan.FromSeconds(20));
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, uri);
            req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            string cleanKey = TextRedaction.Trimmed(apiKey);
            if (cleanKey.Length > 0)
            {
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", cleanKey);
            }

            using HttpResponseMessage response = await client.SendAsync(req, HttpCompletionOption.ResponseContentRead, ct).ConfigureAwait(false);
            int status = (int)response.StatusCode;
            if (status is 401 or 403)
            {
                throw new CatalogAuthException(status, EndpointValidator.IsVolcesPlanUrl(baseUrl));
            }
            if (status == 404)
            {
                throw new DiveError("该接口未提供 /models 列表（404），请手动填写模型名。");
            }
            if (status is < 200 or >= 300)
            {
                throw new DiveError($"获取模型列表失败（HTTP {status}）。");
            }

            byte[] data = await response.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
            if (data.Length > StrictJson.DefaultMaxCatalogBytes)
            {
                throw new DiveError("模型列表响应过大。");
            }
            return ParseModels(data);
        }
        finally
        {
            if (ownsClient)
            {
                client.Dispose();
            }
        }
    }

    /// <summary>Parses a <c>/models</c> JSON response into capability-sorted <see cref="DiscoveredModel"/> items.</summary>
    public static IReadOnlyList<DiscoveredModel> ParseModels(ReadOnlySpan<byte> utf8Json)
    {
        using JsonDocument doc = StrictJson.ParseDocument(utf8Json, StrictJson.DefaultMaxCatalogBytes, maxDepth: 16);
        var rawIds = new List<string>();
        JsonElement root = doc.RootElement;

        if (root.ValueKind == JsonValueKind.Array)
        {
            ExtractIds(root, rawIds);
        }
        else if (root.ValueKind == JsonValueKind.Object)
        {
            if (root.TryGetProperty("data", out JsonElement dataEl) && dataEl.ValueKind == JsonValueKind.Array)
            {
                ExtractIds(dataEl, rawIds);
            }
            if (rawIds.Count == 0 && root.TryGetProperty("models", out JsonElement modelsEl) && modelsEl.ValueKind == JsonValueKind.Array)
            {
                ExtractIds(modelsEl, rawIds);
            }
        }
        else
        {
            throw new DiveError("模型列表格式无法识别。");
        }

        var seen = new HashSet<string>(StringComparer.Ordinal);
        var models = new List<DiscoveredModel>(rawIds.Count);
        foreach (string raw in rawIds)
        {
            string id = TextRedaction.Trimmed(raw);
            if (id.Length == 0 || id.Length > 180 || HasControlChars(id) || !seen.Add(id))
            {
                continue;
            }
            models.Add(new DiscoveredModel(id, DiscoveredModel.Classify(id)));
        }

        models.Sort(static (a, b) =>
        {
            int capCmp = a.Capability.CompareTo(b.Capability);
            return capCmp != 0 ? capCmp : StringComparer.OrdinalIgnoreCase.Compare(a.Id, b.Id);
        });
        return models;
    }

    /// <summary>Filters a model catalog by space/comma-separated query tokens and capability filter.</summary>
    public static IReadOnlyList<DiscoveredModel> Filter(
        string? query,
        ModelCapabilityFilter filter,
        IReadOnlyList<DiscoveredModel> catalog)
    {
        ArgumentNullException.ThrowIfNull(catalog);
        string[] tokens = TextRedaction.Trimmed(query)
            .ToLowerInvariant()
            .Split([' ', '\t', ','], StringSplitOptions.RemoveEmptyEntries);

        var result = new List<DiscoveredModel>();
        foreach (DiscoveredModel model in catalog)
        {
            if (!filter.Matches(model.Capability))
            {
                continue;
            }
            if (tokens.Length == 0)
            {
                result.Add(model);
                continue;
            }
            string lowerId = model.Id.ToLowerInvariant();
            string lowerBadge = model.Capability.GetBadge().ToLowerInvariant();
            if (tokens.All(tok => lowerId.Contains(tok, StringComparison.Ordinal) || lowerBadge.Contains(tok, StringComparison.Ordinal)))
            {
                result.Add(model);
            }
        }
        return result;
    }

    private static void ExtractIds(JsonElement array, List<string> target)
    {
        foreach (JsonElement item in array.EnumerateArray())
        {
            if (item.ValueKind == JsonValueKind.String)
            {
                string? s = item.GetString();
                if (s is not null) target.Add(s);
            }
            else if (item.ValueKind == JsonValueKind.Object)
            {
                if (item.TryGetProperty("id", out JsonElement idEl) && idEl.ValueKind == JsonValueKind.String)
                {
                    target.Add(idEl.GetString()!);
                }
                else if (item.TryGetProperty("name", out JsonElement nameEl) && nameEl.ValueKind == JsonValueKind.String)
                {
                    target.Add(nameEl.GetString()!);
                }
            }
        }
    }

    private static bool HasControlChars(string value)
    {
        foreach (Rune r in value.EnumerateRunes())
        {
            if (r.Value < 0x20 || r.Value == 0x7F)
            {
                return true;
            }
        }
        return false;
    }
}

/// <summary>
/// Manual override options for coordinate space selection in advanced settings.
/// </summary>
public enum CoordinateSpaceOverride
{
    /// <summary>Use the automatic v0.6.3 2-stage A/B probe cache.</summary>
    Auto,
    /// <summary>Force normalized <c>0..1000</c> coordinates.</summary>
    Norm1000,
    /// <summary>Force raw image pixel coordinates (<c>W×H</c>).</summary>
    ImagePixels,
}

/// <summary>
/// Cached outcome of the v0.6.3 2-stage adaptive parallel A/B coordinate-space probe.
/// Cache key format is <c>"&lt;normalizedAPIBase&gt;|&lt;protocol&gt;|&lt;lowercasedModel&gt;"</c> with a 30-day TTL.
/// </summary>
public sealed record CoordinateSpaceCacheEntry
{
    /// <summary>Default cache entry TTL (30 days).</summary>
    public static readonly TimeSpan DefaultTtl = TimeSpan.FromDays(30);

    /// <summary>Resolved coordinate space.</summary>
    [JsonPropertyName("coordinateSpace")]
    public required CoordinateSpace CoordinateSpace { get; init; }

    /// <summary>UTC timestamp when the probe completed.</summary>
    [JsonPropertyName("measuredAt")]
    public required DateTimeOffset MeasuredAt { get; init; }

    /// <summary>Stage 1 Euclidean pixel error for <c>norm1000</c> on Target 1.</summary>
    [JsonPropertyName("stage1NormErrorPx")]
    public required double Stage1NormErrorPx { get; init; }

    /// <summary>Stage 1 Euclidean pixel error for <c>imagePixels</c> on Target 1.</summary>
    [JsonPropertyName("stage1PixelErrorPx")]
    public required double Stage1PixelErrorPx { get; init; }

    /// <summary>Optional Stage 2 Euclidean pixel error for <c>norm1000</c> on Target 2.</summary>
    [JsonPropertyName("stage2NormErrorPx")]
    public double? Stage2NormErrorPx { get; init; }

    /// <summary>Optional Stage 2 Euclidean pixel error for <c>imagePixels</c> on Target 2.</summary>
    [JsonPropertyName("stage2PixelErrorPx")]
    public double? Stage2PixelErrorPx { get; init; }

    /// <summary>Mean Euclidean pixel error for <c>norm1000</c> across executed stages.</summary>
    [JsonPropertyName("meanNormErrorPx")]
    public required double MeanNormErrorPx { get; init; }

    /// <summary>Mean Euclidean pixel error for <c>imagePixels</c> across executed stages.</summary>
    [JsonPropertyName("meanPixelErrorPx")]
    public required double MeanPixelErrorPx { get; init; }

    /// <summary>Number of stages executed (1 or 2).</summary>
    [JsonPropertyName("stagesRun")]
    public required int StagesRun { get; init; }

    /// <summary>Probe algorithm version tag for safe future cache invalidation.</summary>
    [JsonPropertyName("probeVersion")]
    public int ProbeVersion { get; init; } = 1;

    /// <summary>Machine-readable decision reason.</summary>
    [JsonPropertyName("decisionReason")]
    public string DecisionReason { get; init; } = string.Empty;

    /// <summary>
    /// Builds the cross-platform 30-day cache key in exact format
    /// <c>"&lt;normalizedAPIBase&gt;|&lt;protocol&gt;|&lt;lowercasedModel&gt;"</c>,
    /// stripping trailing <c>/v1</c> and lowercasing the path to match
    /// <see cref="AirCue.Core.Storage.PreferenceStore.NormalizeApiBase"/>.
    /// </summary>
    public static string BuildCacheKey(string apiBase, ApiProtocol protocol, string model)
    {
        string normalizedBase = AirCue.Core.Storage.PreferenceStore.NormalizeApiBase(apiBase);
        string protoWire = protocol switch
        {
            ApiProtocol.WebRtc => "webrtc_realtime",
            ApiProtocol.Realtime => "realtime_stream",
            ApiProtocol.Responses => "responses",
            ApiProtocol.Chat => "chat_completions",
            _ => "chat_completions",
        };
        string lowerModel = TextRedaction.Trimmed(model).ToLowerInvariant();
        return $"{normalizedBase}|{protoWire}|{lowerModel}";
    }

    /// <summary>Returns <c>true</c> if this entry has expired or has a future timestamp relative to <paramref name="now"/>.</summary>
    public bool IsExpired(DateTimeOffset now, TimeSpan? ttl = null) =>
        now < MeasuredAt || (now - MeasuredAt) >= (ttl ?? DefaultTtl);
}

/// <summary>
/// Thread-safe 30-day TTL store for <see cref="CoordinateSpaceCacheEntry"/> records,
/// keyed by <c>"&lt;normalizedAPIBase&gt;|&lt;protocol&gt;|&lt;lowercasedModel&gt;"</c>.
/// </summary>
public sealed class CoordinateSpaceCache
{
    private readonly object _lock = new();
    private readonly Dictionary<string, CoordinateSpaceCacheEntry> _entries = new(StringComparer.Ordinal);
    private readonly TimeSpan _ttl;

    /// <summary>Initializes an empty coordinate-space cache.</summary>
    public CoordinateSpaceCache(TimeSpan? ttl = null)
    {
        _ttl = ttl ?? CoordinateSpaceCacheEntry.DefaultTtl;
    }

    /// <summary>Current number of stored entries (including possibly expired ones before pruning).</summary>
    public int Count
    {
        get
        {
            lock (_lock)
            {
                return _entries.Count;
            }
        }
    }

    /// <summary>Attempts to read a non-expired cached entry for <paramref name="cacheKey"/>.</summary>
    public bool TryGetValid(string cacheKey, DateTimeOffset now, out CoordinateSpaceCacheEntry? entry)
    {
        lock (_lock)
        {
            if (_entries.TryGetValue(cacheKey, out CoordinateSpaceCacheEntry? found))
            {
                if (!found.IsExpired(now, _ttl))
                {
                    entry = found;
                    return true;
                }
                _entries.Remove(cacheKey);
            }
            entry = null;
            return false;
        }
    }

    /// <summary>Stores or updates an entry under <paramref name="cacheKey"/>.</summary>
    public void Set(string cacheKey, CoordinateSpaceCacheEntry entry)
    {
        ArgumentException.ThrowIfNullOrEmpty(cacheKey);
        ArgumentNullException.ThrowIfNull(entry);
        lock (_lock)
        {
            _entries[cacheKey] = entry;
        }
    }

    /// <summary>Removes a cached entry (e.g. when the user clicks Re-calibrate).</summary>
    public bool Remove(string cacheKey)
    {
        lock (_lock)
        {
            return _entries.Remove(cacheKey);
        }
    }

    /// <summary>Removes all expired entries and returns the count evicted.</summary>
    public int PruneExpired(DateTimeOffset now)
    {
        lock (_lock)
        {
            var expired = new List<string>();
            foreach (var kv in _entries)
            {
                if (kv.Value.IsExpired(now, _ttl))
                {
                    expired.Add(kv.Key);
                }
            }
            foreach (string k in expired)
            {
                _entries.Remove(k);
            }
            return expired.Count;
        }
    }

    /// <summary>Returns an immutable snapshot copy of all entries.</summary>
    public IReadOnlyDictionary<string, CoordinateSpaceCacheEntry> Snapshot()
    {
        lock (_lock)
        {
            return new Dictionary<string, CoordinateSpaceCacheEntry>(_entries, StringComparer.Ordinal);
        }
    }

    /// <summary>Serializes all entries canonically for persistence in <c>preferences.json</c>.</summary>
    public string ToJson()
    {
        lock (_lock)
        {
            return StrictJson.SerializeCanonical(_entries);
        }
    }

    /// <summary>Loads valid entries strictly from JSON, ignoring malformed or expired rows safely.</summary>
    public void LoadFromJson(string? json, DateTimeOffset now)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            return;
        }

        Dictionary<string, CoordinateSpaceCacheEntry>? loaded;
        try
        {
            loaded = StrictJson.Deserialize<Dictionary<string, CoordinateSpaceCacheEntry>>(json, maxBytes: 512_000, maxDepth: 12);
        }
        catch (JsonException)
        {
            return;
        }
        if (loaded is null)
        {
            return;
        }
        lock (_lock)
        {
            _entries.Clear();
            foreach (var kv in loaded)
            {
                if (kv.Value is not null && !kv.Value.IsExpired(now, _ttl))
                {
                    _entries[kv.Key] = kv.Value;
                }
            }
        }
    }
}

/// <summary>
/// Profile management, preset routing, and strict setup validation helpers mirroring
/// <c>Sources/ModelProfiles.swift</c> and <c>Preferences</c> helpers in <c>Sources/Connection.swift</c>.
/// </summary>
public static class ModelProfileExtensions
{
    /// <summary>Switches to a saved inactive profile by name and validates the resulting setup.</summary>
    public static Preferences SwitchingProfile(this Preferences current, string name)
    {
        ArgumentNullException.ThrowIfNull(current);
        var others = current.OtherProfiles.ToList();
        int idx = others.FindIndex(p => string.Equals(p.Name, name, StringComparison.Ordinal));
        if (idx < 0)
        {
            throw new DiveError("找不到这个方案。");
        }

        ModelProfile target = others[idx];
        others.RemoveAt(idx);
        if (HasModelSettings(current))
        {
            others.Add(ModelProfile.FromPreferences(current));
        }
        Preferences switched = target.ApplyTo(current with { OtherProfiles = others });
        return switched.ValidatedModelSetup();
    }

    /// <summary>Creates a new blank or copied profile snapshot while stripping screen-share consent on copies.</summary>
    public static Preferences NewProfile(this Preferences current, bool copy)
    {
        ArgumentNullException.ThrowIfNull(current);
        var others = current.OtherProfiles.ToList();
        if (HasModelSettings(current))
        {
            others.Add(ModelProfile.FromPreferences(current));
        }

        Preferences next;
        if (copy)
        {
            next = current with
            {
                OtherProfiles = others,
                AllowWebRtcScreen = current.UsesWebRtcVoiceSession ? false : null,
            };
        }
        else
        {
            next = ModelProfile.FromPreferences(new Preferences()).ApplyTo(current with { OtherProfiles = others }) with
            {
                RealtimeVoiceTransport = RealtimeVoiceTransport.Auto,
            };
        }

        string baseName = copy
            ? TextRedaction.TruncateCharacters(current.ProfileTitle, 32) + " 副本"
            : "新方案";
        string name = baseName;
        int i = 1;
        while (others.Any(p => string.Equals(p.Name, name, StringComparison.Ordinal)))
        {
            i++;
            name = $"{baseName} {i}";
        }
        return next with { ProfileName = name };
    }

    /// <summary>True when any model/provider/speech endpoint has been configured.</summary>
    public static bool HasModelSettings(this Preferences p)
    {
        ArgumentNullException.ThrowIfNull(p);
        return TextRedaction.Trimmed(p.Model).Length > 0
            || TextRedaction.Trimmed(p.ActiveEndpoint).Length > 0
            || TextRedaction.Trimmed(p.CustomSpeechModel).Length > 0
            || TextRedaction.Trimmed(p.CustomSpeechEndpoint).Length > 0
            || p.Providers.Count > 1;
    }

    /// <summary>
    /// Returns <c>true</c> for OpenAI-compatible providers that prefer <c>/chat/completions</c> over <c>/responses</c>.
    /// </summary>
    public static bool PrefersChatCompletions(string? baseUrl)
    {
        if (string.IsNullOrWhiteSpace(baseUrl))
        {
            return true;
        }
        string lower = baseUrl.ToLowerInvariant();
        return lower.Contains("aliyuncs.com", StringComparison.Ordinal)
            || lower.Contains("volces.com", StringComparison.Ordinal)
            || lower.Contains("openrouter.ai", StringComparison.Ordinal)
            || lower.Contains("compatible-mode", StringComparison.Ordinal)
            || EndpointValidator.IsLocal(baseUrl);
    }

    /// <summary>
    /// Returns a <see cref="ProviderPreset"/> with inferred capability defaults updated for its endpoint and model.
    /// </summary>
    public static ProviderPreset WithInferredCapabilities(this ProviderPreset preset)
    {
        ArgumentNullException.ThrowIfNull(preset);
        string lowerModel = TextRedaction.Trimmed(preset.Model).ToLowerInvariant();
        ProviderCapabilities updatedCaps = preset.Capabilities with
        {
            ThinkingParameterStyle = ProviderCapabilities.InferThinkingStyle(preset.BaseUrl, preset.Model, preset.Id),
            FixedTemperature = lowerModel.Contains("kimi-k3", StringComparison.Ordinal) ? 0.6 : null,
            SupportsThinkingDisable = !lowerModel.Contains("minimax-m4", StringComparison.Ordinal),
        };
        return preset with { Capabilities = updatedCaps };
    }

    /// <summary>
    /// Strictly validates a user-applied model setup (rejecting query secrets, invalid URLs,
    /// leaked secrets in profile/model names, and incomplete required fields).
    /// </summary>
    public static Preferences ValidatedModelSetup(this Preferences raw)
    {
        ArgumentNullException.ThrowIfNull(raw);
        Preferences clamped = raw.Validated();
        var validatedProviders = new List<ProviderPreset>(clamped.Providers.Count);

        foreach (ProviderPreset preset in clamped.Providers)
        {
            string name = TextRedaction.Trimmed(preset.Name);
            if (name.Length == 0) name = "自定义模型接口";
            string baseUrl = TextRedaction.Trimmed(preset.BaseUrl);
            if (baseUrl.Length > 0)
            {
                baseUrl = EndpointValidator.Normalize(baseUrl);
            }
            string model = TextRedaction.Trimmed(preset.Model);
            string fallback = TextRedaction.Trimmed(preset.FallbackModel);
            if (model.Length > 180 || fallback.Length > 180
                || SecretRedactor.ContainsSecret(model) || SecretRedactor.ContainsSecret(fallback))
            {
                throw new DiveError("请检查模型名称格式，避免填入密钥。");
            }
            string? rtOverride = TextRedaction.Trimmed(preset.RealtimeUrlOverride) is { Length: > 0 } o
                ? EndpointValidator.ValidateRealtimeOverride(o)
                : null;
            string? visionWs = TextRedaction.Trimmed(preset.VisionWebSocketUrl) is { Length: > 0 } v
                ? EndpointValidator.ValidateRealtimeOverride(v)
                : null;

            validatedProviders.Add(preset with
            {
                Name = name,
                BaseUrl = baseUrl,
                Model = model,
                FallbackModel = fallback,
                RealtimeUrlOverride = rtOverride,
                VisionWebSocketUrl = visionWs,
            });
        }

        string profileTitle = clamped.ProfileTitle;
        if (profileTitle.Length > 40
            || SecretRedactor.ContainsSecret(profileTitle)
            || profileTitle.Contains('\r')
            || profileTitle.Contains('\n'))
        {
            throw new DiveError("方案名称限 40 个字符，请勿填入密钥。");
        }
        if (clamped.OtherProfiles.Any(p => string.Equals(p.Name, profileTitle, StringComparison.Ordinal)))
        {
            throw new DiveError("已有同名方案，请换个名称。");
        }

        string customRt = TextRedaction.Trimmed(clamped.CustomSpeechRealtimeUrl);
        if (customRt.Length > 0)
        {
            customRt = EndpointValidator.ValidateRealtimeOverride(customRt);
        }

        string customSpeechEp = TextRedaction.Trimmed(clamped.CustomSpeechEndpoint);
        if (customSpeechEp.Length > 0)
        {
            customSpeechEp = EndpointValidator.Normalize(customSpeechEp);
        }

        string bailianEp = TextRedaction.Trimmed(clamped.BailianSpeechEndpoint);
        if (bailianEp.Length > 0)
        {
            bailianEp = EndpointValidator.Normalize(bailianEp);
        }

        string customTranscription = TextRedaction.Trimmed(clamped.CustomTranscriptionModel);
        if (customTranscription.Length > 0)
        {
            customTranscription = EndpointValidator.ValidateModelName(customTranscription);
        }

        var normalized = clamped with
        {
            ProfileName = profileTitle,
            Providers = validatedProviders,
            BailianSpeechEndpoint = bailianEp,
            CustomSpeechEndpoint = customSpeechEp,
            CustomSpeechRealtimeUrl = customRt,
            CustomTranscriptionModel = customTranscription,
        };

        string mainRole = normalized.ApiProtocol == ApiProtocol.WebRtc ? "实时" : "视觉";
        if (TextRedaction.Trimmed(normalized.ActiveEndpoint).Length == 0)
        {
            throw new DiveError($"请填写{mainRole}模型的服务地址。");
        }
        if (TextRedaction.Trimmed(normalized.Model).Length == 0)
        {
            throw new DiveError($"请填写{mainRole}模型 ID。");
        }

        if (normalized.ApiProtocol.IsRealtimeProtocol())
        {
            string? visionOverride = normalized.ApiProtocol == ApiProtocol.WebRtc
                ? normalized.ActiveProvider.VisionWebSocketUrl
                : normalized.ActiveProvider.RealtimeUrlOverride;
            _ = EndpointValidator.BuildRealtimeUri(normalized.ActiveEndpoint, normalized.Model, visionOverride);
            ProviderPreset? gp = normalized.ActiveGroundingProvider;
            if (gp is not null && (TextRedaction.Trimmed(gp.BaseUrl).Length == 0 || normalized.EffectiveGroundingModel.Length == 0))
            {
                throw new DiveError("请填写定位服务地址和模型 ID。");
            }
        }

        if (normalized.UsesWebRtcVoiceSession)
        {
            string rtcModel = normalized.UsesCustomWebRtcSpeech
                ? TextRedaction.Trimmed(normalized.CustomSpeechModel)
                : TextRedaction.Trimmed(normalized.SpeechModel).Length > 0
                    ? TextRedaction.Trimmed(normalized.SpeechModel)
                    : TextRedaction.Trimmed(normalized.Model);
            string rtcEp = normalized.UsesCustomWebRtcSpeech
                ? normalized.EffectiveCustomSpeechEndpoint
                : TextRedaction.Trimmed(normalized.BailianSpeechEndpoint).Length > 0
                    ? normalized.BailianSpeechEndpoint
                    : normalized.ActiveEndpoint;
            if (rtcModel.Length == 0)
            {
                throw new DiveError("请填写 WebRTC 实时模型 ID。");
            }
            _ = EndpointValidator.BuildWebRtcUri(rtcEp, rtcModel, normalized.EffectiveWebRtcOverride);
        }
        else if (normalized.Recognition == SpeechSource.Custom)
        {
            if (TextRedaction.Trimmed(normalized.CustomSpeechModel).Length == 0)
            {
                throw new DiveError("请填写 ASR 模型 ID。");
            }
            if (normalized.CustomSpeechProtocol == CustomSpeechProtocol.RealtimeWs)
            {
                bool isArkPlan = EndpointValidator.IsArkPlanEndpoint(normalized.EffectiveCustomSpeechEndpoint)
                    && (customRt.Length == 0 || string.Equals(customRt, EndpointValidator.ArkPlanSpeechWebSocketUrl, StringComparison.Ordinal));
                if (!isArkPlan)
                {
                    _ = EndpointValidator.BuildRealtimeUri(
                        normalized.EffectiveCustomSpeechEndpoint,
                        normalized.CustomSpeechModel,
                        customRt.Length > 0 ? customRt : null);
                }
            }
            else
            {
                _ = EndpointValidator.BuildAudioTranscriptionsUri(normalized.EffectiveCustomSpeechEndpoint);
            }
        }

        return normalized;
    }

    /// <summary>
    /// Resolves a System 2 Director HTTP reasoning configuration, or <c>null</c> when disabled or unavailable.
    /// </summary>
    public static Preferences? ResolveDirectorPreferences(this Preferences prefs)
    {
        ArgumentNullException.ThrowIfNull(prefs);
        if (!prefs.DualBrainEnabled)
        {
            return null;
        }

        string explicitModel = TextRedaction.Trimmed(prefs.DirectorModel);
        string dirId = TextRedaction.Trimmed(prefs.DirectorProviderId);
        if (dirId.Length > 0)
        {
            ProviderPreset? target = prefs.Providers.FirstOrDefault(p => p.Id == dirId);
            if (target is not null && TextRedaction.Trimmed(target.BaseUrl).Length > 0)
            {
                string chosenModel = explicitModel.Length > 0
                    ? explicitModel
                    : (TextRedaction.Trimmed(target.Model).Length > 0 && !DiscoveredModel.IsRealtimeVision(target.Model)
                        ? TextRedaction.Trimmed(target.Model)
                        : TextRedaction.Trimmed(target.FallbackModel));
                if (chosenModel.Length > 0 && !DiscoveredModel.IsRealtimeVision(chosenModel))
                {
                    return ApplyActiveOverride(prefs, target, chosenModel, prefs.DirectorThinking);
                }
                return null;
            }
        }

        ProviderPreset? gp = prefs.ActiveGroundingProvider;
        ProviderPreset primary = prefs.ActiveProvider;
        (ProviderPreset Preset, string Model)[] candidates =
        [
            (gp ?? primary, explicitModel),
            (gp ?? primary, TextRedaction.Trimmed(gp?.FallbackModel)),
            (primary, TextRedaction.Trimmed(primary.FallbackModel)),
            (gp ?? primary, prefs.EffectiveGroundingModel),
            (primary, prefs.ApiProtocol.IsRealtimeProtocol() ? string.Empty : TextRedaction.Trimmed(primary.Model)),
        ];

        foreach ((ProviderPreset basePreset, string candidateModel) in candidates)
        {
            string m = TextRedaction.Trimmed(candidateModel);
            if (m.Length == 0 || TextRedaction.Trimmed(basePreset.BaseUrl).Length == 0 || DiscoveredModel.IsRealtimeVision(m))
            {
                continue;
            }
            return ApplyActiveOverride(prefs, basePreset, m, prefs.DirectorThinking);
        }

        return null;
    }

    private static Preferences ApplyActiveOverride(
        Preferences prefs,
        ProviderPreset basePreset,
        string chosenModel,
        ThinkingMode thinking)
    {
        ApiProtocol protocol = basePreset.ApiProtocol.IsRealtimeProtocol()
            ? (PrefersChatCompletions(basePreset.BaseUrl) ? ApiProtocol.Chat : ApiProtocol.Responses)
            : basePreset.ApiProtocol;
        ProviderPreset updated = (basePreset with
        {
            Model = chosenModel,
            ApiProtocol = protocol,
            Thinking = thinking,
        }).WithInferredCapabilities();

        var list = prefs.Providers.ToList();
        int idx = list.FindIndex(p => p.Id == updated.Id);
        if (idx >= 0)
        {
            list[idx] = updated;
        }
        else
        {
            list.Add(updated);
        }
        return prefs with { Providers = list, ActiveProviderId = updated.Id };
    }
}
