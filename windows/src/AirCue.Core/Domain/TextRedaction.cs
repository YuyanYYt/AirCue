using System.Text;

namespace AirCue.Core.Domain;

/// <summary>
/// Non-regex, linear-time string trimming, secret redaction, and compaction helpers
/// mirroring <c>Sources/Domain.swift</c> (<c>String.trimmed</c>, <c>String.redacted</c>, <c>String.compact</c>).
/// </summary>
public static class TextRedaction
{
    /// <summary>Placeholder substituted for redacted secrets.</summary>
    public const string Placeholder = "［已隐藏］";

    private static readonly string[] KeyWordsAscii =
    [
        "api_key",
        "api-key",
        "api key",
        "apikey",
        "access_token",
        "refresh_token",
        "id_token",
        "client_secret",
        "secret",
        "password",
        "passwd",
        "token",
        "auth",
        "cookie",
    ];

    private static readonly string[] KeyWordsExact =
    [
        "密码",
        "验证码",
    ];

    /// <summary>Trims leading and trailing Unicode whitespace.</summary>
    public static string Trimmed(string? value) => string.IsNullOrEmpty(value) ? string.Empty : value.Trim();

    /// <summary>
    /// Redacts <c>sk-*</c>, <c>ark-*</c>, <c>bearer &lt;val&gt;</c>, and key/value credentials
    /// using the same linear-time scanner semantics as macOS v0.6.4.
    /// </summary>
    public static string Redact(string? input)
    {
        if (string.IsNullOrEmpty(input))
        {
            return string.Empty;
        }

        // 0. PEM private key blocks (bounded linear scan)
        input = RedactPemPrivateKeys(input);

        // Operate on Unicode scalar values (Rune) to stay faithful to Swift unicodeScalars.
        var runes = input.EnumerateRunes().ToArray();
        int n = runes.Length;
        var output = new StringBuilder(input.Length);
        int i = 0;

        while (i < n)
        {
            // 1. sk-... / ark-... (>= 8 body chars after prefix)
            if (IsWordBoundaryBefore(runes, i))
            {
                int prefixLen = MatchAsciiCaseInsensitive(runes, i, "sk-") ? 3
                    : MatchAsciiCaseInsensitive(runes, i, "ark-") ? 4
                    : 0;
                if (prefixLen > 0)
                {
                    int j = i + prefixLen;
                    while (j < n && IsTokenBodyChar(runes[j]))
                    {
                        j++;
                    }
                    if (j - (i + prefixLen) >= 8)
                    {
                        output.Append(Placeholder);
                        i = j;
                        continue;
                    }
                }
            }

            // 2. bearer <non-whitespace>
            if (IsWordBoundaryBefore(runes, i) && MatchAsciiCaseInsensitive(runes, i, "bearer"))
            {
                int j = i + 6;
                if (j < n && Rune.IsWhiteSpace(runes[j]))
                {
                    while (j < n && Rune.IsWhiteSpace(runes[j]))
                    {
                        j++;
                    }
                    int valStart = j;
                    while (j < n && !Rune.IsWhiteSpace(runes[j]))
                    {
                        j++;
                    }
                    if (j > valStart)
                    {
                        output.Append(Placeholder);
                        i = j;
                        continue;
                    }
                }
            }

            // 3. (api_key|api-key|api key|apikey|password|token|密码|验证码) [:|=|：] <non-whitespace>
            int matchedKeyLen = 0;
            if (IsWordBoundaryBefore(runes, i))
            {
                foreach (string kw in KeyWordsAscii)
                {
                    if (MatchAsciiCaseInsensitive(runes, i, kw))
                    {
                        matchedKeyLen = kw.Length;
                        break;
                    }
                }
                if (matchedKeyLen == 0)
                {
                    foreach (string kw in KeyWordsExact)
                    {
                        if (MatchExact(runes, i, kw))
                        {
                            matchedKeyLen = kw.Length;
                            break;
                        }
                    }
                }
            }

            if (matchedKeyLen > 0)
            {
                int j = i + matchedKeyLen;
                while (j < n && IsSpaceOrTab(runes[j]))
                {
                    j++;
                }
                if (j < n && runes[j].Value is ':' or '=' or '：')
                {
                    j++;
                    while (j < n && IsSpaceOrTab(runes[j]))
                    {
                        j++;
                    }
                    int valStart = j;
                    while (j < n && !Rune.IsWhiteSpace(runes[j]))
                    {
                        j++;
                    }
                    if (j > valStart)
                    {
                        output.Append(Placeholder);
                        i = j;
                        continue;
                    }
                }
            }

            output.Append(runes[i].ToString());
            i++;
        }

        return output.ToString();
    }

    /// <summary>Collapses whitespace runs to single spaces and truncates to <paramref name="maxChars"/> characters.</summary>
    public static string Compact(string? input, int maxChars = 120)
    {
        if (string.IsNullOrEmpty(input) || maxChars <= 0)
        {
            return string.Empty;
        }

        var parts = input.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        string joined = string.Join(' ', parts);
        return TruncateCharacters(joined, maxChars);
    }

    /// <summary>Truncates a string to at most <paramref name="maxChars"/> Unicode scalars without splitting surrogate pairs.</summary>
    public static string TruncateCharacters(string value, int maxChars)
    {
        if (string.IsNullOrEmpty(value) || maxChars <= 0)
        {
            return string.Empty;
        }

        int count = 0;
        var sb = new StringBuilder(Math.Min(value.Length, maxChars));
        foreach (var rune in value.EnumerateRunes())
        {
            if (count >= maxChars)
            {
                break;
            }
            sb.Append(rune.ToString());
            count++;
        }
        return sb.ToString();
    }

    private static string RedactPemPrivateKeys(string input)
    {
        const string beginPrefix = "-----BEGIN ";
        const string privateKeyTag = "PRIVATE KEY-----";
        const string endPrefix = "-----END ";

        int firstIdx = input.IndexOf(beginPrefix, StringComparison.OrdinalIgnoreCase);
        if (firstIdx < 0)
        {
            return input;
        }

        var sb = new StringBuilder(input.Length);
        int cursor = 0;
        while (cursor < input.Length)
        {
            int start = input.IndexOf(beginPrefix, cursor, StringComparison.OrdinalIgnoreCase);
            if (start < 0)
            {
                sb.Append(input, cursor, input.Length - cursor);
                break;
            }
            int headerEnd = input.IndexOf(privateKeyTag, start + beginPrefix.Length, StringComparison.OrdinalIgnoreCase);
            int lineBreak = input.IndexOf('\n', start + beginPrefix.Length);
            if (headerEnd < 0 || (lineBreak >= 0 && headerEnd > lineBreak))
            {
                sb.Append(input, cursor, start + beginPrefix.Length - cursor);
                cursor = start + beginPrefix.Length;
                continue;
            }
            sb.Append(input, cursor, start - cursor);
            int bodyStart = headerEnd + privateKeyTag.Length;
            int endMarker = input.IndexOf(endPrefix, bodyStart, StringComparison.OrdinalIgnoreCase);
            if (endMarker >= 0)
            {
                int endClose = input.IndexOf(privateKeyTag, endMarker + endPrefix.Length, StringComparison.OrdinalIgnoreCase);
                if (endClose >= 0)
                {
                    sb.Append(Placeholder);
                    cursor = endClose + privateKeyTag.Length;
                    continue;
                }
            }
            sb.Append(Placeholder);
            break;
        }
        return sb.ToString();
    }

    private static bool IsIdentChar(Rune r)
    {
        int v = r.Value;
        return (v >= 'a' && v <= 'z')
            || (v >= 'A' && v <= 'Z')
            || (v >= '0' && v <= '9')
            || v == '_'
            || v == '-';
    }

    private static bool IsTokenBodyChar(Rune r) => IsIdentChar(r) || r.Value == '.';

    private static bool IsSpaceOrTab(Rune r) => r.Value is ' ' or '\t';

    private static bool IsWordBoundaryBefore(Rune[] runes, int idx) => idx == 0 || !IsIdentChar(runes[idx - 1]);

    private static bool MatchAsciiCaseInsensitive(Rune[] runes, int idx, string target)
    {
        if (idx + target.Length > runes.Length)
        {
            return false;
        }
        for (int k = 0; k < target.Length; k++)
        {
            int a = runes[idx + k].Value;
            int la = (a >= 'A' && a <= 'Z') ? a + 32 : a;
            if (la != target[k])
            {
                return false;
            }
        }
        return true;
    }

    private static bool MatchExact(Rune[] runes, int idx, string target)
    {
        if (idx + target.Length > runes.Length)
        {
            return false;
        }
        for (int k = 0; k < target.Length; k++)
        {
            if (runes[idx + k].Value != target[k])
            {
                return false;
            }
        }
        return true;
    }
}
