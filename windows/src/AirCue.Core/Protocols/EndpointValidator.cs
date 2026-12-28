using System.Net;
using System.Security.Authentication;
using System.Text;
using AirCue.Core.Domain;

namespace AirCue.Core.Protocols;

/// <summary>
/// Strict endpoint normalization, HTTPS/WSS transport security policy, DashScope workspace
/// validation, URL-decoded query-secret rejection, and redirect-free <see cref="HttpClient"/> factory.
/// Mirrors <c>Endpoint</c> in <c>Sources/Connection.swift</c> and host checks in <c>Sources/BailianSpeech.swift</c>.
/// </summary>
public static class EndpointValidator
{
    /// <summary>Canonical Ark Plan HTTP base URL (no bundled credentials).</summary>
    public const string ArkPlanBaseUrl = "https://ark.cn-beijing.volces.com/api/plan/v3";

    /// <summary>Canonical Ark Plan streaming ASR WebSocket URL.</summary>
    public const string ArkPlanSpeechWebSocketUrl = "wss://openspeech.bytedance.com/api/v3/plan/sauc/bigmodel_async";

    private static readonly string[] ApiPathSuffixes =
    [
        "/chat/completions",
        "/responses",
        "/models",
        "/audio/transcriptions",
    ];

    private static readonly HashSet<string> CredentialQueryFields = new(StringComparer.OrdinalIgnoreCase)
    {
        "api_key",
        "api-key",
        "apikey",
        "key",
        "access_token",
        "refresh_token",
        "id_token",
        "client_secret",
        "token",
        "authorization",
        "secret",
        "x-api-key",
        "x-goog-api-key",
        "auth",
        "password",
        "passwd",
        "cookie",
        "credential",
        "signature",
        "sig",
    };

    /// <summary>
    /// Returns <c>true</c> strictly for loopback hosts (<c>localhost</c>, <c>127.0.0.1</c>, <c>::1</c>).
    /// </summary>
    public static bool IsLoopbackHost(string? host)
    {
        if (string.IsNullOrWhiteSpace(host))
        {
            return false;
        }
        string h = host.Trim().Trim('[', ']').ToLowerInvariant();
        return h is "localhost" or "127.0.0.1" or "::1";
    }

    /// <summary>
    /// Returns <c>true</c> for loopback (<c>localhost</c>, <c>127.0.0.1</c>, <c>::1</c>)
    /// and strict decimal RFC 1918 LAN IPv4 addresses.
    /// </summary>
    public static bool IsLocalHost(string? host)
    {
        if (string.IsNullOrWhiteSpace(host))
        {
            return false;
        }

        string h = host.Trim().Trim('[', ']').ToLowerInvariant();
        if (h is "localhost" or "127.0.0.1" or "::1")
        {
            return true;
        }

        string[] labels = h.Split('.');
        if (labels.Length != 4)
        {
            return false;
        }

        Span<int> octets = stackalloc int[4];
        for (int i = 0; i < 4; i++)
        {
            string label = labels[i];
            if (label.Length == 0 || label.Length > 3)
            {
                return false;
            }
            // Disallow leading zeros (prevents octal interpretation ambiguities) except literal "0".
            if (label.Length > 1 && label[0] == '0')
            {
                return false;
            }
            int value = 0;
            for (int c = 0; c < label.Length; c++)
            {
                char ch = label[c];
                if (ch is < '0' or > '9')
                {
                    return false;
                }
                value = value * 10 + (ch - '0');
            }
            if (value is < 0 or > 255)
            {
                return false;
            }
            octets[i] = value;
        }

        return octets[0] == 10
            || (octets[0] == 172 && octets[1] >= 16 && octets[1] <= 31)
            || (octets[0] == 192 && octets[1] == 168);
    }

    /// <summary>
    /// Normalizes an OpenAI-compatible base URL or full endpoint URL cleanly.
    /// Requires HTTPS for remote hosts and allows HTTP on loopback hosts by default.
    /// Plaintext HTTP on non-loopback RFC 1918 LAN IPs requires explicit <paramref name="allowPlaintextLan"/> opt-in.
    /// </summary>
    public static string Normalize(string? raw, bool allowPlaintextLan = false)
    {
        string trimmed = TextRedaction.Trimmed(raw);
        if (trimmed.Length == 0
            || SecretRedactor.ContainsSecret(trimmed)
            || ContainsWhitespaceOrControl(trimmed))
        {
            throw new DiveError("请填写有效的服务地址（如 https://api.openai.com/v1）。");
        }

        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out Uri? parsed)
            || string.IsNullOrEmpty(parsed.Host)
            || !string.IsNullOrEmpty(parsed.UserInfo)
            || !string.IsNullOrEmpty(parsed.Query)
            || !string.IsNullOrEmpty(parsed.Fragment))
        {
            throw new DiveError("请填写不含凭据、查询参数或片段的有效服务地址。");
        }

        string scheme = parsed.Scheme.ToLowerInvariant();
        string host = parsed.Host.ToLowerInvariant();
        bool allowedHttp = scheme == "http" && (IsLoopbackHost(host) || (allowPlaintextLan && IsLocalHost(host)));
        if (scheme != "https" && !allowedHttp)
        {
            throw new DiveError(scheme == "http" && IsLocalHost(host)
                ? "非本机局域网地址默认要求 HTTPS，如需明文 HTTP 请显式开启局域网明文连接。"
                : "请填写 HTTPS 服务地址。HTTP 仅支持本机（或显式允许的局域网）服务。");
        }

        string rawPath = ExtractRawPath(trimmed);
        ValidateSafePath(rawPath, "服务地址路径无效。");
        string path = parsed.AbsolutePath;
        ValidateSafePath(path, "服务地址路径无效。");

        path = TrimTrailingSlashes(path);
        foreach (string suffix in ApiPathSuffixes)
        {
            if (path.EndsWith(suffix, StringComparison.OrdinalIgnoreCase))
            {
                path = TrimTrailingSlashes(path[..^suffix.Length]);
            }
        }

        var builder = new UriBuilder(parsed)
        {
            Scheme = scheme,
            Host = host,
            Path = path,
            Query = string.Empty,
            Fragment = string.Empty,
        };
        if ((scheme == "https" && parsed.Port == 443) || (scheme == "http" && parsed.Port == 80))
        {
            builder.Port = -1;
        }

        string result = TrimTrailingSlashes(builder.Uri.AbsoluteUri);
        return result;
    }

    /// <summary>
    /// Resolves an OpenAI-compatible HTTP API base URL, appending <c>/v1</c> when given a bare origin.
    /// </summary>
    public static string HttpApiBase(string? raw)
    {
        string normalized = Normalize(raw);
        if (!Uri.TryCreate(normalized, UriKind.Absolute, out Uri? parsed))
        {
            return normalized;
        }

        string path = TrimTrailingSlashes(parsed.AbsolutePath);
        if (path.Length == 0)
        {
            var builder = new UriBuilder(parsed) { Path = "/v1" };
            return TrimTrailingSlashes(builder.Uri.AbsoluteUri);
        }
        return normalized;
    }

    /// <summary>
    /// Returns <c>true</c> if <paramref name="endpoint"/> targets a localhost or RFC 1918 LAN host.
    /// </summary>
    public static bool IsLocal(string? endpoint)
    {
        if (string.IsNullOrWhiteSpace(endpoint))
        {
            return false;
        }
        return Uri.TryCreate(endpoint.Trim(), UriKind.Absolute, out Uri? uri) && IsLocalHost(uri.Host);
    }

    /// <summary>
    /// Validates a model identifier against length, control characters, query separators, and leaked secrets.
    /// </summary>
    public static string ValidateModelName(string? model)
    {
        string clean = TextRedaction.Trimmed(model);
        if (clean.Length == 0
            || clean.Length > 180
            || ContainsWhitespaceOrControl(clean)
            || clean.IndexOfAny(['?', '&', '#']) >= 0
            || SecretRedactor.ContainsSecret(clean))
        {
            throw new DiveError("模型名称无效。");
        }
        return clean;
    }

    /// <summary>
    /// Validates a direct realtime WebSocket or WebRTC override URL, rejecting query secrets,
    /// userinfo, fragments, traversal tokens, and insecure remote schemes.
    /// Plaintext WS/HTTP on non-loopback RFC 1918 LAN IPs requires explicit <paramref name="allowPlaintextLan"/> opt-in.
    /// </summary>
    public static string ValidateRealtimeOverride(string? raw, bool allowPlaintextLan = false)
    {
        string trimmed = TextRedaction.Trimmed(raw);
        if (trimmed.Length == 0
            || SecretRedactor.ContainsSecret(trimmed)
            || ContainsWhitespaceOrControl(trimmed))
        {
            throw new DiveError("自定义实时流地址无效。");
        }

        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out Uri? parsed)
            || string.IsNullOrEmpty(parsed.Host)
            || !string.IsNullOrEmpty(parsed.UserInfo)
            || !string.IsNullOrEmpty(parsed.Fragment))
        {
            throw new DiveError("自定义实时流地址格式无效。");
        }

        if (HasQuerySecret(parsed, out string? offending))
        {
            throw new DiveError($"请移除地址中的密钥参数（{offending}），改填 API 密钥栏。");
        }

        string scheme = parsed.Scheme.ToLowerInvariant();
        string host = parsed.Host.ToLowerInvariant();
        bool allowedScheme = scheme is "wss" or "https"
            || (scheme is "ws" or "http" && (IsLoopbackHost(host) || (allowPlaintextLan && IsLocalHost(host))));
        if (!allowedScheme)
        {
            throw new DiveError(scheme is "ws" or "http" && IsLocalHost(host)
                ? "非本机局域网实时流默认要求 WSS/HTTPS，如需明文 WS/HTTP 请显式开启局域网明文连接。"
                : "自定义实时流地址需为 WSS/HTTPS，WS/HTTP 仅支持本机（或显式允许的局域网）。");
        }

        ValidateSafePath(ExtractRawPath(trimmed), "自定义实时流地址路径无效。");
        ValidateSafePath(parsed.AbsolutePath, "自定义实时流地址路径无效。");

        var builder = new UriBuilder(parsed)
        {
            Scheme = scheme,
            Host = host,
            Fragment = string.Empty,
        };
        if ((scheme is "https" or "wss" && parsed.Port == 443)
            || (scheme is "http" or "ws" && parsed.Port == 80))
        {
            builder.Port = -1;
        }
        return builder.Uri.AbsoluteUri;
    }

    /// <summary>
    /// Checks URL-decoded query parameter names for credential fields (handles multi-pass percent encoding).
    /// </summary>
    public static bool HasQuerySecret(Uri endpoint, out string? offendingParameter)
    {
        ArgumentNullException.ThrowIfNull(endpoint);
        offendingParameter = null;
        string rawQuery = endpoint.Query;
        if (string.IsNullOrEmpty(rawQuery))
        {
            return false;
        }

        string stripped = rawQuery.TrimStart('?');
        if (stripped.Length == 0)
        {
            return false;
        }

        foreach (string pair in stripped.Split(['&', ';'], StringSplitOptions.RemoveEmptyEntries))
        {
            int eq = pair.IndexOf('=');
            string rawName = eq >= 0 ? pair[..eq] : pair;
            string decodedName = SecretRedactor.DecodeRepeated(rawName).Trim();
            if (CredentialQueryFields.Contains(decodedName))
            {
                offendingParameter = decodedName;
                return true;
            }
        }

        return false;
    }

    /// <summary>
    /// Checks a raw URL string for URL-decoded credential query parameters.
    /// </summary>
    public static bool HasQuerySecret(string? rawUrl, out string? offendingParameter)
    {
        offendingParameter = null;
        if (string.IsNullOrWhiteSpace(rawUrl))
        {
            return false;
        }
        if (!Uri.TryCreate(rawUrl.Trim(), UriKind.Absolute, out Uri? uri))
        {
            return false;
        }
        return HasQuerySecret(uri, out offendingParameter);
    }

    /// <summary>
    /// Builds the full HTTP Chat Completions or Responses endpoint URL.
    /// </summary>
    public static Uri BuildHttpProtocolUri(string baseUrl, ApiProtocol protocol)
    {
        if (protocol.IsRealtimeProtocol())
        {
            throw new DiveError("实时流 / WebRTC 模式不走 HTTP 请求。");
        }
        string apiBase = HttpApiBase(baseUrl);
        string full = apiBase + protocol.GetPathSuffix();
        if (!Uri.TryCreate(full, UriKind.Absolute, out Uri? uri))
        {
            throw new DiveError("服务地址无法解析。");
        }
        return uri;
    }

    /// <summary>Builds the OpenAI-compatible <c>/models</c> endpoint URI.</summary>
    public static Uri BuildModelsUri(string baseUrl)
    {
        string apiBase = HttpApiBase(baseUrl);
        if (!Uri.TryCreate(apiBase + "/models", UriKind.Absolute, out Uri? uri))
        {
            throw new DiveError("模型列表地址无法解析。");
        }
        return uri;
    }

    /// <summary>Builds the OpenAI-compatible <c>/audio/transcriptions</c> endpoint URI.</summary>
    public static Uri BuildAudioTranscriptionsUri(string baseUrl)
    {
        string apiBase = HttpApiBase(baseUrl);
        string full = apiBase.EndsWith("/audio/transcriptions", StringComparison.OrdinalIgnoreCase)
            ? apiBase
            : apiBase + "/audio/transcriptions";
        if (!Uri.TryCreate(full, UriKind.Absolute, out Uri? uri))
        {
            throw new DiveError("自定义语音转写地址无效。");
        }
        return uri;
    }

    /// <summary>
    /// Builds the WebSocket realtime endpoint URI (<c>wss://.../realtime?model=...</c>).
    /// </summary>
    public static Uri BuildRealtimeUri(string baseUrl, string model, string? overrideUrl = null)
    {
        string cleanModel = ValidateModelName(model);
        if (!string.IsNullOrWhiteSpace(overrideUrl))
        {
            string valid = ValidateRealtimeOverride(overrideUrl);
            var parsedOverride = new Uri(valid);
            string targetScheme = parsedOverride.Scheme.ToLowerInvariant() switch
            {
                "https" => "wss",
                "http" => "ws",
                var s => s,
            };
            var overrideBuilder = new UriBuilder(parsedOverride)
            {
                Scheme = targetScheme,
                Query = SetQueryParam(parsedOverride.Query, "model", cleanModel),
            };
            NormalizeDefaultPort(overrideBuilder);
            return overrideBuilder.Uri;
        }

        string normalized = Normalize(baseUrl);
        var parsed = new Uri(normalized);
        string scheme = parsed.Scheme.Equals("http", StringComparison.OrdinalIgnoreCase) ? "ws" : "wss";
        string path;
        if (IsDashScopeHost(parsed.Host))
        {
            path = "/api-ws/v1/realtime";
        }
        else
        {
            path = TrimTrailingSlashes(parsed.AbsolutePath);
            if (!path.EndsWith("/realtime", StringComparison.OrdinalIgnoreCase))
            {
                path += "/realtime";
            }
        }

        var builder = new UriBuilder(parsed)
        {
            Scheme = scheme,
            Path = path,
            Query = $"model={Uri.EscapeDataString(cleanModel)}",
        };
        NormalizeDefaultPort(builder);
        return builder.Uri;
    }

    /// <summary>
    /// Builds the WebRTC HTTP signaling endpoint URI.
    /// </summary>
    public static Uri BuildWebRtcUri(string baseUrl, string model, string? overrideUrl = null)
    {
        string cleanModel = ValidateModelName(model);
        if (!string.IsNullOrWhiteSpace(overrideUrl))
        {
            string valid = ValidateRealtimeOverride(overrideUrl);
            var parsedOverride = new Uri(valid);
            string targetScheme = parsedOverride.Scheme.ToLowerInvariant() switch
            {
                "wss" => "https",
                "ws" => "http",
                var s => s,
            };
            var overrideBuilder = new UriBuilder(parsedOverride)
            {
                Scheme = targetScheme,
                Query = SetQueryParam(parsedOverride.Query, "model", cleanModel),
            };
            NormalizeDefaultPort(overrideBuilder);
            return overrideBuilder.Uri;
        }

        string normalized = Normalize(baseUrl);
        var parsed = new Uri(normalized);
        string path;
        if (IsDashScopeHost(parsed.Host))
        {
            path = "/api/v1/webrtc/realtime";
        }
        else
        {
            path = TrimTrailingSlashes(parsed.AbsolutePath);
            if (!path.EndsWith("/realtime/calls", StringComparison.OrdinalIgnoreCase))
            {
                path += "/realtime/calls";
            }
        }

        var builder = new UriBuilder(parsed)
        {
            Path = path,
            Query = $"model={Uri.EscapeDataString(cleanModel)}",
        };
        NormalizeDefaultPort(builder);
        return builder.Uri;
    }

    /// <summary>
    /// Returns <c>true</c> when <paramref name="rawUrl"/> targets Alibaba Cloud DashScope / Bailian endpoints.
    /// </summary>
    public static bool IsDashScopeEndpoint(string? rawUrl)
    {
        if (string.IsNullOrWhiteSpace(rawUrl))
        {
            return false;
        }
        return Uri.TryCreate(rawUrl.Trim(), UriKind.Absolute, out Uri? uri) && IsDashScopeHost(uri.Host);
    }

    /// <summary>Returns <c>true</c> for official DashScope standard or MaaS workspace hostnames.</summary>
    public static bool IsDashScopeHost(string? host)
    {
        if (string.IsNullOrWhiteSpace(host))
        {
            return false;
        }
        string h = host.Trim().ToLowerInvariant();
        return h is "dashscope.aliyuncs.com" or "dashscope-intl.aliyuncs.com"
            || IsValidDashScopeMaasHost(h);
    }

    /// <summary>
    /// Validates a DashScope Beijing/Singapore workspace compatible-mode endpoint and returns its host.
    /// Mirrors <c>BailianSpeech.host(from:)</c>.
    /// </summary>
    public static string ExtractDashScopeWorkspaceHost(string endpoint)
    {
        string normalized = Normalize(endpoint);
        if (!Uri.TryCreate(normalized, UriKind.Absolute, out Uri? uri)
            || !uri.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase)
            || !uri.IsDefaultPort
            || !string.Equals(uri.AbsolutePath, "/compatible-mode/v1", StringComparison.Ordinal))
        {
            throw new DiveError("请在百炼连接中填写北京或新加坡业务空间的兼容模式地址。");
        }

        string host = uri.Host.ToLowerInvariant();
        bool allowed = IsValidDashScopeMaasHost(host)
            || host is "dashscope.aliyuncs.com" or "dashscope-intl.aliyuncs.com";
        if (!allowed)
        {
            throw new DiveError("请在百炼连接中填写北京或新加坡业务空间的兼容模式地址。");
        }
        return host;
    }

    /// <summary>Validates DashScope workspace MaaS hostnames (<c>ws-*.cn-beijing/ap-southeast-1.maas.aliyuncs.com</c>).</summary>
    public static bool IsValidDashScopeMaasHost(string? host)
    {
        if (string.IsNullOrEmpty(host) || !host.StartsWith("ws-", StringComparison.Ordinal))
        {
            return false;
        }

        string? suffix = host.EndsWith(".cn-beijing.maas.aliyuncs.com", StringComparison.Ordinal)
            ? ".cn-beijing.maas.aliyuncs.com"
            : host.EndsWith(".ap-southeast-1.maas.aliyuncs.com", StringComparison.Ordinal)
                ? ".ap-southeast-1.maas.aliyuncs.com"
                : null;
        if (suffix is null)
        {
            return false;
        }

        ReadOnlySpan<char> middle = host.AsSpan(3, host.Length - 3 - suffix.Length);
        if (middle.IsEmpty)
        {
            return false;
        }
        for (int i = 0; i < middle.Length; i++)
        {
            char c = middle[i];
            if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-'))
            {
                return false;
            }
        }
        return true;
    }

    /// <summary>Builds the DashScope duplex ASR inference WebSocket URI.</summary>
    public static Uri GetDashScopeAsrUri(string endpoint)
    {
        string host = ExtractDashScopeWorkspaceHost(endpoint);
        return new Uri($"wss://{host}/api-ws/v1/inference");
    }

    /// <summary>Builds the DashScope Realtime WebSocket URI.</summary>
    public static Uri GetDashScopeRealtimeUri(string endpoint, string model)
    {
        string host = ExtractDashScopeWorkspaceHost(endpoint);
        string cleanModel = ValidateModelName(model);
        if (cleanModel.Contains('/'))
        {
            throw new DiveError("实时流式模型名称无效。");
        }
        return new Uri($"wss://{host}/api-ws/v1/realtime?model={Uri.EscapeDataString(cleanModel)}");
    }

    /// <summary>Builds the DashScope WebRTC signaling HTTPS URI.</summary>
    public static Uri GetDashScopeWebRtcUri(string endpoint, string model)
    {
        string host = ExtractDashScopeWorkspaceHost(endpoint);
        string cleanModel = ValidateModelName(model);
        if (cleanModel.Contains('/'))
        {
            throw new DiveError("WebRTC 实时模型名称无效。");
        }
        return new Uri($"https://{host}/api/v1/webrtc/realtime?model={Uri.EscapeDataString(cleanModel)}");
    }

    /// <summary>Returns <c>true</c> for Volcengine Plan API endpoints (<c>volces.com</c> host with <c>/api/plan</c> or <c>/plan</c> path prefix).</summary>
    public static bool IsVolcesPlanUrl(string? rawUrl)
    {
        if (string.IsNullOrWhiteSpace(rawUrl)
            || !Uri.TryCreate(rawUrl.Trim(), UriKind.Absolute, out Uri? uri))
        {
            return false;
        }
        string host = uri.Host.ToLowerInvariant();
        bool hostMatch = string.Equals(host, "volces.com", StringComparison.Ordinal)
            || host.EndsWith(".volces.com", StringComparison.Ordinal);
        if (!hostMatch)
        {
            return false;
        }
        string path = SecretRedactor.DecodeRepeated(uri.AbsolutePath).ToLowerInvariant();
        return path is "/api/plan" or "/plan"
            || path.StartsWith("/api/plan/", StringComparison.Ordinal)
            || path.StartsWith("/plan/", StringComparison.Ordinal);
    }

    /// <summary>Returns <c>true</c> when the normalized endpoint matches the fixed Ark Plan URL.</summary>
    public static bool IsArkPlanEndpoint(string? rawUrl)
    {
        try
        {
            return string.Equals(Normalize(rawUrl), ArkPlanBaseUrl, StringComparison.Ordinal);
        }
        catch (DiveError)
        {
            return false;
        }
    }

    /// <summary>
    /// Creates a hardened redirect-free <see cref="SocketsHttpHandler"/> suitable for API calls
    /// carrying Bearer or X-Api-Key credentials (disables auto-redirects, cookies, and pre-auth).
    /// </summary>
    public static SocketsHttpHandler CreateRedirectFreeHandler(
        TimeSpan? connectTimeout = null,
        int maxConnectionsPerServer = 2,
        bool useSystemProxy = true)
    {
        var handler = new SocketsHttpHandler
        {
            AllowAutoRedirect = false,
            UseCookies = false,
            PreAuthenticate = false,
            UseProxy = useSystemProxy,
            MaxConnectionsPerServer = Math.Clamp(maxConnectionsPerServer, 1, 16),
            ConnectTimeout = connectTimeout ?? TimeSpan.FromSeconds(15),
            PooledConnectionLifetime = TimeSpan.FromMinutes(5),
            PooledConnectionIdleTimeout = TimeSpan.FromMinutes(2),
            AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate | DecompressionMethods.Brotli,
        };
        handler.SslOptions.EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13;
        return handler;
    }

    /// <summary>
    /// Creates a hardened redirect-free <see cref="HttpClient"/> that never leaks auth headers
    /// across redirects, never stores cookies, and bounds connections per host.
    /// </summary>
    public static HttpClient CreateRedirectFreeClient(
        TimeSpan? timeout = null,
        int maxConnectionsPerServer = 2,
        bool useSystemProxy = true)
    {
        var handler = CreateRedirectFreeHandler(maxConnectionsPerServer: maxConnectionsPerServer, useSystemProxy: useSystemProxy);
        return new HttpClient(handler, disposeHandler: true)
        {
            Timeout = timeout ?? TimeSpan.FromSeconds(45),
        };
    }

    private static string SetQueryParam(string existingQuery, string name, string value)
    {
        var pairs = new List<string>();
        string stripped = existingQuery.TrimStart('?');
        string decodedTarget = SecretRedactor.DecodeRepeated(name);
        if (stripped.Length > 0)
        {
            foreach (string part in stripped.Split(['&', ';'], StringSplitOptions.RemoveEmptyEntries))
            {
                int eq = part.IndexOf('=');
                string rawName = eq >= 0 ? part[..eq] : part;
                string decodedName = SecretRedactor.DecodeRepeated(rawName);
                if (!string.Equals(decodedName, decodedTarget, StringComparison.OrdinalIgnoreCase))
                {
                    pairs.Add(part);
                }
            }
        }
        pairs.Add($"{Uri.EscapeDataString(name)}={Uri.EscapeDataString(value)}");
        return string.Join('&', pairs);
    }

    private static void NormalizeDefaultPort(UriBuilder builder)
    {
        string scheme = builder.Scheme.ToLowerInvariant();
        if ((scheme is "https" or "wss" && builder.Port == 443)
            || (scheme is "http" or "ws" && builder.Port == 80))
        {
            builder.Port = -1;
        }
    }

    private static string ExtractRawPath(string rawUrl)
    {
        int schemeSep = rawUrl.IndexOf("://", StringComparison.Ordinal);
        int authorityStart = schemeSep >= 0 ? schemeSep + 3 : 0;
        int pathStart = rawUrl.IndexOfAny(['/', '\\'], authorityStart);
        if (pathStart < 0)
        {
            return string.Empty;
        }
        int end = rawUrl.IndexOfAny(['?', '#'], pathStart);
        return end >= 0 ? rawUrl[pathStart..end] : rawUrl[pathStart..];
    }

    private static void ValidateSafePath(string path, string errorMessage)
    {
        string decoded = SecretRedactor.DecodeRepeated(path);
        foreach (string candidate in new[] { path, decoded })
        {
            if (candidate.Contains("..", StringComparison.Ordinal)
                || candidate.Contains("//", StringComparison.Ordinal)
                || candidate.Contains('\\')
                || candidate.Contains('\0'))
            {
                throw new DiveError(errorMessage);
            }
        }
    }

    private static string TrimTrailingSlashes(string value) => value.TrimEnd('/');

    private static bool ContainsWhitespaceOrControl(string value)
    {
        foreach (Rune rune in value.EnumerateRunes())
        {
            if (Rune.IsWhiteSpace(rune) || rune.Value < 0x20 || rune.Value == 0x7F)
            {
                return true;
            }
        }
        return false;
    }
}
