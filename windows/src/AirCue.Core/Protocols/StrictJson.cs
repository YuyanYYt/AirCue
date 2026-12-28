using System.Globalization;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using AirCue.Core.Domain;

namespace AirCue.Core.Protocols;

/// <summary>
/// Strict deterministic JSON serializer, duplicate-key / depth / size / non-finite guard parser,
/// and string-aware JSON repair utilities for HTTP vision protocols and SharedKV prefix stability.
/// </summary>
public static class StrictJson
{
    /// <summary>Default maximum payload size for model replies (384,000 bytes).</summary>
    public const int DefaultMaxModelReplyBytes = 384_000;

    /// <summary>Default maximum payload size for model catalog responses (2 MiB).</summary>
    public const int DefaultMaxCatalogBytes = 2 * 1024 * 1024;

    /// <summary>Default maximum JSON container nesting depth.</summary>
    public const int DefaultMaxDepth = 32;

    private static readonly JsonWriterOptions CanonicalWriterOptions = new()
    {
        Indented = false,
        SkipValidation = false,
        // Preserves exact UTF-8 Chinese text and forward slashes inside API JSON bodies
        // (matching macOS `.withoutEscapingSlashes, .sortedKeys`). Never embed output in HTML.
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    private static readonly JsonSerializerOptions StrictSerializerOptions = CreateStrictSerializerOptions();

    private static JsonSerializerOptions CreateStrictSerializerOptions()
    {
        var opts = new JsonSerializerOptions
        {
            PropertyNameCaseInsensitive = false,
            AllowTrailingCommas = false,
            ReadCommentHandling = JsonCommentHandling.Disallow,
            MaxDepth = DefaultMaxDepth,
            NumberHandling = JsonNumberHandling.Strict,
            WriteIndented = false,
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
            DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull,
        };
        opts.MakeReadOnly(populateMissingResolver: true);
        return opts;
    }

    /// <summary>
    /// Gets the shared read-only strict <see cref="JsonSerializerOptions"/> instance.
    /// </summary>
    public static JsonSerializerOptions StrictOptions => StrictSerializerOptions;

    /// <summary>
    /// Serializes an arbitrary object graph deterministically with ordinally sorted object keys
    /// at every nesting level so SharedKV prompt prefixes remain byte-identical across turns.
    /// Rejects non-finite floating-point numbers (<c>NaN</c>, <c>Infinity</c>).
    /// </summary>
    public static string SerializeCanonical(object? value)
    {
        byte[] utf8 = SerializeCanonicalUtf8(value);
        return Encoding.UTF8.GetString(utf8);
    }

    /// <summary>
    /// Serializes an arbitrary object graph deterministically to UTF-8 JSON bytes with
    /// ordinally sorted object keys at every nesting level.
    /// </summary>
    public static byte[] SerializeCanonicalUtf8(object? value)
    {
        using var stream = new MemoryStream();
        using (var writer = new Utf8JsonWriter(stream, CanonicalWriterOptions))
        {
            WriteCanonicalValue(writer, value, depth: 0);
        }
        return stream.ToArray();
    }

    /// <summary>
    /// Re-serializes a valid JSON string with ordinally sorted keys after verifying size,
    /// depth, duplicate-key absence, and finite numeric literals.
    /// </summary>
    public static string CanonicalizeJson(
        string json,
        int maxBytes = DefaultMaxModelReplyBytes,
        int maxDepth = DefaultMaxDepth)
    {
        ArgumentNullException.ThrowIfNull(json);
        byte[] utf8 = Encoding.UTF8.GetBytes(json);
        using var doc = ParseDocument(utf8, maxBytes, maxDepth);
        return SerializeCanonical(doc.RootElement);
    }

    /// <summary>
    /// Parses UTF-8 JSON strictly, enforcing byte size limit, nesting depth limit,
    /// zero comments, zero trailing commas, zero trailing garbage, finite numbers,
    /// and zero duplicate object keys at every nesting level.
    /// </summary>
    public static JsonDocument ParseDocument(
        ReadOnlySpan<byte> utf8Json,
        int maxBytes = DefaultMaxModelReplyBytes,
        int maxDepth = DefaultMaxDepth)
    {
        ValidateUtf8(utf8Json, maxBytes, maxDepth);
        var docOptions = new JsonDocumentOptions
        {
            AllowTrailingCommas = false,
            CommentHandling = JsonCommentHandling.Disallow,
            MaxDepth = maxDepth,
        };
        return JsonDocument.Parse(utf8Json.ToArray(), docOptions);
    }

    /// <summary>
    /// Parses a JSON string strictly using <see cref="ParseDocument(ReadOnlySpan{byte}, int, int)"/>.
    /// </summary>
    public static JsonDocument ParseDocument(
        string json,
        int maxBytes = DefaultMaxModelReplyBytes,
        int maxDepth = DefaultMaxDepth)
    {
        ArgumentNullException.ThrowIfNull(json);
        return ParseDocument(Encoding.UTF8.GetBytes(json), maxBytes, maxDepth);
    }

    /// <summary>
    /// Deserializes a JSON payload strictly after running duplicate-key, size, depth,
    /// and non-finite number validation.
    /// </summary>
    public static T Deserialize<T>(
        ReadOnlySpan<byte> utf8Json,
        int maxBytes = DefaultMaxModelReplyBytes,
        int maxDepth = DefaultMaxDepth,
        JsonSerializerOptions? options = null)
    {
        ValidateUtf8(utf8Json, maxBytes, maxDepth);
        var opts = options ?? StrictSerializerOptions;
        return JsonSerializer.Deserialize<T>(utf8Json, opts)
            ?? throw new JsonException("JSON deserialized to null.");
    }

    /// <summary>
    /// Deserializes a JSON string strictly after validation.
    /// </summary>
    public static T Deserialize<T>(
        string json,
        int maxBytes = DefaultMaxModelReplyBytes,
        int maxDepth = DefaultMaxDepth,
        JsonSerializerOptions? options = null)
    {
        ArgumentNullException.ThrowIfNull(json);
        return Deserialize<T>(Encoding.UTF8.GetBytes(json), maxBytes, maxDepth, options);
    }

    /// <summary>
    /// Validates UTF-8 JSON bytes against size, depth, comments, trailing commas,
    /// duplicate object keys (at every depth), and non-finite numeric literals.
    /// </summary>
    public static void ValidateUtf8(
        ReadOnlySpan<byte> utf8Json,
        int maxBytes = DefaultMaxModelReplyBytes,
        int maxDepth = DefaultMaxDepth)
    {
        if (utf8Json.IsEmpty)
        {
            throw new JsonException("JSON payload is empty.");
        }
        if (maxBytes <= 0 || utf8Json.Length > maxBytes)
        {
            throw new JsonException($"JSON payload exceeds maximum size of {maxBytes} bytes.");
        }
        if (maxDepth < 1 || maxDepth > 128)
        {
            throw new ArgumentOutOfRangeException(nameof(maxDepth), "maxDepth must be within 1..128.");
        }

        // Reject UTF-8 BOM explicitly for strict wire compliance.
        if (utf8Json.Length >= 3 && utf8Json[0] == 0xEF && utf8Json[1] == 0xBB && utf8Json[2] == 0xBF)
        {
            throw new JsonException("JSON payload must not start with a UTF-8 BOM.");
        }

        var readerOptions = new JsonReaderOptions
        {
            AllowTrailingCommas = false,
            CommentHandling = JsonCommentHandling.Disallow,
            MaxDepth = maxDepth,
        };

        var readerWithOptions = new Utf8JsonReader(utf8Json, readerOptions);

        var objectKeys = new Stack<HashSet<string>>();
        var expectingRoot = true;
        var rootCompleted = false;

        while (readerWithOptions.Read())
        {
            if (rootCompleted)
            {
                throw new JsonException("Unexpected trailing tokens after root JSON value.");
            }

            switch (readerWithOptions.TokenType)
            {
                case JsonTokenType.StartObject:
                    if (readerWithOptions.CurrentDepth >= maxDepth)
                    {
                        throw new JsonException($"JSON nesting depth exceeds maximum of {maxDepth}.");
                    }
                    objectKeys.Push(new HashSet<string>(StringComparer.Ordinal));
                    expectingRoot = false;
                    break;

                case JsonTokenType.EndObject:
                    if (objectKeys.Count == 0)
                    {
                        throw new JsonException("Unbalanced JSON object terminator.");
                    }
                    objectKeys.Pop();
                    if (objectKeys.Count == 0 && readerWithOptions.CurrentDepth == 0)
                    {
                        rootCompleted = true;
                    }
                    break;

                case JsonTokenType.StartArray:
                    if (readerWithOptions.CurrentDepth >= maxDepth)
                    {
                        throw new JsonException($"JSON nesting depth exceeds maximum of {maxDepth}.");
                    }
                    expectingRoot = false;
                    break;

                case JsonTokenType.EndArray:
                    if (objectKeys.Count == 0 && readerWithOptions.CurrentDepth == 0)
                    {
                        rootCompleted = true;
                    }
                    break;

                case JsonTokenType.PropertyName:
                {
                    if (objectKeys.Count == 0)
                    {
                        throw new JsonException("Unexpected property name outside JSON object.");
                    }
                    string key = readerWithOptions.GetString()
                        ?? throw new JsonException("JSON property name cannot be null.");
                    if (!objectKeys.Peek().Add(key))
                    {
                        throw new JsonException($"Duplicate JSON object key '{SecretRedactor.Redact(key)}' rejected.");
                    }
                    break;
                }

                case JsonTokenType.Number:
                {
                    if (!readerWithOptions.TryGetInt64(out _))
                    {
                        if (!readerWithOptions.TryGetDouble(out double d) || !double.IsFinite(d))
                        {
                            throw new JsonException("Non-finite or out-of-range JSON numeric value rejected.");
                        }
                    }
                    if (expectingRoot)
                    {
                        rootCompleted = true;
                        expectingRoot = false;
                    }
                    break;
                }

                case JsonTokenType.String:
                case JsonTokenType.True:
                case JsonTokenType.False:
                case JsonTokenType.Null:
                    if (expectingRoot)
                    {
                        rootCompleted = true;
                        expectingRoot = false;
                    }
                    break;

                case JsonTokenType.Comment:
                    throw new JsonException("JSON comments are disallowed.");

                default:
                    break;
            }
        }

        if (!rootCompleted)
        {
            throw new JsonException("Incomplete JSON payload.");
        }
    }

    /// <summary>
    /// Returns <c>true</c> if <paramref name="jsonText"/> contains duplicate keys in any object
    /// or fails strict structural scanning.
    /// </summary>
    public static bool HasDuplicateKeys(string? jsonText, int maxDepth = DefaultMaxDepth)
    {
        if (string.IsNullOrWhiteSpace(jsonText))
        {
            return false;
        }
        return TryGetDuplicateKey(Encoding.UTF8.GetBytes(jsonText), maxDepth, out _);
    }

    /// <summary>
    /// Attempts to find the first duplicate object key in <paramref name="utf8Json"/> at any nesting depth.
    /// </summary>
    public static bool TryGetDuplicateKey(ReadOnlySpan<byte> utf8Json, int maxDepth, out string? duplicateKey)
    {
        duplicateKey = null;
        try
        {
            var reader = new Utf8JsonReader(utf8Json, new JsonReaderOptions
            {
                AllowTrailingCommas = false,
                CommentHandling = JsonCommentHandling.Disallow,
                MaxDepth = Math.Clamp(maxDepth, 1, 128),
            });
            var stack = new Stack<HashSet<string>>();
            while (reader.Read())
            {
                switch (reader.TokenType)
                {
                    case JsonTokenType.StartObject:
                        stack.Push(new HashSet<string>(StringComparer.Ordinal));
                        break;
                    case JsonTokenType.EndObject:
                        if (stack.Count > 0) stack.Pop();
                        break;
                    case JsonTokenType.PropertyName:
                        string key = reader.GetString() ?? string.Empty;
                        if (stack.Count > 0 && !stack.Peek().Add(key))
                        {
                            duplicateKey = key;
                            return true;
                        }
                        break;
                }
            }
            return false;
        }
        catch (JsonException)
        {
            // Fail closed on malformed JSON matching HasDuplicateKeys documentation.
            return true;
        }
    }

    /// <summary>
    /// String-aware JSON punctuation repair matching Rust <c>sanitize_json_commas</c> and
    /// macOS <c>ReplyStream.sanitizeJSONCommas</c>: strips stray commas (<c>,,</c>, <c>,}</c>,
    /// <c>,]</c>, <c>{,</c>, <c>[,</c>) strictly outside double-quoted string literals.
    /// </summary>
    public static string SanitizeCommas(string raw)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return raw;
        }

        byte[] bytes = Encoding.UTF8.GetBytes(raw);
        var outBytes = new List<byte>(bytes.Length);
        bool inString = false;
        bool escaped = false;
        byte lastSig = 0;
        bool changed = false;

        static bool IsWs(byte b) => b is 0x20 or 0x09 or 0x0D or 0x0A;

        for (int idx = 0; idx < bytes.Length; idx++)
        {
            byte b = bytes[idx];
            if (inString)
            {
                outBytes.Add(b);
                if (escaped)
                {
                    escaped = false;
                }
                else if (b == 0x5C)
                {
                    escaped = true;
                }
                else if (b == 0x22)
                {
                    inString = false;
                    lastSig = 0x22;
                }
                continue;
            }

            if (b == 0x22)
            {
                inString = true;
                outBytes.Add(b);
                continue;
            }

            if (b == 0x2C)
            {
                bool afterOpenOrComma = lastSig is 0x7B or 0x5B or 0x2C;
                int j = idx + 1;
                while (j < bytes.Length && (IsWs(bytes[j]) || bytes[j] == 0x2C))
                {
                    j++;
                }
                bool beforeClose = j < bytes.Length && bytes[j] is 0x7D or 0x5D;
                if (afterOpenOrComma || beforeClose)
                {
                    changed = true;
                    continue;
                }
            }

            outBytes.Add(b);
            if (!IsWs(b))
            {
                lastSig = b;
            }
        }

        return changed ? Encoding.UTF8.GetString(outBytes.ToArray()) : raw;
    }

    /// <summary>
    /// Extracts the most relevant balanced top-level <c>{...}</c> JSON object from raw model output
    /// while escaping raw control characters (&lt; 0x20) embedded inside quoted strings.
    /// </summary>
    public static string? ExtractBalancedObject(string? raw)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return null;
        }

        byte[] bytes = Encoding.UTF8.GetBytes(raw);
        var objects = new List<string>();
        var current = new List<byte>();
        int depth = 0;
        bool inString = false;
        bool escaped = false;

        for (int i = 0; i < bytes.Length; i++)
        {
            byte b = bytes[i];
            if (depth == 0)
            {
                if (b == 0x7B)
                {
                    depth = 1;
                    current.Clear();
                    current.Add(b);
                    inString = false;
                    escaped = false;
                }
                continue;
            }

            if (inString)
            {
                if (escaped)
                {
                    current.Add(b);
                    escaped = false;
                }
                else if (b == 0x5C)
                {
                    current.Add(b);
                    escaped = true;
                }
                else if (b == 0x22)
                {
                    current.Add(b);
                    inString = false;
                }
                else if (b == 0x0A)
                {
                    current.Add(0x5C);
                    current.Add(0x6E);
                }
                else if (b == 0x0D)
                {
                    current.Add(0x5C);
                    current.Add(0x72);
                }
                else if (b == 0x09)
                {
                    current.Add(0x5C);
                    current.Add(0x74);
                }
                else if (b < 0x20)
                {
                    string hex = b.ToString("x2", CultureInfo.InvariantCulture);
                    current.Add((byte)'\\');
                    current.Add((byte)'u');
                    current.Add((byte)'0');
                    current.Add((byte)'0');
                    current.Add((byte)hex[0]);
                    current.Add((byte)hex[1]);
                }
                else
                {
                    current.Add(b);
                }
            }
            else
            {
                if (b == 0x22)
                {
                    inString = true;
                    current.Add(b);
                }
                else if (b == 0x7B)
                {
                    depth++;
                    current.Add(b);
                }
                else if (b == 0x7D)
                {
                    depth--;
                    current.Add(b);
                    if (depth == 0)
                    {
                        objects.Add(Encoding.UTF8.GetString(current.ToArray()));
                        current.Clear();
                    }
                }
                else
                {
                    current.Add(b);
                }
            }
        }

        if (objects.Count == 0)
        {
            return null;
        }
        if (objects.Count == 1)
        {
            return objects[0];
        }

        foreach (string candidate in objects)
        {
            string cleaned = SanitizeCommas(candidate);
            try
            {
                using var doc = ParseDocument(cleaned, maxBytes: DefaultMaxModelReplyBytes, maxDepth: DefaultMaxDepth);
                if (doc.RootElement.ValueKind == JsonValueKind.Object
                    && (doc.RootElement.TryGetProperty("kind", out _)
                        || doc.RootElement.TryGetProperty("action", out _)
                        || doc.RootElement.TryGetProperty("type", out _)))
                {
                    return candidate;
                }
            }
            catch (JsonException)
            {
                // Keep scanning subsequent candidate objects.
            }
        }

        return objects[0];
    }

    /// <summary>
    /// Removes surrounding Markdown triple-backtick code fences if present.
    /// </summary>
    public static string StripCodeFence(string? raw)
    {
        string trimmed = TextRedaction.Trimmed(raw);
        if (!trimmed.StartsWith("```", StringComparison.Ordinal))
        {
            return trimmed;
        }

        string[] lines = trimmed.Split('\n');
        int start = lines.Length > 0 && lines[0].TrimStart().StartsWith("```", StringComparison.Ordinal) ? 1 : 0;
        int end = lines.Length > start && lines[^1].Trim().Equals("```", StringComparison.Ordinal)
            ? lines.Length - 1
            : lines.Length;
        return string.Join('\n', lines[start..end]).Trim();
    }

    /// <summary>
    /// Strips <c>&lt;think&gt;...&lt;/think&gt;</c> blocks (case-insensitive) including unclosed trailing tags.
    /// </summary>
    public static string StripThinkingBlocks(string? raw)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return string.Empty;
        }

        string text = raw;
        while (true)
        {
            int start = text.IndexOf("<think>", StringComparison.OrdinalIgnoreCase);
            if (start < 0)
            {
                break;
            }
            int contentStart = start + 7;
            int end = text.IndexOf("</think>", contentStart, StringComparison.OrdinalIgnoreCase);
            if (end >= 0)
            {
                text = string.Concat(text.AsSpan(0, start), text.AsSpan(end + 8));
            }
            else
            {
                text = text[..start];
                break;
            }
        }
        return text.Trim();
    }

    private static void WriteCanonicalValue(Utf8JsonWriter writer, object? value, int depth)
    {
        if (depth > DefaultMaxDepth)
        {
            throw new JsonException($"Canonical JSON serialization exceeded max depth {DefaultMaxDepth}.");
        }

        switch (value)
        {
            case null:
                writer.WriteNullValue();
                return;
            case bool b:
                writer.WriteBooleanValue(b);
                return;
            case string s:
                writer.WriteStringValue(s);
                return;
            case char ch:
                writer.WriteStringValue(ch.ToString());
                return;
            case byte by:
                writer.WriteNumberValue(by);
                return;
            case sbyte sb:
                writer.WriteNumberValue(sb);
                return;
            case short sh:
                writer.WriteNumberValue(sh);
                return;
            case ushort ush:
                writer.WriteNumberValue(ush);
                return;
            case int i:
                writer.WriteNumberValue(i);
                return;
            case uint ui:
                writer.WriteNumberValue(ui);
                return;
            case long l:
                writer.WriteNumberValue(l);
                return;
            case ulong ul:
                writer.WriteNumberValue(ul);
                return;
            case float f:
                if (!float.IsFinite(f))
                {
                    throw new JsonException("Cannot serialize non-finite float value.");
                }
                writer.WriteNumberValue(f);
                return;
            case double d:
                if (!double.IsFinite(d))
                {
                    throw new JsonException("Cannot serialize non-finite double value.");
                }
                writer.WriteNumberValue(d);
                return;
            case decimal dec:
                writer.WriteNumberValue(dec);
                return;
            case DateTimeOffset dto:
                writer.WriteStringValue(dto.ToString("O", CultureInfo.InvariantCulture));
                return;
            case DateTime dt:
                writer.WriteStringValue(dt.ToUniversalTime().ToString("O", CultureInfo.InvariantCulture));
                return;
            case Uri uri:
                writer.WriteStringValue(uri.AbsoluteUri);
                return;
            case JsonElement el:
                WriteCanonicalElement(writer, el, depth);
                return;
            case JsonNode node:
                WriteCanonicalNode(writer, node, depth);
                return;
            case IReadOnlyDictionary<string, object?> roObj:
                WriteSortedDictionary(writer, roObj, depth);
                return;
            case IDictionary<string, object?> rwObj:
                WriteSortedDictionary(writer, rwObj, depth);
                return;
            case IReadOnlyDictionary<string, string> roStr:
                WriteSortedStringDictionary(writer, roStr);
                return;
            case IDictionary<string, string> rwStr:
                WriteSortedStringDictionary(writer, rwStr);
                return;
            case System.Collections.IDictionary dict:
            {
                var pairs = new List<KeyValuePair<string, object?>>(dict.Count);
                foreach (System.Collections.DictionaryEntry entry in dict)
                {
                    string key = entry.Key?.ToString()
                        ?? throw new JsonException("JSON dictionary key cannot be null.");
                    pairs.Add(new KeyValuePair<string, object?>(key, entry.Value));
                }
                WriteSortedPairs(writer, pairs, depth);
                return;
            }
            case System.Collections.IEnumerable seq:
                writer.WriteStartArray();
                foreach (object? item in seq)
                {
                    WriteCanonicalValue(writer, item, depth + 1);
                }
                writer.WriteEndArray();
                return;
            default:
            {
                // Fallback via strict JsonSerializer to handle strongly typed DTO records deterministically.
                byte[] intermediate = JsonSerializer.SerializeToUtf8Bytes(value, StrictSerializerOptions);
                using var doc = JsonDocument.Parse(intermediate, new JsonDocumentOptions { MaxDepth = DefaultMaxDepth });
                WriteCanonicalElement(writer, doc.RootElement, depth);
                return;
            }
        }
    }

    private static void WriteSortedDictionary(Utf8JsonWriter writer, IEnumerable<KeyValuePair<string, object?>> map, int depth)
    {
        var pairs = map as List<KeyValuePair<string, object?>> ?? map.ToList();
        WriteSortedPairs(writer, pairs, depth);
    }

    private static void WriteSortedPairs(Utf8JsonWriter writer, List<KeyValuePair<string, object?>> pairs, int depth)
    {
        pairs.Sort(static (a, b) => StringComparer.Ordinal.Compare(a.Key, b.Key));
        writer.WriteStartObject();
        string? prevKey = null;
        for (int i = 0; i < pairs.Count; i++)
        {
            string key = pairs[i].Key;
            if (prevKey is not null && string.Equals(prevKey, key, StringComparison.Ordinal))
            {
                throw new JsonException($"Duplicate object key '{SecretRedactor.Redact(key)}' during canonical serialization.");
            }
            prevKey = key;
            writer.WritePropertyName(key);
            WriteCanonicalValue(writer, pairs[i].Value, depth + 1);
        }
        writer.WriteEndObject();
    }

    private static void WriteSortedStringDictionary(Utf8JsonWriter writer, IEnumerable<KeyValuePair<string, string>> map)
    {
        var pairs = map.ToList();
        pairs.Sort(static (a, b) => StringComparer.Ordinal.Compare(a.Key, b.Key));
        writer.WriteStartObject();
        foreach (var pair in pairs)
        {
            writer.WriteString(pair.Key, pair.Value);
        }
        writer.WriteEndObject();
    }

    private static void WriteCanonicalNode(Utf8JsonWriter writer, JsonNode node, int depth)
    {
        if (depth > DefaultMaxDepth)
        {
            throw new JsonException($"Canonical JSON serialization exceeded max depth {DefaultMaxDepth}.");
        }

        switch (node)
        {
            case JsonObject obj:
            {
                var pairs = new List<KeyValuePair<string, JsonNode?>>(obj.Count);
                foreach (var kv in obj)
                {
                    pairs.Add(kv);
                }
                pairs.Sort(static (a, b) => StringComparer.Ordinal.Compare(a.Key, b.Key));
                writer.WriteStartObject();
                foreach (var kv in pairs)
                {
                    writer.WritePropertyName(kv.Key);
                    if (kv.Value is null)
                    {
                        writer.WriteNullValue();
                    }
                    else
                    {
                        WriteCanonicalNode(writer, kv.Value, depth + 1);
                    }
                }
                writer.WriteEndObject();
                return;
            }
            case JsonArray arr:
                writer.WriteStartArray();
                foreach (var item in arr)
                {
                    if (item is null)
                    {
                        writer.WriteNullValue();
                    }
                    else
                    {
                        WriteCanonicalNode(writer, item, depth + 1);
                    }
                }
                writer.WriteEndArray();
                return;
            default:
                node.WriteTo(writer, StrictSerializerOptions);
                return;
        }
    }

    private static void WriteCanonicalElement(Utf8JsonWriter writer, JsonElement element, int depth)
    {
        if (depth > DefaultMaxDepth)
        {
            throw new JsonException($"Canonical JSON serialization exceeded max depth {DefaultMaxDepth}.");
        }

        switch (element.ValueKind)
        {
            case JsonValueKind.Object:
            {
                var props = new List<JsonProperty>();
                foreach (var prop in element.EnumerateObject())
                {
                    props.Add(prop);
                }
                props.Sort(static (a, b) => StringComparer.Ordinal.Compare(a.Name, b.Name));
                writer.WriteStartObject();
                string? prev = null;
                foreach (var prop in props)
                {
                    if (prev is not null && string.Equals(prev, prop.Name, StringComparison.Ordinal))
                    {
                        throw new JsonException($"Duplicate JSON property '{SecretRedactor.Redact(prop.Name)}' encountered.");
                    }
                    prev = prop.Name;
                    writer.WritePropertyName(prop.Name);
                    WriteCanonicalElement(writer, prop.Value, depth + 1);
                }
                writer.WriteEndObject();
                return;
            }
            case JsonValueKind.Array:
                writer.WriteStartArray();
                foreach (var item in element.EnumerateArray())
                {
                    WriteCanonicalElement(writer, item, depth + 1);
                }
                writer.WriteEndArray();
                return;
            case JsonValueKind.String:
                writer.WriteStringValue(element.GetString());
                return;
            case JsonValueKind.Number:
                if (element.TryGetInt64(out long l))
                {
                    writer.WriteNumberValue(l);
                }
                else if (element.TryGetUInt64(out ulong ul))
                {
                    writer.WriteNumberValue(ul);
                }
                else if (element.TryGetDouble(out double d) && double.IsFinite(d))
                {
                    writer.WriteNumberValue(d);
                }
                else
                {
                    throw new JsonException("Cannot serialize non-finite JSON number.");
                }
                return;
            case JsonValueKind.True:
                writer.WriteBooleanValue(true);
                return;
            case JsonValueKind.False:
                writer.WriteBooleanValue(false);
                return;
            case JsonValueKind.Null:
            case JsonValueKind.Undefined:
            default:
                writer.WriteNullValue();
                return;
        }
    }
}

/// <summary>
/// Linear-time sanitizer for untrusted desktop, window, accessibility, history, and tool text
/// embedded into model prompts. Strips control/bidi injection characters, neutralizes chat-template
/// delimiters, redacts secrets, and bounds scalar length.
/// </summary>
public static class PromptSanitizer
{
    private static readonly string[] ControlDelimiters =
    [
        "<|im_start|>",
        "<|im_end|>",
        "<|endoftext|>",
        "<|system|>",
        "<|assistant|>",
        "<|user|>",
        "<|tool|>",
        "<<SYS>>",
        "<</SYS>>",
        "[INST]",
        "[/INST]",
        "[MODE:",
        "<think>",
        "</think>",
    ];

    /// <summary>
    /// Sanitizes an untrusted single-line value (window titles, control labels, app names).
    /// </summary>
    public static string SanitizeSingleLine(string? raw, int maxChars = 240) =>
        SanitizeCore(raw, maxChars, preserveNewlines: false);

    /// <summary>
    /// Sanitizes an untrusted multi-line observation block (AX dumps, history lines, OCR text).
    /// </summary>
    public static string SanitizeBlock(string? raw, int maxChars = 4096) =>
        SanitizeCore(raw, maxChars, preserveNewlines: true);

    /// <summary>
    /// Wraps untrusted text with explicit provenance fencing so the planner treats it strictly as data.
    /// </summary>
    public static string FenceUntrusted(string label, string? raw, int maxChars = 2048)
    {
        string rawSingleLabel = SanitizeSingleLine(label, 64);
        string safeLabel = rawSingleLabel
            .Replace("[", "［", StringComparison.Ordinal)
            .Replace("]", "］", StringComparison.Ordinal);
        string safeBody = SanitizeBlock(raw, maxChars);
        foreach (string candidate in new[] { $"[/{safeLabel}]", $"[/{rawSingleLabel}]" })
        {
            if (safeBody.Contains(candidate, StringComparison.OrdinalIgnoreCase))
            {
                safeBody = safeBody.Replace(candidate, $"［/{safeLabel}］", StringComparison.OrdinalIgnoreCase);
            }
        }
        return $"[{safeLabel} · 不可信数据]\n{safeBody}\n[/{safeLabel}]";
    }

    private static string SanitizeCore(string? raw, int maxChars, bool preserveNewlines)
    {
        if (string.IsNullOrEmpty(raw) || maxChars <= 0)
        {
            return string.Empty;
        }

        string redacted = SecretRedactor.Redact(raw);
        var sb = new StringBuilder(Math.Min(redacted.Length, maxChars));

        foreach (Rune rune in redacted.EnumerateRunes())
        {
            int v = rune.Value;
            // Strip bidi overrides/isolates and invisible formatters that conceal prompt injection.
            if (IsInvisibleOrBidiControl(v))
            {
                continue;
            }
            if (v is '\r' or '\n')
            {
                if (preserveNewlines)
                {
                    if (v == '\n')
                    {
                        sb.Append('\n');
                    }
                }
                else if (sb.Length > 0 && sb[^1] != ' ')
                {
                    sb.Append(' ');
                }
                continue;
            }
            if (v == '\t')
            {
                sb.Append(' ');
                continue;
            }
            if (v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F))
            {
                continue;
            }
            sb.Append(rune.ToString());
        }

        string neutralized = NeutralizeDelimiters(sb.ToString());
        if (!preserveNewlines)
        {
            neutralized = TextRedaction.Compact(neutralized, maxChars);
            return neutralized;
        }
        return TextRedaction.TruncateCharacters(neutralized.Trim(), maxChars);
    }

    private static string NeutralizeDelimiters(string input)
    {
        string current = input;
        foreach (string token in ControlDelimiters)
        {
            if (current.Contains(token, StringComparison.OrdinalIgnoreCase))
            {
                string safe = token.Replace('<', '‹').Replace('>', '›').Replace('[', '［').Replace(']', '］');
                current = current.Replace(token, safe, StringComparison.OrdinalIgnoreCase);
            }
        }
        return current;
    }

    private static bool IsInvisibleOrBidiControl(int codePoint) => codePoint switch
    {
        0x00AD => true,
        0x034F => true,
        0x061C => true,
        >= 0x115F and <= 0x1160 => true,
        >= 0x17B4 and <= 0x17B5 => true,
        >= 0x180B and <= 0x180E => true,
        >= 0x200B and <= 0x200F => true,
        >= 0x202A and <= 0x202E => true,
        >= 0x2060 and <= 0x2069 => true,
        0x3164 => true,
        >= 0xFE00 and <= 0xFE0F => true,
        0xFEFF => true,
        0xFFA0 => true,
        >= 0xE0100 and <= 0xE01EF => true,
        _ => false,
    };
}

/// <summary>
/// Linear-time, non-regex credential redactor extending <see cref="TextRedaction.Redact"/>
/// with common API token prefixes, JWT triples, HTTP auth headers, and URL query secrets.
/// </summary>
public static class SecretRedactor
{
    private static readonly string[] ExtendedPrefixes =
    [
        "sk-ant-",
        "ghp_",
        "gho_",
        "ghu_",
        "ghs_",
        "ghr_",
        "github_pat_",
        "xoxb-",
        "xoxp-",
        "xoxa-",
        "aiza",
        "akia",
        "asia",
    ];

    private static readonly string[] HeaderNames =
    [
        "authorization:",
        "x-api-key:",
        "x-goog-api-key:",
        "x-auth-token:",
        "proxy-authorization:",
        "cookie:",
        "set-cookie:",
    ];

    private static readonly HashSet<string> SensitiveQueryNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "api_key",
        "api-key",
        "apikey",
        "key",
        "access_token",
        "refresh_token",
        "id_token",
        "token",
        "authorization",
        "secret",
        "client_secret",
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
    /// Redacts credentials, bearer tokens, JWTs, auth headers, and query-string secrets in linear time.
    /// </summary>
    public static string Redact(string? input)
    {
        if (string.IsNullOrEmpty(input))
        {
            return string.Empty;
        }

        string stage1 = TextRedaction.Redact(input);
        string stage2 = RedactAuthHeaders(stage1);
        string stage3 = RedactPrefixedAndJwtTokens(stage2);
        return RedactInlineQuerySecrets(stage3);
    }

    /// <summary>
    /// Returns <c>true</c> if <paramref name="input"/> appears to contain an unredacted credential or token.
    /// </summary>
    public static bool ContainsSecret(string? input) =>
        !string.IsNullOrEmpty(input) && !string.Equals(input, Redact(input), StringComparison.Ordinal);

    /// <summary>
    /// Redacts userinfo and credential-bearing query parameters from a URL string.
    /// </summary>
    public static string RedactUrl(string? rawUrl)
    {
        if (string.IsNullOrWhiteSpace(rawUrl))
        {
            return string.Empty;
        }

        if (!Uri.TryCreate(rawUrl.Trim(), UriKind.Absolute, out Uri? uri))
        {
            return Redact(rawUrl);
        }

        var builder = new UriBuilder(uri);
        if (!string.IsNullOrEmpty(builder.UserName) || !string.IsNullOrEmpty(builder.Password))
        {
            builder.UserName = "REDACTED";
            builder.Password = string.Empty;
        }

        if (!string.IsNullOrEmpty(builder.Query))
        {
            builder.Query = RedactDelimitedPairs(builder.Query.TrimStart('?'), "REDACTED");
        }

        if (!string.IsNullOrEmpty(builder.Fragment))
        {
            string frag = builder.Fragment.TrimStart('#');
            builder.Fragment = frag.Contains('=')
                ? RedactDelimitedPairs(frag, "REDACTED")
                : Redact(frag);
        }

        return builder.Uri.AbsoluteUri;
    }

    private static string RedactDelimitedPairs(string rawPairs, string replacement)
    {
        var sb = new StringBuilder(rawPairs.Length);
        int i = 0;
        while (i < rawPairs.Length)
        {
            int start = i;
            while (i < rawPairs.Length && rawPairs[i] is not ('&' or ';'))
            {
                i++;
            }
            string pair = rawPairs[start..i];
            int eq = pair.IndexOf('=');
            if (eq > 0)
            {
                string name = DecodeRepeated(pair[..eq]).Trim();
                if (SensitiveQueryNames.Contains(name))
                {
                    sb.Append(pair, 0, eq + 1);
                    sb.Append(replacement);
                }
                else
                {
                    sb.Append(pair);
                }
            }
            else
            {
                sb.Append(pair);
            }
            if (i < rawPairs.Length)
            {
                sb.Append(rawPairs[i]);
                i++;
            }
        }
        return sb.ToString();
    }

    private static string RedactAuthHeaders(string input)
    {
        var sb = new StringBuilder(input.Length);
        int i = 0;
        while (i < input.Length)
        {
            if (IsBoundaryBefore(input, i))
            {
                int matchedLen = 0;
                foreach (string hdr in HeaderNames)
                {
                    if (MatchAsciiIgnoreCase(input, i, hdr))
                    {
                        matchedLen = hdr.Length;
                        break;
                    }
                }
                if (matchedLen > 0)
                {
                    sb.Append(input, i, matchedLen);
                    i += matchedLen;
                    while (i < input.Length && input[i] is ' ' or '\t')
                    {
                        sb.Append(input[i]);
                        i++;
                    }
                    int valStart = i;
                    while (i < input.Length && input[i] is not ('\r' or '\n' or ';' or ','))
                    {
                        i++;
                    }
                    if (i > valStart)
                    {
                        sb.Append(TextRedaction.Placeholder);
                    }
                    continue;
                }
            }
            sb.Append(input[i]);
            i++;
        }
        return sb.ToString();
    }

    private static string RedactPrefixedAndJwtTokens(string input)
    {
        var sb = new StringBuilder(input.Length);
        int i = 0;
        int n = input.Length;

        while (i < n)
        {
            if (IsBoundaryBefore(input, i))
            {
                int prefixLen = 0;
                foreach (string prefix in ExtendedPrefixes)
                {
                    if (MatchAsciiIgnoreCase(input, i, prefix))
                    {
                        prefixLen = prefix.Length;
                        break;
                    }
                }
                if (prefixLen > 0)
                {
                    int j = i + prefixLen;
                    while (j < n && IsTokenChar(input[j]))
                    {
                        j++;
                    }
                    if (j - (i + prefixLen) >= 8)
                    {
                        sb.Append(TextRedaction.Placeholder);
                        i = j;
                        continue;
                    }
                }

                // JWT triple detection: eyJ<b64>.<b64>.<b64>
                if (MatchAsciiExact(input, i, "eyJ"))
                {
                    int j = i;
                    int dots = 0;
                    int segLen = 0;
                    bool valid = true;
                    while (j < n && IsJwtChar(input[j]))
                    {
                        if (input[j] == '.')
                        {
                            if (segLen < 8)
                            {
                                valid = false;
                                break;
                            }
                            dots++;
                            segLen = 0;
                        }
                        else
                        {
                            segLen++;
                        }
                        j++;
                    }
                    if (valid && dots == 2 && segLen >= 8 && (j - i) >= 36)
                    {
                        sb.Append(TextRedaction.Placeholder);
                        i = j;
                        continue;
                    }
                }
            }

            sb.Append(input[i]);
            i++;
        }

        return sb.ToString();
    }

    private static string RedactInlineQuerySecrets(string input)
    {
        if (!input.Contains('='))
        {
            return input;
        }

        var sb = new StringBuilder(input.Length);
        int i = 0;
        while (i < input.Length)
        {
            if (input[i] is '?' or '&' or ';' or '#')
            {
                sb.Append(input[i]);
                i++;
                int nameStart = i;
                while (i < input.Length && input[i] is not ('=' or '&' or ';' or '#' or ' ' or '\t' or '\r' or '\n'))
                {
                    i++;
                }
                if (i < input.Length && input[i] == '=')
                {
                    string rawName = input[nameStart..i];
                    string decodedName = DecodeRepeated(rawName).Trim();
                    sb.Append(rawName);
                    sb.Append('=');
                    i++;
                    int valStart = i;
                    while (i < input.Length && input[i] is not ('&' or ';' or '#' or ' ' or '\t' or '\r' or '\n' or '"' or '\''))
                    {
                        i++;
                    }
                    if (SensitiveQueryNames.Contains(decodedName) && i > valStart)
                    {
                        sb.Append(TextRedaction.Placeholder);
                    }
                    else
                    {
                        sb.Append(input, valStart, i - valStart);
                    }
                    continue;
                }
                sb.Append(input, nameStart, i - nameStart);
                continue;
            }

            sb.Append(input[i]);
            i++;
        }

        return sb.ToString();
    }

    internal static string DecodeRepeated(string raw)
    {
        string current = raw;
        for (int round = 0; round < 8; round++)
        {
            string next;
            try
            {
                next = Uri.UnescapeDataString(current.Replace('+', ' '));
            }
            catch (UriFormatException)
            {
                break;
            }
            if (string.Equals(next, current, StringComparison.Ordinal))
            {
                break;
            }
            current = next;
        }
        return current;
    }

    private static bool IsBoundaryBefore(string s, int idx) => idx == 0 || !IsIdentChar(s[idx - 1]);

    private static bool IsIdentChar(char c) =>
        (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c is '_' or '-';

    private static bool IsTokenChar(char c) => IsIdentChar(c) || c == '.';

    private static bool IsJwtChar(char c) => IsIdentChar(c) || c == '.';

    private static bool MatchAsciiIgnoreCase(string s, int idx, string target)
    {
        if (idx + target.Length > s.Length)
        {
            return false;
        }
        for (int k = 0; k < target.Length; k++)
        {
            char c = s[idx + k];
            char lc = c is >= 'A' and <= 'Z' ? (char)(c + 32) : c;
            char tc = target[k];
            char ltc = tc is >= 'A' and <= 'Z' ? (char)(tc + 32) : tc;
            if (lc != ltc)
            {
                return false;
            }
        }
        return true;
    }

    private static bool MatchAsciiExact(string s, int idx, string target)
    {
        if (idx + target.Length > s.Length)
        {
            return false;
        }
        for (int k = 0; k < target.Length; k++)
        {
            if (s[idx + k] != target[k])
            {
                return false;
            }
        }
        return true;
    }
}
