using System.Text;
using System.Text.Json;
using AirCue.Core.Domain;
using AirCue.Core.Interop;

namespace AirCue.Core.Routing;

/// <summary>
/// Regex-free JSON structural scanner detecting duplicate top-level object keys
/// (mirroring macOS <c>ReplyStream.hasDuplicateTopLevelKeys</c> in <c>Sources/Connection.swift</c>).
/// </summary>
public static class JsonDuplicateKeyScanner
{
    /// <summary>
    /// Returns <c>true</c> if <paramref name="jsonText"/> contains duplicate top-level object keys
    /// or malformed escape/nesting sequences inside a top-level JSON object.
    /// </summary>
    public static bool HasDuplicateTopLevelKeys(string? jsonText)
    {
        if (string.IsNullOrEmpty(jsonText))
        {
            return false;
        }

        byte[] bytes = Encoding.UTF8.GetBytes(jsonText);
        int i = 0;

        SkipWhitespace(bytes, ref i);
        if (i >= bytes.Length || bytes[i] != (byte)'{')
        {
            return false;
        }

        i++;
        SkipWhitespace(bytes, ref i);
        if (i < bytes.Length && bytes[i] == (byte)'}')
        {
            return false;
        }

        var seen = new HashSet<string>(StringComparer.Ordinal);
        while (i < bytes.Length)
        {
            SkipWhitespace(bytes, ref i);
            string? key = ReadJsonString(bytes, ref i);
            if (key is null)
            {
                return true;
            }
            if (!seen.Add(key))
            {
                return true;
            }

            SkipWhitespace(bytes, ref i);
            if (i >= bytes.Length || bytes[i] != (byte)':')
            {
                return true;
            }

            i++;
            if (!SkipJsonValue(bytes, ref i))
            {
                return true;
            }

            SkipWhitespace(bytes, ref i);
            if (i >= bytes.Length)
            {
                return true;
            }
            if (bytes[i] == (byte)'}')
            {
                return false;
            }
            if (bytes[i] != (byte)',')
            {
                return true;
            }
            i++;
        }

        return true;
    }

    private static void SkipWhitespace(byte[] bytes, ref int i)
    {
        while (i < bytes.Length && bytes[i] is 0x20 or 0x09 or 0x0A or 0x0D)
        {
            i++;
        }
    }

    private static string? ReadJsonString(byte[] bytes, ref int i)
    {
        if (i >= bytes.Length || bytes[i] != (byte)'"')
        {
            return null;
        }

        int start = i;
        i++;
        bool escaped = false;
        while (i < bytes.Length)
        {
            byte b = bytes[i];
            if (b == (byte)'"')
            {
                i++;
                if (escaped)
                {
                    try
                    {
                        return JsonSerializer.Deserialize<string>(bytes.AsSpan(start, i - start));
                    }
                    catch (JsonException)
                    {
                        return null;
                    }
                }
                return Encoding.UTF8.GetString(bytes, start + 1, i - start - 2);
            }
            if (b == (byte)'\\')
            {
                escaped = true;
                i++;
                if (i >= bytes.Length)
                {
                    return null;
                }
            }
            i++;
        }

        return null;
    }

    private static bool SkipJsonValue(byte[] bytes, ref int i)
    {
        SkipWhitespace(bytes, ref i);
        if (i >= bytes.Length)
        {
            return false;
        }

        byte b = bytes[i];
        if (b == (byte)'"')
        {
            return ReadJsonString(bytes, ref i) is not null;
        }

        if (b is (byte)'{' or (byte)'[')
        {
            byte open = b;
            byte close = b == (byte)'{' ? (byte)'}' : (byte)']';
            i++;
            int depth = 1;
            while (i < bytes.Length && depth > 0)
            {
                byte cur = bytes[i];
                if (cur == (byte)'"')
                {
                    if (ReadJsonString(bytes, ref i) is null)
                    {
                        return false;
                    }
                    continue;
                }
                if (cur == open)
                {
                    depth++;
                }
                else if (cur == close)
                {
                    depth--;
                }
                i++;
            }
            return depth == 0;
        }

        int start = i;
        while (i < bytes.Length && bytes[i] is not ((byte)',' or (byte)'}' or (byte)']' or 0x20 or 0x09 or 0x0A or 0x0D))
        {
            i++;
        }
        return i > start;
    }
}

/// <summary>
/// Regex-free command DSL tokenizer delegating authoritative parsing to Rust
/// <c>cpt_parse_dsl_platform</c> via <see cref="CoreFfiClient"/>.
/// SECURITY CONTRACT: parsed actions are NOT safety-reviewed; callers MUST pass
/// every <see cref="AirCue.Core.Domain.Action"/> through <see cref="CoreFfiClient.Review"/>
/// (after hotkey translation) before execution.
/// </summary>
public static class CommandTokenizer
{
    /// <summary>Parses a JSON, array, or line-oriented action/drawing/speech DSL string via Rust core.</summary>
    public static IReadOnlyList<DecodedCommand> Parse(
        string raw,
        PlatformMode? platform = null,
        CoreFfiClient? ffiClient = null)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            throw new ModelFormatError("指令内容为空。");
        }

        string cleaned = StripOuterCodeFence(raw);
        if (string.IsNullOrWhiteSpace(cleaned))
        {
            throw new ModelFormatError("指令内容为空。");
        }

        CoreFfiClient client = ffiClient ?? CoreFfiClient.Shared;
        CoreDslResult result = client.ParseDsl(cleaned, platform);
        if (result.Invalid || !string.IsNullOrEmpty(result.Error))
        {
            throw new ModelFormatError(result.Error ?? "指令格式无效。");
        }
        if (result.Commands.Count == 0)
        {
            throw new ModelFormatError("未解析出有效指令。");
        }

        return result.Commands;
    }

    /// <summary>
    /// Regex-free helper that removes a single wrapping Markdown code fence (<c>```...```</c>)
    /// while preserving inner content verbatim.
    /// </summary>
    public static string StripOuterCodeFence(string raw)
    {
        string trimmed = TextRedaction.Trimmed(raw);
        if (!trimmed.StartsWith("```", StringComparison.Ordinal))
        {
            return trimmed;
        }

        int firstNewline = trimmed.IndexOf('\n');
        if (firstNewline < 0)
        {
            return trimmed;
        }

        int closingFence = trimmed.LastIndexOf("```", StringComparison.Ordinal);
        if (closingFence <= firstNewline)
        {
            return trimmed;
        }

        string tail = trimmed[(closingFence + 3)..];
        if (!string.IsNullOrWhiteSpace(tail))
        {
            return trimmed;
        }

        return TextRedaction.Trimmed(trimmed[(firstNewline + 1)..closingFence]);
    }

    /// <summary>
    /// Regex-free bounded line splitter trimming empty lines and optional <c>//</c> or <c>#</c> comment lines.
    /// </summary>
    public static IReadOnlyList<string> ScanNonEmptyLines(string raw, int maxLines = 256)
    {
        var lines = new List<string>();
        if (string.IsNullOrEmpty(raw) || maxLines <= 0)
        {
            return lines;
        }

        ReadOnlySpan<char> remaining = raw.AsSpan();
        while (!remaining.IsEmpty && lines.Count < maxLines)
        {
            int idx = remaining.IndexOfAny('\n', '\r');
            ReadOnlySpan<char> segment;
            if (idx < 0)
            {
                segment = remaining;
                remaining = ReadOnlySpan<char>.Empty;
            }
            else
            {
                segment = remaining[..idx];
                remaining = remaining[(idx + 1)..];
            }

            ReadOnlySpan<char> trimmed = segment.Trim();
            if (trimmed.IsEmpty || trimmed.StartsWith("//") || trimmed.StartsWith("#"))
            {
                continue;
            }
            lines.Add(trimmed.ToString());
        }

        return lines;
    }

    /// <summary>
    /// Regex-free scanner extracting balanced top-level JSON objects from mixed text.
    /// </summary>
    public static IReadOnlyList<string> ExtractTopLevelJsonObjects(string raw, int maxObjects = 32)
    {
        var objects = new List<string>();
        if (string.IsNullOrEmpty(raw) || maxObjects <= 0)
        {
            return objects;
        }

        int i = 0;
        while (i < raw.Length && objects.Count < maxObjects)
        {
            int start = raw.IndexOf('{', i);
            if (start < 0)
            {
                break;
            }

            int depth = 0;
            bool inString = false;
            bool escaped = false;
            int pos = start;
            while (pos < raw.Length)
            {
                char ch = raw[pos];
                if (inString)
                {
                    if (escaped)
                    {
                        escaped = false;
                    }
                    else if (ch == '\\')
                    {
                        escaped = true;
                    }
                    else if (ch == '"')
                    {
                        inString = false;
                    }
                }
                else
                {
                    if (ch == '"')
                    {
                        inString = true;
                    }
                    else if (ch == '{')
                    {
                        depth++;
                    }
                    else if (ch == '}')
                    {
                        depth--;
                        if (depth == 0)
                        {
                            objects.Add(raw[start..(pos + 1)]);
                            i = pos + 1;
                            break;
                        }
                    }
                }
                pos++;
            }

            if (depth != 0)
            {
                break;
            }
        }

        return objects;
    }
}
