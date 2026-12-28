using System.Globalization;
using System.Text;
using AirCue.Core.Domain;
using AirCue.Core.Live;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Routing;

/// <summary>
/// Safe local fast-path for focused literal dictation and unambiguous unique named UIA controls
/// mirroring macOS <c>LocalActionPlanner</c>. Never intercepts visual grid/ordinal ranks or
/// section-qualified labels.
/// </summary>
public static class LocalActionPlanner
{
    private static readonly string[] DictationLeads = ["然后", "接着", "再", "请", "帮我"];
    private static readonly string[] DictationVerbs = ["原样输入", "输入文字", "写入文字"];
    private static readonly string[] MultiStepMarkers = ["然后", "接着", "并且", "并按", "再按", "再点", "后按", "帮我", "。", "，", ",", ";", "；"];

    /// <summary>Returns a direct text action if <paramref name="goal"/> is unambiguous literal dictation into a focused editor.</summary>
    public static CoreAction? PlanDictation(string? goal, Observation frame)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (!frame.Accessibility.FocusedRole.IsEditableInput()
            || frame.Accessibility.FocusedFrame is not ScreenRect field
            || field.Intersect(frame.Bounds).IsEmpty)
        {
            return null;
        }

        string? text = ExtractDictatedText(goal);
        return text is null ? null : new CoreAction { Kind = ActionKind.Text, Text = text };
    }

    /// <summary>Extracts literal text payload from an explicit dictation utterance.</summary>
    public static string? ExtractDictatedText(string? goal)
    {
        if (string.IsNullOrWhiteSpace(goal))
        {
            return null;
        }

        string phrase = TextRedaction.Trimmed(SpokenPrefix.Clean(goal));
        foreach (string lead in DictationLeads)
        {
            if (phrase.StartsWith(lead, StringComparison.Ordinal))
            {
                phrase = TextRedaction.Trimmed(phrase[lead.Length..]);
            }
        }

        string? verb = DictationVerbs.FirstOrDefault(v => phrase.StartsWith(v, StringComparison.Ordinal));
        if (verb is null)
        {
            return null;
        }

        string text = TextRedaction.Trimmed(phrase[verb.Length..]);
        if (text.Length > 0 && (text[0] is '：' or ':'))
        {
            text = TextRedaction.Trimmed(text[1..]);
        }
        if (text.Length == 0 || text.Contains('\n') || text.Contains('\r'))
        {
            return null;
        }

        char? expectedClose = text[0] switch
        {
            '“' => '”',
            '「' => '」',
            '『' => '』',
            '‘' => '’',
            '"' => '"',
            _ => null,
        };
        if (expectedClose.HasValue)
        {
            int closeIdx = text.IndexOf(expectedClose.Value, 1);
            if (closeIdx < 0)
            {
                return null;
            }
            string trailing = text[(closeIdx + 1)..];
            if (!trailing.All(static c => char.IsWhiteSpace(c) || c is '。' or '！' or '!'))
            {
                return null;
            }
            string inner = text[1..closeIdx];
            return TextRedaction.Trimmed(inner).Length == 0 ? null : inner;
        }

        if (string.Equals(verb, "原样输入", StringComparison.Ordinal))
        {
            return text;
        }

        if (MultiStepMarkers.Any(m => text.Contains(m, StringComparison.Ordinal))
            || SpeechCommands.IsInstruction(text))
        {
            return null;
        }
        return text;
    }

    /// <summary>Matches a single unambiguous pressable accessibility control by exact label (tolerating ellipsis and count badges).</summary>
    public static AccessibilityItem? FindNamedControl(string? goal, Observation frame)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (frame.Accessibility.Items.Count == 0)
        {
            return null;
        }

        var target = ClickRequest.NamedTarget(goal);
        if (!target.HasValue)
        {
            return null;
        }

        string targetKey = NormalizeKey(target.Value.Name);
        if (targetKey.Length == 0)
        {
            return null;
        }

        ScreenRect visible = target.Value.Region.SubrectOf(frame.EffectiveWindowBounds).Intersect(frame.Bounds);
        AccessibilityItem? unique = null;
        foreach (AccessibilityItem item in frame.Accessibility.Items)
        {
            if (!item.CanPress || item.WindowControl || !IsPressableRole(item.Role) || !visible.Contains(item.Frame.Center))
            {
                continue;
            }
            if (LabelMatches(item.Label, targetKey))
            {
                if (unique is not null)
                {
                    return null;
                }
                unique = item;
            }
        }
        return unique;
    }

    /// <summary>Compares a control label against a normalized key (allowing trailing ellipsis or parenthesized count badges).</summary>
    public static bool LabelMatches(string rawLabel, string targetKey)
    {
        string value = NormalizeKey(rawLabel);
        if (string.Equals(value, targetKey, StringComparison.Ordinal))
        {
            return true;
        }
        foreach (string dots in new[] { "…", "..." })
        {
            if (value.EndsWith(dots, StringComparison.Ordinal)
                && string.Equals(value[..^dots.Length], targetKey, StringComparison.Ordinal))
            {
                return true;
            }
        }
        if (value.Length > 2 && (value[^1] is ')' or '）'))
        {
            int open = value.LastIndexOfAny(['(', '（']);
            if (open > 0 && string.Equals(value[..open], targetKey, StringComparison.Ordinal))
            {
                ReadOnlySpan<char> count = value.AsSpan(open + 1, value.Length - open - 2);
                if (!count.IsEmpty && AllDigits(count))
                {
                    return true;
                }
            }
        }
        return false;
    }

    /// <summary>Delegates arithmetic completion verification to the regex-free <see cref="ArithmeticVerificationGuard"/>.</summary>
    public static ArithmeticVerdict VerifyArithmetic(string goal, string evidence, string summary) =>
        ArithmeticVerificationGuard.Verify(goal, evidence, summary);

    private static bool IsPressableRole(ControlRole role) => role is
        ControlRole.Button or ControlRole.Tab or ControlRole.RadioButton or ControlRole.Link
        or ControlRole.CheckBox or ControlRole.Switch or ControlRole.MenuItem
        or ControlRole.MenuButton or ControlRole.PopUpButton;

    private static string NormalizeKey(string text)
    {
        var sb = new StringBuilder(text.Length);
        foreach (char c in text)
        {
            if (char.IsWhiteSpace(c))
            {
                continue;
            }
            char folded = c is >= '\uFF01' and <= '\uFF5E' ? (char)(c - 0xFEE0) : c;
            sb.Append(char.ToLowerInvariant(folded));
        }
        return sb.ToString();
    }

    private static bool AllDigits(ReadOnlySpan<char> span)
    {
        foreach (char c in span)
        {
            if (!char.IsDigit(c)) return false;
        }
        return true;
    }
}

/// <summary>Verdict classification returned by <see cref="ArithmeticVerificationGuard"/>.</summary>
public enum ArithmeticVerdictKind
{
    /// <summary>Goal is not a single deterministic arithmetic request.</summary>
    NotApplicable,
    /// <summary>Expression and claimed result match deterministic evaluation.</summary>
    Verified,
    /// <summary>Operand mismatch, missing result, or numeric contradiction detected.</summary>
    Mismatch,
}

/// <summary>Result returned by <see cref="ArithmeticVerificationGuard.Verify"/>.</summary>
public sealed record ArithmeticVerdict(
    ArithmeticVerdictKind Kind,
    string ExpectedExpression = "",
    double ExpectedValue = 0.0,
    string Reason = "")
{
    /// <summary>Non-applicable verdict.</summary>
    public static ArithmeticVerdict NotApplicable { get; } = new(ArithmeticVerdictKind.NotApplicable);
}

/// <summary>Parsed canonical arithmetic expression.</summary>
public sealed record ParsedArithmeticExpression(
    string Canonical,
    IReadOnlyList<double> Operands,
    IReadOnlyList<char> Operators,
    double Value);

/// <summary>
/// Regex-free deterministic local arithmetic verifier mirroring macOS
/// <c>ArithmeticVerificationGuard</c> in <c>Sources/KeyboardInputGuard.swift</c>.
/// Cross-checks user goal expression, screen evidence expression, and final claimed result.
/// </summary>
public static class ArithmeticVerificationGuard
{
    private const string ChineseNumeralChars = "零〇一二两三四五六七八九十百千万亿点负";

    private static readonly string[] RangePatterns = ["一直加到", "一直乘到", "一直减到", "以此类推", "等等", "……", "..."];
    private static readonly string[] PostMathActions = ["最后关闭", "关闭计算器", "填入备忘录", "发给", "发送给", "保存为", "导出为"];
    private static readonly string[] ExplicitMathMarkers =
    [
        "计算", "算一下", "算一算", "帮我算", "给我算", "算得", "求值", "等于多少", "是多少",
        "乘以", "乘上", "相乘", "除以", "去除以", "加上", "减去",
        "×", "✕", "✖", "÷", "calculate", "compute", "multiplied by", "divided by",
    ];
    private static readonly string[] UnitRangeSuffixes =
    [
        "集", "页", "元", "块", "人", "条", "个", "天", "月", "日", "号", "章", "节", "话",
        "秒", "分", "小时", "岁", "kg", "g", "gb", "mb", "tb", "px", "cm", "mm",
    ];

    /// <summary>Verifies an arithmetic completion claim against deterministic evaluation.</summary>
    public static ArithmeticVerdict Verify(string? goal, string? evidence, string? summary)
    {
        string safeGoal = goal ?? string.Empty;
        string safeEvidence = evidence ?? string.Empty;
        string safeSummary = summary ?? string.Empty;

        if (!HasArithmeticIntent(safeGoal))
        {
            return ArithmeticVerdict.NotApplicable;
        }

        ParsedArithmeticExpression? target = ExtractSingleGoalExpression(safeGoal);
        if (target is null)
        {
            return ArithmeticVerdict.NotApplicable;
        }

        ParsedArithmeticExpression? screenExpr = ExtractExpression(safeEvidence);
        if (screenExpr is not null && !SameExpression(target, screenExpr))
        {
            return new ArithmeticVerdict(
                ArithmeticVerdictKind.Mismatch,
                target.Canonical,
                target.Value,
                $"屏幕核验算式（{screenExpr.Canonical}）与用户目标算式（{target.Canonical}）不一致（当前目标应为 {target.Canonical} = {FormatNumber(target.Value)}）。请清除后重新输入正确算式并核实结果。");
        }

        double? summaryResult = ExtractClaimedResult(safeSummary, target);
        double? evidenceResult = ExtractClaimedResult(safeEvidence, target);
        double? claimed = summaryResult ?? evidenceResult;
        if (!claimed.HasValue)
        {
            return new ArithmeticVerdict(
                ArithmeticVerdictKind.Mismatch,
                target.Canonical,
                target.Value,
                $"未能从最终回复或画面证据中核实「{target.Canonical}」的有效数值结果，无法确认完成。");
        }

        if (!ValuesMatch(target.Value, claimed.Value))
        {
            return new ArithmeticVerdict(
                ArithmeticVerdictKind.Mismatch,
                target.Canonical,
                target.Value,
                $"算式「{target.Canonical}」的核验结果不匹配：报告值为 {FormatNumber(claimed.Value)}，而确定性核验值应为 {FormatNumber(target.Value)}。");
        }

        if (summaryResult.HasValue && evidenceResult.HasValue && !ValuesMatch(summaryResult.Value, evidenceResult.Value))
        {
            return new ArithmeticVerdict(
                ArithmeticVerdictKind.Mismatch,
                target.Canonical,
                target.Value,
                $"最终回复数值（{FormatNumber(summaryResult.Value)}）与画面证据数值（{FormatNumber(evidenceResult.Value)}）不一致。");
        }

        return new ArithmeticVerdict(ArithmeticVerdictKind.Verified, target.Canonical, target.Value);
    }

    /// <summary>Extracts the longest valid arithmetic expression found in <paramref name="raw"/>.</summary>
    public static ParsedArithmeticExpression? ExtractExpression(string? raw)
    {
        List<ParsedArithmeticExpression> all = ExtractAllExpressions(raw ?? string.Empty);
        return all.Count == 0 ? null : all.OrderByDescending(static e => e.Operands.Count).First();
    }

    /// <summary>Formats a numeric value cleanly with up to 6 fractional digits.</summary>
    public static string FormatNumber(double value)
    {
        if (!double.IsFinite(value))
        {
            return value.ToString(CultureInfo.InvariantCulture);
        }
        double rounded = Math.Round(value);
        if (Math.Abs(value - rounded) < 1e-9 && Math.Abs(rounded) < 1e15)
        {
            return ((long)rounded).ToString(CultureInfo.InvariantCulture);
        }
        return value.ToString("0.######", CultureInfo.InvariantCulture);
    }

    /// <summary>Parses a Chinese spoken number (supports 零/〇/一/二/两..九, 十/百/千/万/亿, 点, 负).</summary>
    public static double? ParseChineseNumber(string raw)
    {
        string s = TextRedaction.Trimmed(raw);
        if (s.Length == 0)
        {
            return null;
        }
        bool negative = false;
        if (s.StartsWith('负'))
        {
            negative = true;
            s = s[1..];
        }
        if (s.Length == 0)
        {
            return null;
        }

        string[] parts = s.Split('点', StringSplitOptions.None);
        if (parts.Length > 2 || parts[0].Length == 0)
        {
            return null;
        }

        string intPart = parts[0];
        bool hasUnit = intPart.Any(static c => c is '十' or '百' or '千' or '万' or '亿');
        double intVal;
        if (!hasUnit)
        {
            double acc = 0;
            foreach (char c in intPart)
            {
                int d = CnDigit(c);
                if (d < 0) return null;
                acc = acc * 10 + d;
            }
            intVal = acc;
        }
        else
        {
            double total = 0;
            double section = 0;
            double? currentDigit = null;
            double lastSmall = 0;
            double lastBig = 0;
            bool sawZero = false;
            foreach (char c in intPart)
            {
                int d = CnDigit(c);
                if (d >= 0)
                {
                    if (d == 0)
                    {
                        sawZero = true;
                        currentDigit = null;
                    }
                    else
                    {
                        currentDigit = d;
                    }
                }
                else if (c is '十' or '百' or '千')
                {
                    double u = c == '十' ? 10 : c == '百' ? 100 : 1000;
                    double mult = (!currentDigit.HasValue && u == 10) ? 1.0 : (currentDigit ?? 1.0);
                    section += mult * u;
                    currentDigit = null;
                    lastSmall = u;
                    sawZero = false;
                }
                else if (c is '万' or '亿')
                {
                    double bu = c == '万' ? 10_000 : 100_000_000;
                    if (currentDigit.HasValue)
                    {
                        section += currentDigit.Value;
                        currentDigit = null;
                    }
                    total += (section == 0 ? 1 : section) * bu;
                    section = 0;
                    lastSmall = 0;
                    lastBig = bu;
                    sawZero = false;
                }
                else
                {
                    return null;
                }
            }
            if (currentDigit.HasValue)
            {
                double d = currentDigit.Value;
                if (!sawZero && d > 0 && lastSmall is >= 100 and <= 1000 && intPart.Length >= 3)
                {
                    section += d * (lastSmall / 10.0);
                }
                else if (!sawZero && d > 0 && lastSmall == 0 && lastBig >= 10_000 && intPart.Length >= 3)
                {
                    section += d * (lastBig / 10.0);
                }
                else
                {
                    section += d;
                }
            }
            intVal = total + section;
        }

        double result = intVal;
        if (parts.Length == 2)
        {
            string frac = parts[1];
            if (frac.Length == 0) return null;
            double place = 0.1;
            foreach (char c in frac)
            {
                int d = CnDigit(c);
                if (d < 0) return null;
                result += d * place;
                place *= 0.1;
            }
        }
        return negative ? -result : result;
    }

    private static bool HasArithmeticIntent(string rawGoal)
    {
        string trimmed = TextRedaction.Trimmed(rawGoal);
        if (trimmed.Length == 0)
        {
            return false;
        }
        if (RangePatterns.Any(p => trimmed.Contains(p, StringComparison.Ordinal))
            || PostMathActions.Any(p => trimmed.Contains(p, StringComparison.Ordinal)))
        {
            return false;
        }

        string lower = trimmed.ToLowerInvariant();
        if (lower.Contains("http://", StringComparison.Ordinal)
            || lower.Contains("https://", StringComparison.Ordinal)
            || lower.Contains("www.", StringComparison.Ordinal))
        {
            return false;
        }
        if (ContainsUnitRange(lower) || ContainsTimeRange(trimmed) || ContainsPhoneOrCidrOrVersion(lower))
        {
            return false;
        }

        if (ExplicitMathMarkers.Any(m => lower.Contains(m, StringComparison.Ordinal)))
        {
            return true;
        }
        if (!string.Equals(ReplaceContextualChineseOps(trimmed), trimmed, StringComparison.Ordinal))
        {
            return true;
        }

        string stripped = trimmed;
        foreach (string filler in new[] { "请", "帮我", "给我", "用计算器", "在计算器里", "算", "一下", "等于", "？", "?", "。", "." })
        {
            stripped = stripped.Replace(filler, string.Empty, StringComparison.Ordinal);
        }
        stripped = string.Concat(stripped.Where(static c => !char.IsWhiteSpace(c)));
        if (stripped.Length < 3)
        {
            return false;
        }

        int mathChars = stripped.Count(static c => "0123456789+-*/().%=,".Contains(c) || ChineseNumeralChars.Contains(c));
        return (double)mathChars / stripped.Length >= 0.85;
    }

    private static ParsedArithmeticExpression? ExtractSingleGoalExpression(string raw)
    {
        List<ParsedArithmeticExpression> all = ExtractAllExpressions(raw);
        return all.Count == 1 ? all[0] : null;
    }

    private static List<ParsedArithmeticExpression> ExtractAllExpressions(string raw)
    {
        if (RangePatterns.Any(p => raw.Contains(p, StringComparison.Ordinal)))
        {
            return [];
        }

        string normalized = NormalizeMathText(raw);
        List<MathToken> tokens = Tokenize(normalized, allowChineseWords: true);
        var results = new List<ParsedArithmeticExpression>();
        int i = 0;
        while (i < tokens.Count)
        {
            if (tokens[i].Kind == MathTokenKind.Separator)
            {
                i++;
                continue;
            }
            int j = i;
            while (j < tokens.Count && tokens[j].Kind != MathTokenKind.Separator)
            {
                j++;
            }
            ParsedArithmeticExpression? best = EvaluateBestSubsequence(tokens, i, j);
            if (best is not null)
            {
                results.Add(best);
            }
            i = j + 1;
        }
        return results;
    }

    private static double? ExtractClaimedResult(string text, ParsedArithmeticExpression target)
    {
        if (string.IsNullOrWhiteSpace(text))
        {
            return null;
        }
        string cleaned = StripThousandSeparators(text)
            .Replace("＝", "=", StringComparison.Ordinal)
            .Replace("等于", "=", StringComparison.Ordinal);

        // Prefer value immediately following '=' if present.
        int eqIdx = cleaned.LastIndexOf('=');
        if (eqIdx >= 0 && eqIdx + 1 < cleaned.Length)
        {
            double? afterEq = ReadLeadingNumber(cleaned[(eqIdx + 1)..]);
            if (afterEq.HasValue)
            {
                return afterEq.Value;
            }
        }

        List<MathToken> tokens = Tokenize(NormalizeMathText(cleaned), allowChineseWords: false);
        var numbers = tokens.Where(static t => t.Kind == MathTokenKind.Number).Select(static t => t.Number).ToList();
        if (numbers.Count == 0)
        {
            return null;
        }

        // Ignore operands of the target expression when looking for a standalone result.
        double? lastNonOperand = null;
        foreach (double n in numbers)
        {
            if (!target.Operands.Any(op => ValuesMatch(op, n)))
            {
                lastNonOperand = n;
            }
        }
        return lastNonOperand ?? numbers[^1];
    }

    private static double? ReadLeadingNumber(string slice)
    {
        int i = 0;
        while (i < slice.Length && char.IsWhiteSpace(slice[i])) i++;
        if (i >= slice.Length) return null;

        int start = i;
        if (slice[i] is '-' or '−') i++;
        bool anyDigit = false;
        bool dotSeen = false;
        while (i < slice.Length)
        {
            char c = slice[i];
            if (char.IsAsciiDigit(c))
            {
                anyDigit = true;
                i++;
            }
            else if (c == '.' && !dotSeen && i + 1 < slice.Length && char.IsAsciiDigit(slice[i + 1]))
            {
                dotSeen = true;
                i++;
            }
            else
            {
                break;
            }
        }
        if (!anyDigit) return null;
        string numStr = slice[start..i].Replace('−', '-');
        return double.TryParse(numStr, NumberStyles.Float, CultureInfo.InvariantCulture, out double val) && double.IsFinite(val)
            ? val
            : null;
    }

    private static bool SameExpression(ParsedArithmeticExpression a, ParsedArithmeticExpression b)
    {
        if (a.Operators.Count != b.Operators.Count || a.Operands.Count != b.Operands.Count)
        {
            return false;
        }
        if (!a.Operators.SequenceEqual(b.Operators))
        {
            return false;
        }
        for (int i = 0; i < a.Operands.Count; i++)
        {
            if (!ValuesMatch(a.Operands[i], b.Operands[i]))
            {
                return false;
            }
        }
        return ValuesMatch(a.Value, b.Value);
    }

    private static bool ValuesMatch(double expected, double actual)
    {
        double tol = Math.Max(1e-6, Math.Abs(expected) * 1e-6);
        return Math.Abs(expected - actual) <= tol;
    }

    private static string NormalizeMathText(string raw)
    {
        string s = StripThousandSeparators(raw)
            .Replace("（", "(", StringComparison.Ordinal)
            .Replace("）", ")", StringComparison.Ordinal)
            .Replace("＋", "+", StringComparison.Ordinal)
            .Replace("－", "-", StringComparison.Ordinal)
            .Replace("−", "-", StringComparison.Ordinal)
            .Replace("—", " ", StringComparison.Ordinal)
            .Replace("×", "*", StringComparison.Ordinal)
            .Replace("✕", "*", StringComparison.Ordinal)
            .Replace("✖", "*", StringComparison.Ordinal)
            .Replace("＊", "*", StringComparison.Ordinal)
            .Replace("÷", "/", StringComparison.Ordinal)
            .Replace("／", "/", StringComparison.Ordinal)
            .Replace("＝", "=", StringComparison.Ordinal);

        (string Key, string Rep)[] words =
        [
            ("去除以", " / "), ("乘以", " * "), ("乘上", " * "), ("相乘", " * "),
            ("除以", " / "), ("加上", " + "), ("减去", " - "), ("等于", " = "),
            (" multiplied by ", " * "), (" divided by ", " / "), (" equals ", " = "),
            (" plus ", " + "), (" minus ", " - "), (" times ", " * "),
        ];
        foreach (var (k, rep) in words)
        {
            s = s.Replace(k, rep, StringComparison.OrdinalIgnoreCase);
        }
        return ReplaceContextualChineseOps(s);
    }

    private static string ReplaceContextualChineseOps(string input)
    {
        static bool IsNumChar(char c) =>
            char.IsAsciiDigit(c) || c is '(' or ')' or '%' || ChineseNumeralChars.Contains(c);

        static char? NearestBefore(string s, int idx)
        {
            for (int k = idx - 1; k >= 0; k--)
            {
                if (!char.IsWhiteSpace(s[k])) return s[k];
            }
            return null;
        }
        static char? NearestAfter(string s, int idx)
        {
            for (int k = idx + 1; k < s.Length; k++)
            {
                if (!char.IsWhiteSpace(s[k])) return s[k];
            }
            return null;
        }

        var sb = new StringBuilder(input.Length + 8);
        for (int i = 0; i < input.Length; i++)
        {
            char c = input[i];
            string? mapped = c switch
            {
                '加' => " + ",
                '减' => " - ",
                '乘' => " * ",
                '除' => " / ",
                _ => null,
            };
            if (mapped is not null)
            {
                char? prev = NearestBefore(input, i);
                char? next = NearestAfter(input, i);
                if (prev.HasValue && next.HasValue && IsNumChar(prev.Value) && IsNumChar(next.Value))
                {
                    sb.Append(mapped);
                    continue;
                }
            }
            sb.Append(c);
        }
        return sb.ToString();
    }

    private static string StripThousandSeparators(string input)
    {
        var sb = new StringBuilder(input.Length);
        for (int i = 0; i < input.Length; i++)
        {
            bool nextThreeDigits = i + 3 < input.Length
                && char.IsAsciiDigit(input[i + 1])
                && char.IsAsciiDigit(input[i + 2])
                && char.IsAsciiDigit(input[i + 3])
                && (i + 4 >= input.Length || !char.IsAsciiDigit(input[i + 4]));
            if (input[i] == ',' && i > 0 && char.IsAsciiDigit(input[i - 1]) && nextThreeDigits)
            {
                continue;
            }
            sb.Append(input[i]);
        }
        return sb.ToString();
    }

    private static List<MathToken> Tokenize(string s, bool allowChineseWords)
    {
        var tokens = new List<MathToken>();
        int i = 0;
        while (i < s.Length)
        {
            char ch = s[i];
            if (char.IsWhiteSpace(ch))
            {
                i++;
                continue;
            }
            if (ch == '%' && tokens.Count > 0 && tokens[^1].Kind == MathTokenKind.Number)
            {
                tokens[^1] = MathToken.FromNumber(tokens[^1].Number / 100.0);
                i++;
                continue;
            }
            if (ch == '=')
            {
                tokens.Add(MathToken.Separator);
                i++;
                continue;
            }
            if (ch == '(') { tokens.Add(MathToken.LParen); i++; continue; }
            if (ch == ')') { tokens.Add(MathToken.RParen); i++; continue; }

            if (ch is '+' or '-' or '*' or '/')
            {
                bool unaryMinus = ch == '-' && (tokens.Count == 0
                    || tokens[^1].Kind is MathTokenKind.Op or MathTokenKind.LParen or MathTokenKind.Separator);
                if (unaryMinus && i + 1 < s.Length && char.IsAsciiDigit(s[i + 1]))
                {
                    double? val = ScanAsciiNumber(s, ref i);
                    if (val.HasValue)
                    {
                        tokens.Add(MathToken.FromNumber(val.Value));
                        continue;
                    }
                }
                tokens.Add(MathToken.FromOp(ch));
                i++;
                continue;
            }

            if (char.IsAsciiDigit(ch))
            {
                double? val = ScanAsciiNumber(s, ref i);
                bool followedByUnit = i < s.Length && char.IsAsciiLetter(s[i]);
                if (val.HasValue && !followedByUnit)
                {
                    tokens.Add(MathToken.FromNumber(val.Value));
                }
                else if (tokens.Count == 0 || tokens[^1].Kind != MathTokenKind.Separator)
                {
                    tokens.Add(MathToken.Separator);
                }
                continue;
            }

            if (ChineseNumeralChars.Contains(ch))
            {
                int start = i;
                while (i < s.Length && ChineseNumeralChars.Contains(s[i])) i++;
                string word = s[start..i];
                bool attachedToCjk = (start > 0 && IsCjkNonNumeral(s[start - 1]))
                    || (i < s.Length && IsCjkNonNumeral(s[i]));
                bool adjacentOp = false;
                if (allowChineseWords && word is not ("点" or "负"))
                {
                    int p = start - 1;
                    while (p >= 0 && char.IsWhiteSpace(s[p])) p--;
                    int q = i;
                    while (q < s.Length && char.IsWhiteSpace(s[q])) q++;
                    adjacentOp = (p >= 0 && "+-*/(".Contains(s[p])) || (q < s.Length && "+-*/=)".Contains(s[q]));
                }
                bool reject = (word.Length == 1 && attachedToCjk && !adjacentOp) || (!allowChineseWords && attachedToCjk);
                double? parsed = reject ? null : ParseChineseNumber(word);
                if (parsed.HasValue)
                {
                    tokens.Add(MathToken.FromNumber(parsed.Value));
                }
                else if (tokens.Count == 0 || tokens[^1].Kind != MathTokenKind.Separator)
                {
                    tokens.Add(MathToken.Separator);
                }
                continue;
            }

            if (tokens.Count == 0 || tokens[^1].Kind != MathTokenKind.Separator)
            {
                tokens.Add(MathToken.Separator);
            }
            i++;
        }
        return tokens;
    }

    private static double? ScanAsciiNumber(string s, ref int i)
    {
        int start = i;
        if (s[i] == '-') i++;
        bool dotSeen = false;
        while (i < s.Length)
        {
            char c = s[i];
            if (char.IsAsciiDigit(c))
            {
                i++;
            }
            else if (c == '.' && !dotSeen && i + 1 < s.Length && char.IsAsciiDigit(s[i + 1]))
            {
                dotSeen = true;
                i++;
            }
            else
            {
                break;
            }
        }
        return double.TryParse(s[start..i], NumberStyles.Float, CultureInfo.InvariantCulture, out double val) && double.IsFinite(val)
            ? val
            : null;
    }

    private static ParsedArithmeticExpression? EvaluateBestSubsequence(List<MathToken> tokens, int segStart, int segEnd)
    {
        ParsedArithmeticExpression? best = null;
        for (int start = segStart; start < segEnd; start++)
        {
            if (tokens[start].Kind is not (MathTokenKind.Number or MathTokenKind.LParen))
            {
                continue;
            }
            for (int end = segEnd; end > start; end--)
            {
                if (tokens[end - 1].Kind is not (MathTokenKind.Number or MathTokenKind.RParen))
                {
                    continue;
                }
                var expr = TryEvaluateSlice(tokens, start, end);
                if (expr is not null && expr.Operators.Count >= 1
                    && (best is null || expr.Operands.Count > best.Operands.Count))
                {
                    best = expr;
                }
            }
        }
        return best;
    }

    private static ParsedArithmeticExpression? TryEvaluateSlice(List<MathToken> tokens, int start, int end)
    {
        int pos = start;
        var operands = new List<double>();
        var operators = new List<char>();

        bool ParseAddSub(out double value)
        {
            if (!ParseMulDiv(out value))
            {
                return false;
            }
            while (pos < end && tokens[pos].Kind == MathTokenKind.Op && tokens[pos].Op is '+' or '-')
            {
                char op = tokens[pos++].Op;
                operators.Add(op);
                if (!ParseMulDiv(out double rhs))
                {
                    return false;
                }
                value = op == '+' ? value + rhs : value - rhs;
            }
            return double.IsFinite(value);
        }

        bool ParseMulDiv(out double value)
        {
            if (!ParsePrimary(out value))
            {
                return false;
            }
            while (pos < end && tokens[pos].Kind == MathTokenKind.Op && tokens[pos].Op is '*' or '/')
            {
                char op = tokens[pos++].Op;
                operators.Add(op);
                if (!ParsePrimary(out double rhs))
                {
                    return false;
                }
                if (op == '/' && Math.Abs(rhs) < 1e-12)
                {
                    return false;
                }
                value = op == '*' ? value * rhs : value / rhs;
            }
            return double.IsFinite(value);
        }

        bool ParsePrimary(out double value)
        {
            value = 0;
            if (pos >= end)
            {
                return false;
            }
            MathToken tok = tokens[pos];
            if (tok.Kind == MathTokenKind.Number)
            {
                pos++;
                operands.Add(tok.Number);
                value = tok.Number;
                return true;
            }
            if (tok.Kind == MathTokenKind.LParen)
            {
                pos++;
                if (!ParseAddSub(out value) || pos >= end || tokens[pos].Kind != MathTokenKind.RParen)
                {
                    return false;
                }
                pos++;
                return true;
            }
            return false;
        }

        if (!ParseAddSub(out double result) || pos != end || operands.Count < 2 || operators.Count == 0)
        {
            return null;
        }

        var canonical = new StringBuilder();
        for (int i = start; i < end; i++)
        {
            MathToken t = tokens[i];
            if (canonical.Length > 0 && (t.Kind == MathTokenKind.Op || tokens[i - 1].Kind == MathTokenKind.Op))
            {
                canonical.Append(' ');
            }
            canonical.Append(t.Kind switch
            {
                MathTokenKind.Number => FormatNumber(t.Number),
                MathTokenKind.Op => t.Op.ToString(),
                MathTokenKind.LParen => "(",
                MathTokenKind.RParen => ")",
                _ => string.Empty,
            });
        }
        return new ParsedArithmeticExpression(canonical.ToString(), operands, operators, result);
    }

    private static bool ContainsUnitRange(string lower)
    {
        for (int i = 0; i < lower.Length; i++)
        {
            if (lower[i] is not ('-' or '~' or '～')) continue;
            int left = i - 1;
            while (left >= 0 && char.IsWhiteSpace(lower[left])) left--;
            int right = i + 1;
            while (right < lower.Length && char.IsWhiteSpace(lower[right])) right++;
            if (left < 0 || !char.IsAsciiDigit(lower[left]) || right >= lower.Length || !char.IsAsciiDigit(lower[right])) continue;
            while (right < lower.Length && char.IsAsciiDigit(lower[right])) right++;
            while (right < lower.Length && char.IsWhiteSpace(lower[right])) right++;
            ReadOnlySpan<char> after = lower.AsSpan(right);
            foreach (string u in UnitRangeSuffixes)
            {
                if (after.StartsWith(u, StringComparison.Ordinal))
                {
                    return true;
                }
            }
        }
        return false;
    }

    private static bool ContainsTimeRange(string s)
    {
        for (int i = 0; i < s.Length; i++)
        {
            if (s[i] is not ('-' or '~' or '～')) continue;
            int l = i - 1;
            while (l >= 0 && char.IsWhiteSpace(s[l])) l--;
            int r = i + 1;
            while (r < s.Length && char.IsWhiteSpace(s[r])) r++;
            if (l >= 3 && s[l - 2] == ':' && char.IsAsciiDigit(s[l]) && char.IsAsciiDigit(s[l - 1])
                && r + 3 < s.Length && char.IsAsciiDigit(s[r]) && (s[r + 1] == ':' || (r + 2 < s.Length && s[r + 2] == ':')))
            {
                return true;
            }
        }
        return false;
    }

    private static bool ContainsPhoneOrCidrOrVersion(string lower)
    {
        int i = 0;
        while (i < lower.Length)
        {
            // Version tag: v1.2(.3)
            if (lower[i] == 'v' && i + 3 < lower.Length && char.IsAsciiDigit(lower[i + 1]) && lower[i + 2] == '.' && char.IsAsciiDigit(lower[i + 3]))
            {
                return true;
            }
            // IPv4/CIDR: d.d.d.d/d
            if (char.IsAsciiDigit(lower[i]))
            {
                int j = i;
                int dots = 0;
                int dashes = 0;
                while (j < lower.Length && (char.IsAsciiDigit(lower[j]) || lower[j] is '.' or '-' or '/'))
                {
                    if (lower[j] == '.') dots++;
                    else if (lower[j] == '-') dashes++;
                    else if (lower[j] == '/' && dots == 3 && j + 1 < lower.Length && char.IsAsciiDigit(lower[j + 1])) return true;
                    j++;
                }
                if (dashes >= 2 && j - i >= 10) return true;
                i = j;
                continue;
            }
            i++;
        }
        return false;
    }

    private static bool IsCjkNonNumeral(char c) =>
        !ChineseNumeralChars.Contains(c) && ((c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF));

    private static int CnDigit(char c) => c switch
    {
        '零' or '〇' => 0, '一' => 1, '二' or '两' => 2, '三' => 3, '四' => 4,
        '五' => 5, '六' => 6, '七' => 7, '八' => 8, '九' => 9,
        _ => -1,
    };

    private enum MathTokenKind { Number, Op, LParen, RParen, Separator }

    private readonly record struct MathToken(MathTokenKind Kind, double Number, char Op)
    {
        public static MathToken LParen => new(MathTokenKind.LParen, 0, '(');
        public static MathToken RParen => new(MathTokenKind.RParen, 0, ')');
        public static MathToken Separator => new(MathTokenKind.Separator, 0, '\0');
        public static MathToken FromNumber(double n) => new(MathTokenKind.Number, n, '\0');
        public static MathToken FromOp(char op) => new(MathTokenKind.Op, 0, op);
    }
}
