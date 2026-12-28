using System.Text;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Routing;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Live;

/// <summary>
/// Pure O(n), regex-free, bounded prefix scanner stripping introductory fillers and
/// step markers from spoken utterances while leaving dictated payloads untouched.
/// Mirrors macOS <c>SpokenPrefix</c> in <c>Sources/SpokenPrefix.swift</c>.
/// </summary>
public static class SpokenPrefix
{
    private const int MaxInputChars = 4000;
    private const string NumChars = "一二三四五六七八九十百零两0123456789０１２３４５６７８９";
    private const string IntroTailPunct = "，,、。；;：:！!";
    private const string NumberDelim = "、，,。．.：:)）";
    private const string FillerDelim = "，,。";
    private const string CourtesyPunct = "，,";
    private const string PrepositionalStops = "，,。；;“「『”」』不别";

    private static readonly string[] OpeningWords =
    [
        "你好呀", "你好啊", "您好呀", "你好", "您好", "哈喽", "嗨", "喂",
        "首先的话", "首先是", "首先呢", "首先",
        "其次是", "其次呢", "其次",
        "最后一步", "最后", "先",
    ];

    private static readonly string[] FillerMulti = ["那个", "这个", "好的", "好", "那么", "那就"];
    private static readonly string[] CourtesyWords =
    [
        "接下来", "麻烦你", "麻烦", "请你", "请", "你来", "你",
        "帮我", "给我", "替我", "然后", "接着", "现在", "再",
    ];

    private static readonly string[] ActionWords =
    [
        "点一下", "按回车", "打开", "切换", "切到", "切回", "启动", "进入",
        "关闭", "关掉", "关上", "退出", "搜索", "搜", "检索", "查找", "找",
        "选择", "选中", "点击", "点开", "双击", "右键", "播放", "暂停",
        "继续", "返回", "前进", "刷新", "滚动", "滑动", "拖动", "放大",
        "缩小", "输入", "写入", "写下", "填写", "发送", "发给", "回复",
        "提交", "复制", "粘贴", "保存", "新建", "创建", "删除", "撤销",
        "下载", "上传", "截图", "按下", "按住",
    ];

    private static readonly string[] PrepositionalVerbs =
    [
        "检索", "查找", "找", "打开", "点击", "选中", "播放", "输入", "写入", "发送", "新建", "创建", "搜",
    ];

    private static readonly string[] UiLocationContainers =
    [
        "浏览器", "网页", "网站", "页面", "搜索框", "搜索栏", "输入框", "对话框", "地址栏", "网址栏", "标签页", "窗口",
    ];

    private static readonly string[] EnglishActions =
    [
        "open", "search", "switch", "click", "type", "press", "send", "close",
    ];

    /// <summary>Strips spoken introductions/numbering only when followed by an actual action phrase.</summary>
    public static string Clean(string? text)
    {
        if (string.IsNullOrEmpty(text) || text.Length > MaxInputChars)
        {
            return text ?? string.Empty;
        }

        ReadOnlySpan<char> suffix = text.AsSpan();
        ReadOnlySpan<char> trimmedHead = suffix.TrimStart();
        if (trimmedHead.StartsWith("后", StringComparison.Ordinal)
            && !trimmedHead.StartsWith("后退", StringComparison.Ordinal)
            && !trimmedHead.StartsWith("后台", StringComparison.Ordinal))
        {
            ReadOnlySpan<char> afterClipped = TrimStartSet(trimmedHead[1..], CourtesyPunct);
            if (StartsWithAny(afterClipped, ActionWords))
            {
                return afterClipped.ToString();
            }
        }

        bool introduction = false;
        bool numbered = false;
        for (int iter = 0; iter < 8; iter++)
        {
            if (TryStripOpening(suffix, out ReadOnlySpan<char> afterOpen))
            {
                introduction = true;
                suffix = afterOpen;
            }
            else if (TryStripNumber(suffix, out ReadOnlySpan<char> afterNum))
            {
                numbered = true;
                suffix = afterNum;
            }
            else if (TryStripFiller(suffix, out ReadOnlySpan<char> afterFiller))
            {
                suffix = afterFiller;
            }
            else
            {
                break;
            }
        }

        if (!introduction && !numbered)
        {
            return text;
        }
        if (suffix.IsEmpty)
        {
            return introduction ? string.Empty : text;
        }

        ReadOnlySpan<char> head = suffix;
        for (int iter = 0; iter < 6; iter++)
        {
            if (!TryStripCourtesy(head, out ReadOnlySpan<char> next))
            {
                break;
            }
            head = next;
        }

        return StartsWithAction(head) ? suffix.ToString() : text;
    }

    private static bool TryStripOpening(ReadOnlySpan<char> slice, out ReadOnlySpan<char> result)
    {
        ReadOnlySpan<char> r = slice.TrimStart();
        string? word = MatchPrefix(r, OpeningWords);
        if (word is not null)
        {
            r = r[word.Length..];
        }
        else if (r.StartsWith("第", StringComparison.Ordinal))
        {
            ReadOnlySpan<char> afterDi = r[1..];
            int digits = CountLeadingInSet(afterDi, NumChars, maxCount: 5);
            if (digits == 0)
            {
                result = slice;
                return false;
            }
            ReadOnlySpan<char> afterDigits = afterDi[digits..];
            if (!afterDigits.StartsWith("步", StringComparison.Ordinal))
            {
                result = slice;
                return false;
            }
            afterDigits = afterDigits[1..];
            if (afterDigits.StartsWith("呢", StringComparison.Ordinal) || afterDigits.StartsWith("是", StringComparison.Ordinal))
            {
                afterDigits = afterDigits[1..];
            }
            r = afterDigits;
        }
        else
        {
            result = slice;
            return false;
        }

        result = TrimStartSet(r, IntroTailPunct);
        return true;
    }

    private static bool TryStripNumber(ReadOnlySpan<char> slice, out ReadOnlySpan<char> result)
    {
        ReadOnlySpan<char> r = slice.TrimStart();
        if (!r.IsEmpty && r[0] is '（' or '(')
        {
            ReadOnlySpan<char> inner = r[1..];
            int digits = CountLeadingInSet(inner, NumChars, maxCount: 5);
            if (digits > 0 && digits < inner.Length && inner[digits] is '）' or ')')
            {
                result = inner[(digits + 1)..].TrimStart();
                return true;
            }
            result = slice;
            return false;
        }

        if (r.StartsWith("第", StringComparison.Ordinal))
        {
            r = r[1..];
        }
        int numCount = CountLeadingInSet(r, NumChars, maxCount: 5);
        if (numCount > 0 && numCount < r.Length && NumberDelim.Contains(r[numCount]))
        {
            result = r[(numCount + 1)..].TrimStart();
            return true;
        }

        result = slice;
        return false;
    }

    private static bool TryStripFiller(ReadOnlySpan<char> slice, out ReadOnlySpan<char> result)
    {
        ReadOnlySpan<char> r = slice.TrimStart();
        if (r.IsEmpty)
        {
            result = slice;
            return false;
        }

        int consumed = 0;
        if (r[0] is '嗯' or '呃' or '啊')
        {
            char repeated = r[0];
            while (consumed < r.Length && consumed < 8 && r[consumed] == repeated)
            {
                consumed++;
            }
        }
        else
        {
            string? word = MatchPrefix(r, FillerMulti);
            if (word is null)
            {
                result = slice;
                return false;
            }
            consumed = word.Length;
        }

        ReadOnlySpan<char> afterWord = r[consumed..];
        ReadOnlySpan<char> trimmed = TrimStartSet(afterWord, FillerDelim);
        if (trimmed.Length == afterWord.Length)
        {
            result = slice;
            return false;
        }

        result = trimmed;
        return true;
    }

    private static bool TryStripCourtesy(ReadOnlySpan<char> slice, out ReadOnlySpan<char> result)
    {
        string? word = MatchPrefix(slice, CourtesyWords);
        if (word is not null)
        {
            result = TrimStartSet(slice[word.Length..], CourtesyPunct);
            return true;
        }

        if (slice.StartsWith("后", StringComparison.Ordinal)
            && !slice.StartsWith("后退", StringComparison.Ordinal)
            && !slice.StartsWith("后台", StringComparison.Ordinal))
        {
            ReadOnlySpan<char> after = TrimStartSet(slice[1..], CourtesyPunct);
            if (StartsWithAny(after, ActionWords))
            {
                result = after;
                return true;
            }
        }

        result = slice;
        return false;
    }

    private static bool StartsWithAction(ReadOnlySpan<char> slice)
    {
        if (StartsWithAny(slice, ActionWords))
        {
            return true;
        }

        if (!slice.IsEmpty && slice[0] is '用' or '去' or '在')
        {
            ReadOnlySpan<char> rest = slice[1..];
            int maxScan = Math.Min(rest.Length, 24);
            int end = 0;
            while (end < maxScan)
            {
                char ch = rest[end];
                if (char.IsWhiteSpace(ch) || PrepositionalStops.Contains(ch))
                {
                    break;
                }
                end++;
                if (StartsWithAny(rest[end..], PrepositionalVerbs))
                {
                    return true;
                }
            }
            if (end > 0)
            {
                ReadOnlySpan<char> location = rest[..end];
                foreach (string container in UiLocationContainers)
                {
                    if (location.Contains(container, StringComparison.Ordinal))
                    {
                        return true;
                    }
                }
            }
        }

        int prefixLen = Math.Min(slice.Length, 10);
        string lower = slice[..prefixLen].ToString().ToLowerInvariant();
        foreach (string en in EnglishActions)
        {
            if (lower.StartsWith(en, StringComparison.Ordinal))
            {
                if (lower.Length == en.Length)
                {
                    return true;
                }
                char next = lower[en.Length];
                if (!char.IsLetterOrDigit(next) && next != '_')
                {
                    return true;
                }
            }
        }

        return false;
    }

    private static int CountLeadingInSet(ReadOnlySpan<char> span, string allowed, int maxCount)
    {
        int limit = Math.Min(span.Length, maxCount);
        int count = 0;
        while (count < limit && allowed.Contains(span[count]))
        {
            count++;
        }
        return count;
    }

    private static ReadOnlySpan<char> TrimStartSet(ReadOnlySpan<char> span, string chars)
    {
        int i = 0;
        while (i < span.Length && (char.IsWhiteSpace(span[i]) || chars.Contains(span[i])))
        {
            i++;
        }
        return span[i..];
    }

    private static string? MatchPrefix(ReadOnlySpan<char> input, string[] candidates)
    {
        foreach (string c in candidates)
        {
            if (input.StartsWith(c, StringComparison.Ordinal))
            {
                return c;
            }
        }
        return null;
    }

    private static bool StartsWithAny(ReadOnlySpan<char> input, string[] candidates) =>
        MatchPrefix(input, candidates) is not null;
}

/// <summary>Regex-free transcript normalization helper mirroring <c>TranscriptCursor.normalized</c>.</summary>
public static class TranscriptCursor
{
    private static readonly string[] EarlyClauseConnectors =
    [
        "然后", "接着", "再帮我", "接下来", "继续", "打开", "切换到", "请帮我", "再", "并", "帮我",
        "在", "我要", "我想", "去", "用", "搜", "点", "播", "把", "给", "进入", "进", "选", "看", "找", "切", "关", "退", "新", "按", "滚", "往", "输",
    ];
    private static readonly string[] EarlyClauseConditionalOpeners = ["等到", "如果", "画面", "屏幕", "出现", "一旦", "只要", "当", "等"];
    private static readonly string[] EarlyClauseNonConditionalDang = ["当前", "当时", "当下", "当心"];
    private static readonly string[] EarlyClausePoliteStopMarkers =
    [
        "停下", "停一下", "停止", "先停", "先停下", "先停一下",
        "帮我停下", "帮我停一下", "请停一下", "请停下", "麻烦停一下", "麻烦停下",
        "帮我取消", "请取消", "取消", "别动", "别点", "等一下", "先等一下",
    ];

    /// <summary>Lowercases and strips whitespace and punctuation for bounded phrase comparison.</summary>
    public static string Normalized(string? value)
    {
        if (string.IsNullOrEmpty(value))
        {
            return string.Empty;
        }
        var sb = new StringBuilder(value.Length);
        foreach (char c in value)
        {
            if (!char.IsWhiteSpace(c) && !char.IsPunctuation(c))
            {
                sb.Append(char.ToLowerInvariant(c));
            }
        }
        return sb.ToString();
    }

    /// <summary>
    /// Extracts a safe early clause from a streaming partial tail only at a clause boundary,
    /// blocking splits across polite stop commands ("帮我播放这个视频，帮我停一下"),
    /// 2-character "等一" prefixes, and non-conditional "当前"/"当时"/"当下"/"当心".
    /// </summary>
    public static string? EarlyClause(string? tail)
    {
        string raw = TextRedaction.Trimmed(tail);
        if (raw.Length < 4 || raw.Length > 4000)
        {
            return null;
        }
        if (SpeechBargeIn.IsStop(raw, partial: true) || SpeechBargeIn.SplitStop(raw, partial: true) is not null)
        {
            return null;
        }
        if (raw.Contains('“') || raw.Contains('「') || raw.Contains('"'))
        {
            return null;
        }

        int cut = -1;
        for (int i = 0; i < raw.Length; i++)
        {
            if ("，,。！？!?；;\n".Contains(raw[i]))
            {
                cut = i;
                break;
            }
        }
        if (cut <= 0 || cut >= raw.Length - 1)
        {
            return null;
        }

        string head = TextRedaction.Trimmed(raw[..cut]);
        string rest = raw[(cut + 1)..].TrimStart(' ', '\t', '，', ',', '。', '！', '？', '!', '?', '；', ';');
        if (head.Length < 2 || rest.Length == 0)
        {
            return null;
        }
        if (head.EndsWith("等一", StringComparison.Ordinal) || rest.StartsWith("等一", StringComparison.Ordinal))
        {
            return null;
        }
        if (SpeechBargeIn.IsStop(rest, partial: true)
            || SpeechBargeIn.SplitStop(rest, partial: true) is not null
            || EarlyClausePoliteStopMarkers.Any(m => rest.Contains(m, StringComparison.Ordinal)))
        {
            return null;
        }
        bool isNonCondDang = EarlyClauseNonConditionalDang.Any(w => head.StartsWith(w, StringComparison.Ordinal));
        if (!isNonCondDang && EarlyClauseConditionalOpeners.Any(op => head.StartsWith(op, StringComparison.Ordinal)))
        {
            return null;
        }
        if (SpeechCommands.IsDanglingCondition(head) || SpeechBargeIn.IsBareIncompleteCorrectionStub(head))
        {
            return null;
        }
        if (!EarlyClauseConnectors.Any(c => rest.StartsWith(c, StringComparison.Ordinal)))
        {
            return null;
        }
        return head;
    }
}

/// <summary>
/// Regex-free emergency stop, 3-layer streaming semantic mouse-release, and conditional/exclamation
/// phrase detector mirroring <c>SpeechBargeIn</c> and <c>SpeechCommands</c> helpers in v0.6.4/v0.6.5.
/// </summary>
public static class SpeechBargeIn
{
    private const string EdgeChars = "，,。.!?！？；; \t\n\r";
    private const string ClauseBreaks = "，,。.!?！？；;\n";
    private const string ExclamationEdgeChars = "，,。.!?！？；;…~～、· \t\n\r";

    private static readonly HashSet<string> LiveStops = new(StringComparer.OrdinalIgnoreCase)
    {
        "停下", "停一下", "停止", "停止操作", "先停", "先停一下", "先停下",
        "帮我停下", "帮我停一下", "请停一下", "请停下", "帮我取消", "请取消", "麻烦停一下", "麻烦停下",
        "别动", "别点", "别点了", "别发", "别发了", "别做了",
        "先别动", "先别点", "不要了", "不用了", "算了",
        "取消操作", "取消任务", "取消上一条", "等一下", "先等一下", "stop", "cancel",
    };

    private static readonly HashSet<string> FinalOnlyStops = new(StringComparer.OrdinalIgnoreCase)
    {
        "停", "取消", "等等", "先别",
    };

    private static readonly string[] ReleaseCourtesyPrefixes =
    [
        "好的", "好了", "可以", "现在", "帮我", "麻烦", "okay", "please", "now", "ok", "好", "请", "先",
    ];

    private static readonly string[] ReleaseNegationsCjk =
    [
        "别松", "不要松", "别放", "不要放", "先别松", "先别放", "继续按", "按住",
        "别再", "不能", "不可以", "千万别", "先不要",
    ];

    private static readonly string[] ReleaseNegationsAscii =
    [
        "don't", "do not", "dont", "never", "not yet", "keep holding", "hold on",
    ];

    private static readonly string[] DanglingNegationSuffixesCjk =
    [
        "千万别", "先不要", "先别", "不要松", "别松", "不要放", "别放",
        "别再", "不可以", "不能", "不要", "别",
    ];

    private static readonly string[] DanglingNegationSuffixesAscii =
    [
        "do not", "not yet", "don't", "dont", "never", "not",
    ];

    private static readonly HashSet<string> LiveReleases = new(StringComparer.OrdinalIgnoreCase)
    {
        "松手", "松开", "松开鼠标", "松开左键", "松开右键",
        "放手", "放开", "放开鼠标", "放开左键", "放开右键",
        "放下来", "就放这", "就放这儿", "就放这里", "放这里", "放这儿",
        "松手吧", "放开吧", "松开吧",
        "松手了", "松开了", "放开了", "放手了", "就放这吧", "放这里吧", "放这儿吧",
        "let go", "release", "release mouse", "drop it", "let it go", "release now",
    };

    private static readonly HashSet<string> SelfContainedReleases = new(StringComparer.OrdinalIgnoreCase)
    {
        "松开鼠标", "放开鼠标", "松开左键", "松开右键", "放开左键", "放开右键",
        "就放这", "就放这儿", "就放这里", "放这里", "放这儿", "放下来",
        "松手吧", "放开吧", "松开吧",
        "松手了", "松开了", "放开了", "放手了", "就放这吧", "放这里吧", "放这儿吧",
        "release mouse", "let it go", "release now",
    };

    private static readonly string[] ReleasePostVerbCjkQualifiers =
    [
        "之前", "以前", "之后", "以后", "的时候", "的话", "时", "吗", "呢",
    ];

    private static readonly string[] ReleasePostVerbAsciiQualifiers =
    [
        "when", "after", "if", "before", "unless", "notes",
    ];

    private static readonly HashSet<string> FinalOnlyReleases = new(StringComparer.OrdinalIgnoreCase)
    {
        "放下", "drop",
    };

    private static readonly HashSet<string> PureExclamations = new(StringComparer.Ordinal)
    {
        "哎呀", "啊呀", "哈哈", "哈哈哈", "呵呵", "嗯嗯", "嗯",
        "哦", "哦哦", "哇", "哇塞", "啧", "唉", "哎",
    };

    internal static readonly string[] NonConditionalDangCompounds =
    [
        "当前", "当然", "当作", "当成", "当做", "当地", "当天", "当时", "当年", "当面", "当初",
        "当场", "当中", "当下", "当心", "当真", "当选", "当局", "当即",
    ];

    internal static readonly string[] NonConditionalDengCompounds =
    [
        "等一下", "等一会", "等会儿", "等会", "等等", "等待", "等于", "等级", "等号", "等分",
        "等同", "等腰", "等边", "等比", "等差", "等我",
    ];

    internal static readonly string[] NonConditionalZhiYaoPrefixes =
    [
        "只要第", "只要这", "只要那", "只要一", "只要两", "只要二", "只要三", "只要个", "只要最",
    ];

    internal static readonly string[] TitleOrQueryVerbLeads =
    [
        "搜索一下", "搜一下", "搜一搜", "搜索", "搜", "查找", "查一下", "查询", "查看",
        "播放", "点播", "输入", "写入", "写下", "发送", "发给", "回复", "打开", "点击", "点开",
        "我想看", "我要看", "帮我看", "看看", "看一下",
        "翻译", "总结", "删除", "筛选", "回到", "恢复", "清理", "导出", "复制", "读一下", "念一下",
    ];

    private static readonly HashSet<string> BareIncompleteCorrectionStubs = new(StringComparer.Ordinal)
    {
        "换成", "改成", "改为", "改搜", "换个", "换一个", "换人", "换对象",
        "别发", "不要发", "先别发", "别发给", "不要发给", "先别发给",
    };

    /// <summary>True when <paramref name="phrase"/> is an independent stop command.</summary>
    public static bool IsStop(string? phrase, bool partial)
    {
        if (string.IsNullOrEmpty(phrase) || phrase.Length > 200)
        {
            return false;
        }
        string word = TrimEdgeChars(phrase).ToLowerInvariant();
        return LiveStops.Contains(word) || (!partial && FinalOnlyStops.Contains(word));
    }

    /// <summary>Splits a leading stop phrase from any trailing instruction clause.</summary>
    public static (string Stop, string Remainder)? SplitStop(string? phrase, bool partial = false)
    {
        if (string.IsNullOrEmpty(phrase) || phrase.Length > 4000)
        {
            return null;
        }
        string line = TrimEdgeChars(phrase);
        int cut = line.Length;
        for (int i = 0; i < line.Length; i++)
        {
            if (ClauseBreaks.Contains(line[i]))
            {
                cut = i;
                break;
            }
        }
        string head = TextRedaction.Trimmed(line[..cut]);
        if (!IsStop(head, partial))
        {
            return null;
        }
        string remainder = cut < line.Length ? TrimEdgeChars(line[cut..]) : string.Empty;
        return (head, remainder);
    }

    /// <summary>True when <paramref name="phrase"/> is a standalone non-negated semantic mouse-release command.</summary>
    public static bool IsLiveRelease(string? phrase, bool partial)
    {
        string norm = NormalizeReleaseClause(phrase);
        if (norm.Length == 0 || MatchesReleaseNegationInClause(norm))
        {
            return false;
        }
        string core = StripReleaseCourtesy(norm, maxPrefixes: 2);
        if (core.Length == 0 || MatchesReleaseNegationInClause(core))
        {
            return false;
        }
        return LiveReleases.Contains(core) || (!partial && FinalOnlyReleases.Contains(core));
    }

    /// <summary>
    /// True for unambiguous self-contained release phrases (e.g. "松开鼠标", "就放这儿", "松手了", "release now")
    /// eligible for immediate 0 ms release without the 140 ms bare-verb stabilization window.
    /// </summary>
    public static bool IsSelfContainedRelease(string? phrase)
    {
        string norm = NormalizeReleaseClause(phrase);
        if (norm.Length == 0 || ContainsReleaseNegation(norm))
        {
            return false;
        }
        string core = StripReleaseCourtesy(norm, maxPrefixes: 2);
        if (SelfContainedReleases.Contains(core))
        {
            return true;
        }

        ReadOnlySpan<char> slice = norm.AsSpan();
        for (int i = 0; i < 2; i++)
        {
            int cut = IndexOfAnyClauseBreak(slice);
            if (cut < 0)
            {
                break;
            }
            string head = TrimEdgeChars(slice[..cut].ToString());
            if (!IsPureReleaseCourtesy(head))
            {
                break;
            }
            slice = TrimStartClauseBreaksAndSpaces(slice[cut..]);
            string restCore = StripReleaseCourtesy(TrimEdgeChars(slice.ToString()), maxPrefixes: 2);
            if (SelfContainedReleases.Contains(restCore))
            {
                return true;
            }
        }
        return false;
    }

    /// <summary>
    /// True when <paramref name="phrase"/> matches a bare release verb (e.g. "松手", "松开", "let go", "release")
    /// lacking a trailing clause delimiter and NOT in <see cref="SelfContainedReleases"/>.
    /// </summary>
    public static bool IsBareUnterminatedRelease(string? phrase)
    {
        if (string.IsNullOrWhiteSpace(phrase))
        {
            return false;
        }
        string trimmed = phrase.Trim();
        if (trimmed.Length == 0 || ClauseBreaks.Contains(trimmed[^1]))
        {
            return false;
        }
        if (SplitRelease(trimmed, partial: true) is not { } split || split.Remainder.Length > 0)
        {
            return false;
        }
        return !IsSelfContainedRelease(split.Release);
    }

    /// <summary>
    /// Splits a leading semantic mouse-release segment (plus up to 2 courtesy prefixes or chained release segments)
    /// from any trailing remainder, rejecting temporal/conditional post-verb qualifiers ("松手之前...", "let go when...").
    /// </summary>
    public static (string Release, string Remainder)? SplitRelease(string? phrase, bool partial = false)
    {
        if (string.IsNullOrEmpty(phrase) || phrase.Length > 4000)
        {
            return null;
        }
        string line = TrimEdgeChars(phrase);
        if (line.Length == 0)
        {
            return null;
        }

        var first = ConsumeOneReleaseSegment(line, 0, partial);
        if (first is null)
        {
            return null;
        }

        int releaseEnd = first.Value.End;
        int restStart = first.Value.RestStart;
        while (restStart < line.Length)
        {
            var chained = ConsumeOneReleaseSegment(line, restStart, partial);
            if (chained is null)
            {
                break;
            }
            releaseEnd = chained.Value.End;
            restStart = chained.Value.RestStart;
        }

        string releaseText = TrimEdgeChars(line[..releaseEnd]);
        string remainderText = restStart < line.Length ? TrimEdgeChars(line[restStart..]) : string.Empty;
        if (remainderText.Length > 0 && StartsWithReleaseQualifier(remainderText))
        {
            return null;
        }
        return (releaseText, remainderText);
    }

    /// <summary>
    /// Utterance-scoped release negation detector used to poison partial releases when negation
    /// appears before or around a release verb (e.g. "先别...松手", "不要，松手", "don't...let go").
    /// </summary>
    public static bool ContainsReleaseNegation(string? phrase)
    {
        string norm = NormalizeReleaseClause(phrase);
        if (norm.Length == 0)
        {
            return false;
        }
        if (MatchesReleaseNegationInClause(norm))
        {
            return true;
        }
        if (norm.Contains("不要", StringComparison.Ordinal) || norm.Contains("先别", StringComparison.Ordinal))
        {
            return true;
        }

        int idx = 0;
        while (idx < norm.Length)
        {
            int pos = norm.IndexOf('别', idx);
            if (pos < 0)
            {
                break;
            }
            char? prev = pos > 0 ? norm[pos - 1] : null;
            char? next = pos + 1 < norm.Length ? norm[pos + 1] : null;
            bool benignPrev = prev.HasValue && "特区个告分识性级类".Contains(prev.Value);
            bool benignNext = next.HasValue && "的人".Contains(next.Value);
            if (!benignPrev && !benignNext)
            {
                return true;
            }
            idx = pos + 1;
        }
        return false;
    }

    /// <summary>True when <paramref name="phrase"/> ends with a dangling negation marker that may precede a split release verb.</summary>
    public static bool EndsWithDanglingNegation(string? phrase)
    {
        string norm = NormalizeReleaseClause(phrase);
        if (norm.Length == 0)
        {
            return false;
        }
        foreach (string suffix in DanglingNegationSuffixesCjk)
        {
            if (norm.EndsWith(suffix, StringComparison.Ordinal))
            {
                if (suffix == "别" && norm.Length >= 2 && "特区个告分识性级类".Contains(norm[^2]))
                {
                    continue;
                }
                return true;
            }
        }
        foreach (string suffix in DanglingNegationSuffixesAscii)
        {
            if (norm.EndsWith(suffix, StringComparison.Ordinal))
            {
                int start = norm.Length - suffix.Length;
                if (start == 0 || !IsAsciiWordChar(norm[start - 1]))
                {
                    return true;
                }
            }
        }
        return false;
    }

    /// <summary>
    /// True when <paramref name="lastNegationUptimeNs"/> falls within <paramref name="windowSeconds"/>
    /// (default 1.5 s) prior to <paramref name="nowUptimeNs"/>.
    /// </summary>
    public static bool HasRecentNegation(long lastNegationUptimeNs, long nowUptimeNs, double windowSeconds = 1.5)
    {
        if (lastNegationUptimeNs <= 0
            || nowUptimeNs < lastNegationUptimeNs
            || !double.IsFinite(windowSeconds)
            || windowSeconds <= 0)
        {
            return false;
        }
        long windowNs = (long)Math.Round(windowSeconds * 1_000_000_000.0);
        return (nowUptimeNs - lastNegationUptimeNs) <= windowNs;
    }

    /// <summary>
    /// True for standalone non-actionable exclamations / fillers (e.g. "哎呀", "哈哈", "嗯嗯"),
    /// never matching real short commands like "好", "停", "对", "发".
    /// </summary>
    public static bool IsPureExclamation(string? phrase)
    {
        if (string.IsNullOrEmpty(phrase))
        {
            return false;
        }
        string trimmed = phrase.Trim(ExclamationEdgeChars.ToCharArray());
        if (trimmed.Length == 0)
        {
            return false;
        }
        var sb = new StringBuilder(trimmed.Length);
        foreach (char ch in trimmed)
        {
            if (!char.IsWhiteSpace(ch) && !char.IsPunctuation(ch))
            {
                sb.Append(ch);
            }
        }
        if (sb.Length == 0)
        {
            return false;
        }
        string compact = sb.ToString();
        if (PureExclamations.Contains(compact))
        {
            return true;
        }
        if (compact.Length is >= 2 and <= 8 && "哈呵嗯哦啧哇哎唉".Contains(compact[0]))
        {
            char first = compact[0];
            for (int i = 1; i < compact.Length; i++)
            {
                if (compact[i] != first)
                {
                    return false;
                }
            }
            return true;
        }
        return false;
    }

    /// <summary>True when <paramref name="phrase"/> begins with a true conditional/wait opener (excluding non-conditional compounds like "当前"/"等我").</summary>
    public static bool StartsWithConditionalOpener(string? phrase) =>
        MatchConditionalOpener(TextRedaction.Trimmed(phrase)) is not null;

    /// <summary>True when <paramref name="phrase"/> begins with a title, query, or editing verb lead.</summary>
    public static bool HasTitleOrQueryVerbLead(string? phrase)
    {
        string clean = TextRedaction.Trimmed(phrase);
        if (clean.Length == 0)
        {
            return false;
        }
        return TitleOrQueryVerbLeads.Any(lead => clean.StartsWith(lead, StringComparison.Ordinal));
    }

    /// <summary>True when <paramref name="phrase"/> is one of the 14 bare incomplete correction stubs (after stripping optional leads).</summary>
    public static bool IsBareIncompleteCorrectionStub(string? phrase)
    {
        if (string.IsNullOrWhiteSpace(phrase))
        {
            return false;
        }
        string s = SpokenPrefix.Clean(phrase).Trim(' ', '\t', '\r', '\n', '，', ',', '。', '！', '？', '!', '?', '；', ';', '…');
        if (s.Length == 0)
        {
            return false;
        }
        string[] leads =
        [
            "我说错了", "说错了", "不对不对", "不对", "先等一下", "等一下", "停一下", "等等",
            "然后", "接着", "接下来", "再", "请你帮我", "请帮我", "麻烦你", "请你", "帮我", "替我", "给我", "麻烦", "请", "先",
        ];
        for (int iter = 0; iter < 4; iter++)
        {
            bool matched = false;
            foreach (string lead in leads)
            {
                if (!s.StartsWith(lead, StringComparison.Ordinal))
                {
                    continue;
                }
                if (lead == "先" && (s.StartsWith("先别", StringComparison.Ordinal) || s.StartsWith("先等", StringComparison.Ordinal)))
                {
                    continue;
                }
                string next = s[lead.Length..].Trim(' ', '\t', '\r', '\n', '，', ',', '。', '！', '？', '!', '?', '；', ';', '…');
                if (next.Length > 0)
                {
                    s = next;
                    matched = true;
                    break;
                }
            }
            if (!matched)
            {
                break;
            }
        }
        return BareIncompleteCorrectionStubs.Contains(s);
    }

    internal static string? MatchConditionalOpener(string s)
    {
        if (s.Length == 0)
        {
            return null;
        }
        foreach (string opener in new[] { "如果", "要是", "假如", "倘若", "一旦", "每当", "等到", "直到" })
        {
            if (s.StartsWith(opener, StringComparison.Ordinal))
            {
                return opener;
            }
        }
        if (s.StartsWith("只要", StringComparison.Ordinal)
            && !NonConditionalZhiYaoPrefixes.Any(p => s.StartsWith(p, StringComparison.Ordinal)))
        {
            return "只要";
        }
        if (s.StartsWith('当')
            && !NonConditionalDangCompounds.Any(p => s.StartsWith(p, StringComparison.Ordinal)))
        {
            return "当";
        }
        if (s.StartsWith('等')
            && !NonConditionalDengCompounds.Any(p => s.StartsWith(p, StringComparison.Ordinal))
            && !IsDurationWait(s))
        {
            return "等";
        }
        return null;
    }

    private static bool IsDurationWait(string s)
    {
        if (!s.StartsWith('等') || s.Length <= 1)
        {
            return false;
        }
        ReadOnlySpan<char> rest = s.AsSpan(1);
        string[] unitSuffixes = ["毫秒", "分钟", "秒钟", "秒", "分", "会儿", "会", "下"];
        foreach (string unit in unitSuffixes)
        {
            if (rest.EndsWith(unit, StringComparison.Ordinal))
            {
                ReadOnlySpan<char> num = rest[..^unit.Length];
                if (num.IsEmpty)
                {
                    continue;
                }
                bool allNum = true;
                for (int i = 0; i < num.Length; i++)
                {
                    if (!char.IsDigit(num[i]) && !"一二三四五六七八九十百两几半".Contains(num[i]))
                    {
                        allNum = false;
                        break;
                    }
                }
                if (allNum)
                {
                    return true;
                }
            }
        }
        return false;
    }

    private static (int End, int RestStart)? ConsumeOneReleaseSegment(string line, int start, bool partial)
    {
        if (start >= line.Length)
        {
            return null;
        }
        var (h1End, h1After) = NextClauseBounds(line, start);
        string h1 = TrimEdgeChars(line[start..h1End]);
        if (IsLiveRelease(h1, partial))
        {
            return (h1End, h1After);
        }

        int cursorAfter = h1After;
        bool prevWasCourtesy = IsPureReleaseCourtesy(h1);
        for (int i = 0; i < 2 && prevWasCourtesy && cursorAfter < line.Length; i++)
        {
            var (nextEnd, nextAfter) = NextClauseBounds(line, cursorAfter);
            string combined = TrimEdgeChars(line[start..nextEnd]);
            if (IsLiveRelease(combined, partial))
            {
                return (nextEnd, nextAfter);
            }
            string nextHead = TrimEdgeChars(line[cursorAfter..nextEnd]);
            prevWasCourtesy = IsPureReleaseCourtesy(nextHead);
            cursorAfter = nextAfter;
        }
        return null;
    }

    private static (int HeadEnd, int AfterStart) NextClauseBounds(string line, int start)
    {
        int cut = line.Length;
        for (int i = start; i < line.Length; i++)
        {
            if (ClauseBreaks.Contains(line[i]))
            {
                cut = i;
                break;
            }
        }
        int after = cut;
        while (after < line.Length && (ClauseBreaks.Contains(line[after]) || line[after] is ' ' or '\t'))
        {
            after++;
        }
        return (cut, after);
    }

    private static string NormalizeReleaseClause(string? phrase)
    {
        if (string.IsNullOrEmpty(phrase))
        {
            return string.Empty;
        }
        string trimmed = TrimEdgeChars(phrase)
            .Replace('’', '\'')
            .Replace('‘', '\'')
            .ToLowerInvariant();
        if (trimmed.Length == 0)
        {
            return string.Empty;
        }
        var sb = new StringBuilder(trimmed.Length);
        bool prevSpace = false;
        foreach (char ch in trimmed)
        {
            if (char.IsWhiteSpace(ch))
            {
                if (!prevSpace)
                {
                    sb.Append(' ');
                    prevSpace = true;
                }
            }
            else
            {
                sb.Append(ch);
                prevSpace = false;
            }
        }
        return sb.ToString();
    }

    private static bool IsAsciiWordChar(char ch) =>
        char.IsAscii(ch) && (char.IsLetterOrDigit(ch) || ch == '_');

    private static bool ContainsAsciiPhrase(string text, string[] phrases)
    {
        foreach (string phrase in phrases)
        {
            int searchStart = 0;
            while (searchStart < text.Length)
            {
                int idx = text.IndexOf(phrase, searchStart, StringComparison.Ordinal);
                if (idx < 0)
                {
                    break;
                }
                int afterIdx = idx + phrase.Length;
                bool beforeOk = idx == 0 || !IsAsciiWordChar(text[idx - 1]);
                bool afterOk = afterIdx >= text.Length || !IsAsciiWordChar(text[afterIdx]);
                if (beforeOk && afterOk)
                {
                    return true;
                }
                searchStart = afterIdx;
            }
        }
        return false;
    }

    private static bool MatchesReleaseNegationInClause(string norm) =>
        ReleaseNegationsCjk.Any(n => norm.Contains(n, StringComparison.Ordinal))
        || ContainsAsciiPhrase(norm, ReleaseNegationsAscii);

    private static bool StartsWithReleaseQualifier(string remainder)
    {
        string norm = NormalizeReleaseClause(remainder);
        if (norm.Length == 0)
        {
            return false;
        }
        if (ReleasePostVerbCjkQualifiers.Any(q => norm.StartsWith(q, StringComparison.Ordinal)))
        {
            return true;
        }
        foreach (string word in ReleasePostVerbAsciiQualifiers)
        {
            if (norm.StartsWith(word, StringComparison.Ordinal))
            {
                if (norm.Length == word.Length || !IsAsciiWordChar(norm[word.Length]))
                {
                    return true;
                }
            }
        }
        return false;
    }

    private static string StripReleaseCourtesy(string s, int maxPrefixes = 2)
    {
        ReadOnlySpan<char> current = s.AsSpan();
        const string sepChars = "，,、.!！ \t";
        for (int iter = 0; iter < maxPrefixes; iter++)
        {
            bool matched = false;
            foreach (string prefix in ReleaseCourtesyPrefixes)
            {
                if (!current.StartsWith(prefix, StringComparison.Ordinal))
                {
                    continue;
                }
                if (prefix == "先"
                    && (current.StartsWith("先别", StringComparison.Ordinal) || current.StartsWith("先不", StringComparison.Ordinal)))
                {
                    continue;
                }
                bool isAsciiPrefix = true;
                for (int k = 0; k < prefix.Length; k++)
                {
                    if (!char.IsAscii(prefix[k])) { isAsciiPrefix = false; break; }
                }
                ReadOnlySpan<char> after = current[prefix.Length..];
                if (isAsciiPrefix && !after.IsEmpty && IsAsciiWordChar(after[0]))
                {
                    continue;
                }
                int skip = 0;
                while (skip < after.Length && sepChars.Contains(after[skip])) skip++;
                ReadOnlySpan<char> trimmedAfter = after[skip..];
                if (!trimmedAfter.IsEmpty)
                {
                    current = trimmedAfter;
                    matched = true;
                    break;
                }
            }
            if (!matched)
            {
                break;
            }
        }
        return TrimEdgeChars(current.ToString());
    }

    private static bool IsPureReleaseCourtesy(string clause)
    {
        string norm = NormalizeReleaseClause(clause);
        return ReleaseCourtesyPrefixes.Contains(norm, StringComparer.Ordinal);
    }

    private static int IndexOfAnyClauseBreak(ReadOnlySpan<char> span)
    {
        for (int i = 0; i < span.Length; i++)
        {
            if (ClauseBreaks.Contains(span[i]))
            {
                return i;
            }
        }
        return -1;
    }

    private static ReadOnlySpan<char> TrimStartClauseBreaksAndSpaces(ReadOnlySpan<char> span)
    {
        int i = 0;
        while (i < span.Length && (ClauseBreaks.Contains(span[i]) || span[i] is ' ' or '\t')) i++;
        return span[i..];
    }

    private static string TrimEdgeChars(string value)
    {
        int start = 0;
        int end = value.Length - 1;
        while (start <= end && EdgeChars.Contains(value[start])) start++;
        while (end >= start && EdgeChars.Contains(value[end])) end--;
        return start <= end ? value[start..(end + 1)] : string.Empty;
    }
}

/// <summary>Outcome of parsing a spoken correction against the previous command.</summary>
public abstract record SpeechRevision
{
    /// <summary>Cancel the previous command without replacement.</summary>
    public sealed record Cancel() : SpeechRevision;
    /// <summary>Replace the previous command with <paramref name="Goal"/>.</summary>
    public sealed record Replace(string Goal) : SpeechRevision;

    private static readonly string[] CancelExact = ["取消上一条", "取消刚才的操作", "取消刚才的指令", "撤掉上一条指令"];
    private static readonly string[] CorrectionMarkers = ["不对不对", "不对", "说错了", "我说错了", "刚才说错了", "纠正一下"];
    private static readonly string[] ReplaceActionPrefixes = ["点击", "点开", "搜索", "搜一下", "播放", "往下滑", "往上滑", "切换到"];
    private static readonly string[] SearchChangeVerbs = ["改为搜索", "换成搜索", "改成搜索", "改搜一下", "改搜索", "改搜", "改成", "换成", "改为"];

    /// <summary>Parses a correction utterance relative to <paramref name="previous"/>.</summary>
    public static SpeechRevision? Parse(
        string? source,
        string? previous,
        AppTarget? target,
        IReadOnlyList<AppTarget> apps)
    {
        if (string.IsNullOrEmpty(previous)
            || string.IsNullOrEmpty(source)
            || source.Length > 4000
            || !string.Equals(source, TextRedaction.Redact(source), StringComparison.Ordinal))
        {
            return null;
        }

        string s = source.Trim('，', ',', '。', '！', '？', '!', '?', '；', ';', ' ', '\n', '\r', '\t');
        if (CancelExact.Contains(s, StringComparer.Ordinal))
        {
            return new Cancel();
        }

        string? correction = CorrectionMarkers.FirstOrDefault(m => s.StartsWith(m, StringComparison.Ordinal));
        if (correction is not null)
        {
            s = s[correction.Length..].Trim('，', ',', '。', '！', '？', '!', '?', '；', ';', ' ', '\n', '\r', '\t');
        }
        if (s.Length == 0)
        {
            return correction is null ? null : new Cancel();
        }

        if (correction is not null && (AppTargetExtensions.ParseLaunchText(s).Explicit
            || ReplaceActionPrefixes.Any(p => s.StartsWith(p, StringComparison.Ordinal))))
        {
            return new Replace(s);
        }

        string? verb = SearchChangeVerbs.FirstOrDefault(v => s.StartsWith(v, StringComparison.Ordinal));
        if (verb is null)
        {
            return null;
        }

        s = s[verb.Length..].Trim('，', ',', '。', '！', '？', '!', '?', '；', ';', ' ', '\n', '\r', '\t');
        AppTarget? resolved = AppTargetExtensions.RequestedStart(previous, apps) ?? target;
        if (resolved is null || SearchCommand.Parse(previous, resolved) is null)
        {
            return null;
        }
        if (s.Length == 0)
        {
            return new Cancel();
        }

        string next = "搜索" + s;
        if (SearchCommand.Parse(next, resolved) is null)
        {
            return null;
        }
        return new Replace(AppTargetExtensions.RequestedStart(previous, apps) is null
            ? next
            : $"在{resolved.Name}里{next}");
    }
}

/// <summary>
/// Regex-free bounded clause accumulator holding unfinished spoken prefixes across
/// micro-pauses until completed or flushed. Mirrors macOS <c>SpeechCommands</c>.
/// </summary>
public sealed class SpeechCommands
{
    /// <summary>Hard upper bound on accepted utterance length.</summary>
    public const int MaxTextLength = 4000;

    private static readonly TimeSpan HeldTtl = TimeSpan.FromSeconds(12);
    private static readonly string[] Fillers = ["那个", "这个", "嗯", "呃", "啊"];
    private static readonly string[] Prefaces =
    [
        "然后", "接下来", "接着", "现在", "再", "麻烦你", "麻烦", "请你", "请", "帮我", "替我", "给我",
        "你能不能", "能不能", "能否", "试着", "尝试一下", "尝试", "试试",
    ];
    private static readonly string[] DictationLeads = ["输入", "写入", "写下", "内容是", "粘贴文字", "填写内容"];
    private static readonly string[] AmbientMarkers =
    [
        "大家", "各位", "观众", "小伙伴", "看过了", "欢迎来到", "本期视频", "点赞关注",
        "一键三连", "我跟你说", "跟你讲", "作词", "作曲", "编曲", "歌词",
    ];
    private static readonly string[] ChatMarkers =
    [
        "？", "?", "吗", "呢", "多少", "什么", "怎么", "为什么", "哪", "谁",
        "你好", "您好", "嗨", "在吗", "你是", "你能", "你会", "能做", "可以帮",
        "能看", "看到", "屏幕", "界面", "计算", "算一", "几乘", "几加", "乘以", "除以", "加上", "减去", "等于",
        "聊聊", "说说", "告诉我", "请问", "解释", "总结", "翻译", "介绍", "建议", "觉得",
    ];
    private static readonly string[] TrailingIncompleteVerbs =
    [
        "点击", "点一下", "点开", "输入", "写入", "切换到", "切换至", "切到",
        "搜索一下", "搜一下", "搜一搜", "搜索", "检索", "查找", "帮我找一下", "搜索一个",
        "请打开", "帮我打开", "打开我的", "打开一下", "打开一个", "给我打开", "打开这个", "打开",
        "发送给", "我想看", "我要看", "我需要看", "帮我看", "给我看", "替我看", "想看", "要看",
        "我要播放", "我想播放", "点播", "帮我搜", "我想搜", "我要搜",
        "帮我将", "帮我把", "请将", "请把", "替我将", "替我把", "给我将", "给我把", "将", "把",
        "拖动", "拖到", "移动到", "移到", "放到",
        "我想在", "我要在", "我需要在", "帮我在", "请你在", "请在", "在", "通过", "用",
    ];
    private static readonly string[] BaPredicateMarkers =
    [
        "拖", "移", "动到", "放", "扔", "丢", "拉", "拽", "拿", "取", "存", "保", "发", "送", "复", "拷", "粘", "贴",
        "剪", "删", "清", "改", "换", "设", "调", "转", "导", "传", "下", "开", "关", "退", "缩", "置", "藏",
        "显", "选", "点", "按", "搜", "查", "输", "写", "填", "回", "提", "标", "排", "整", "合", "拆", "压",
        "解", "播", "停", "切", "加", "添", "插", "重命名", "归档", "分享", "打印", "固定", "取消",
    ];
    private static readonly string[] InstructionKeywords =
    [
        "切换", "搜索", "打开", "输入", "点击", "选择", "播放", "点播", "关闭", "新建", "发送", "查找", "滚动",
        "复制", "拷贝", "剪切", "粘贴", "全选", "重做", "分割片段", "偏好设置", "聚焦搜索", "spotlight", "快捷键",
        "填入", "写入", "选中", "删除", "清空", "拖动", "切到", "回车", "右键", "双击", "暂停", "调整", "放大",
        "缩小", "实际大小", "下一个", "上一个", "下一首", "上一首", "全屏", "最小化", "最大化", "隐藏", "截图",
        "刷新", "前进", "返回", "后退", "进入", "退出", "跳转", "点一下", "向上", "向下", "往上", "往下", "滑动",
        "运行", "切回", "发给", "回复", "提交", "写一", "保存", "下载", "上传", "撤销", "确认", "再来", "再点",
        "改成", "换成", "下一页", "上一页", "拉到", "关掉", "回到", "选第", "搜一", "查一", "设为", "调到", "发一",
        "发个", "告诉我", "我想看", "我要看", "帮我看", "看第", "重来", "重试", "再试", "重新", "换一个", "换个",
        "教我", "指给我看", "标给我看", "标注", "邮箱", "邮件", "旗标", "重要", "收件箱", "草稿", "文件夹", "侧边栏",
        "菜单", "按钮", "图标", "窗口", "标签页", "左边", "右边", "左侧", "右侧", "上面", "下面", "底下", "顶部",
    ];
    private static readonly string[] LeadWords =
    [
        "点", "按", "搜", "查", "选", "去", "把", "将", "在", "用", "找", "改", "读", "第", "左", "右",
        "上面", "下面", "回", "关", "发", "换", "开", "写", "取消", "跳", "滑", "调",
        "play ", "open ", "search ", "switch ", "click ", "type ", "press ", "send ",
    ];

    private string? _pending;
    private DateTimeOffset? _heldAt;

    /// <summary>Currently held incomplete prefix, if any.</summary>
    public string? Pending => _pending;

    /// <summary>True while holding an open quotation or explicit dictation lead-in.</summary>
    public bool ProtectsDictation(DateTimeOffset? now = null)
    {
        string? held = GetHeld(now ?? SystemNanoClock.Shared.UtcNow);
        if (held is null)
        {
            return false;
        }
        return HasOpenQuote(held) || DictationLeads.Any(l => held.EndsWith(l, StringComparison.Ordinal));
    }

    private static readonly string[] CompoundShiNouns =
    [
        "小时", "倒计时", "计时", "实时", "定时", "临时", "超时", "限时", "同时", "按时", "准时", "随时",
        "有时", "那时", "这时", "当时", "平时", "暂时", "即时", "历时", "耗时", "工时", "课时", "学时",
        "时时", "过时", "适时", "及时", "应时", "分时", "全时", "天时", "岁时", "四时", "古时", "旧时",
        "儿时", "幼时", "少时",
    ];
    private static readonly string[] ConditionalEventPredicates =
    [
        "出现", "变成", "变为", "变", "完成", "结束", "加载", "弹出", "显示", "提示", "到达", "进入",
        "开始", "停止", "播放", "更新", "刷新", "收到", "看到", "检测到", "跳出", "亮起", "消失",
        "下载", "安装", "满", "好了", "完", "画面", "屏幕", "页面", "弹窗", "进度",
    ];
    private static readonly string[] ConsequentBoundaryMarkers =
    [
        "的时候", "之时", "之后", "以后", "之前", "以前", "的话",
    ];
    private static readonly string[] ConsequentLeadMarkers =
    [
        "就", "再", "直接", "立刻", "马上", "赶紧", "便", "帮我", "给我", "替我", "请你", "请", "麻烦",
        "然后", "接着", "告诉我", "通知我", "提醒我", "叫我",
    ];
    private static readonly string[] NonConsequentJiuWords =
    [
        "就快", "就是", "就算", "就要", "就近", "成就", "早就", "就地", "就位", "就绪",
    ];
    private static readonly string[] NonConsequentZaiWords =
    [
        "再见", "再次", "再度", "再生", "再三",
    ];

    /// <summary>True when <paramref name="raw"/> is a standalone non-actionable exclamation.</summary>
    public static bool IsPureExclamation(string? raw) => SpeechBargeIn.IsPureExclamation(raw);

    /// <summary>True when <paramref name="raw"/> is a dangling conditional/temporal clause waiting for its consequent action.</summary>
    public static bool IsDanglingCondition(string? raw)
    {
        string trimmed = TextRedaction.Trimmed(raw);
        if (trimmed.Length == 0)
        {
            return false;
        }
        if (IsSingleClauseDanglingCondition(trimmed))
        {
            return true;
        }
        if (trimmed.Contains('“') || trimmed.Contains('「') || trimmed.Contains('"'))
        {
            return false;
        }
        string normHead = TranscriptCursor.Normalized(trimmed);
        if (DictationLeads.Any(d => normHead.StartsWith(d, StringComparison.Ordinal)))
        {
            return false;
        }
        int lastSep = trimmed.LastIndexOfAny(['，', ',', '；', ';']);
        if (lastSep >= 0 && lastSep + 1 < trimmed.Length)
        {
            string tail = TextRedaction.Trimmed(trimmed[(lastSep + 1)..]);
            if (tail.Length > 0 && IsSingleClauseDanglingCondition(tail))
            {
                return true;
            }
        }
        return false;
    }

    private static bool HasNonNounShiWithAction(string body)
    {
        int idx = 0;
        string[] actionStarters = ["就", "帮", "请", "立", "马", "赶", "直", "点", "暂", "停", "关", "开", "发", "按", "截", "告", "提", "通", "切", "退", "回", "输", "搜", "播", "删", "保", "复", "滑", "滚", "选", "别", "不"];
        while (idx < body.Length)
        {
            int pos = body.IndexOf('时', idx);
            if (pos < 0)
            {
                break;
            }
            string prefixInclusive = body[..(pos + 1)];
            string after = body[(pos + 1)..].Trim(' ', '\t', '\r', '\n', '，', ',');
            if (after.Length > 0
                && !CompoundShiNouns.Any(n => prefixInclusive.EndsWith(n, StringComparison.Ordinal))
                && actionStarters.Any(a => after.StartsWith(a, StringComparison.Ordinal)))
            {
                return true;
            }
            idx = pos + 1;
        }
        return false;
    }

    private static bool IsSingleClauseDanglingCondition(string raw)
    {
        char[] edgeSet = [' ', '\t', '\r', '\n', '，', ',', '。', '！', '？', '!', '?', '；', ';', '：', ':', '…'];
        string s = raw.Trim(edgeSet);
        if (s.Length == 0
            || raw.Contains('?')
            || raw.Contains('？')
            || s.Contains("什么时候", StringComparison.Ordinal)
            || s.EndsWith('吗')
            || s.EndsWith('呢'))
        {
            return false;
        }

        string[] seqConnectors = ["然后", "接着", "接下来", "再", "而且", "并且"];
        for (int i = 0; i < 3; i++)
        {
            string? conn = seqConnectors.FirstOrDefault(c => s.StartsWith(c, StringComparison.Ordinal));
            if (conn is null) break;
            string next = s[conn.Length..].Trim(edgeSet);
            if (next.Length > 0) s = next;
            else break;
        }

        string stripped = s;
        string[] polites = ["请你帮我", "请帮我", "麻烦你", "请你", "帮我", "给我", "替我", "麻烦", "请", "你", "先"];
        for (int i = 0; i < 3; i++)
        {
            string? polite = polites.FirstOrDefault(p => stripped.StartsWith(p, StringComparison.Ordinal));
            if (polite is null) break;
            string next = stripped[polite.Length..].Trim(edgeSet);
            if (next.Length > 0) stripped = next;
            else break;
        }

        string target = (SpeechBargeIn.MatchConditionalOpener(stripped) is not null
            || stripped.StartsWith("画面", StringComparison.Ordinal)
            || stripped.StartsWith("屏幕", StringComparison.Ordinal)
            || stripped.StartsWith('在'))
            ? stripped
            : s;
        bool hasQueryTitleLead = SpeechBargeIn.HasTitleOrQueryVerbLead(stripped);

        foreach (string suffix in ConsequentBoundaryMarkers)
        {
            if (target.EndsWith(suffix, StringComparison.Ordinal))
            {
                if (hasQueryTitleLead) return false;
                string stem = target[..^suffix.Length].Trim(edgeSet);
                return stem.Length >= 2;
            }
        }
        if (target.EndsWith('时'))
        {
            if (hasQueryTitleLead || CompoundShiNouns.Any(n => target.EndsWith(n, StringComparison.Ordinal)))
            {
                return false;
            }
            string stem = target[..^1].Trim(edgeSet);
            if (stem.Length < 2)
            {
                return false;
            }
            return SpeechBargeIn.MatchConditionalOpener(target) is not null
                || target.StartsWith('在')
                || ConditionalEventPredicates.Any(p => stem.Contains(p, StringComparison.Ordinal));
        }

        string? opener = SpeechBargeIn.MatchConditionalOpener(target);
        if (opener is null)
        {
            return false;
        }
        string body = target[opener.Length..].Trim(edgeSet);
        if (body.Length == 0)
        {
            return true;
        }

        foreach (string marker in ConsequentBoundaryMarkers)
        {
            int idx = body.IndexOf(marker, StringComparison.Ordinal);
            if (idx >= 0)
            {
                string after = body[(idx + marker.Length)..].Trim(edgeSet);
                if (after.Length > 0)
                {
                    return false;
                }
            }
        }
        if (HasNonNounShiWithAction(body))
        {
            return false;
        }

        int comma = body.LastIndexOfAny(['，', ',', '；', ';']);
        if (comma >= 0 && comma + 1 < body.Length)
        {
            string afterComma = body[(comma + 1)..].Trim(edgeSet);
            if (afterComma.Length > 0
                && !IsSingleClauseDanglingCondition(afterComma)
                && (IsInstruction(afterComma) || ConsequentLeadMarkers.Any(m => afterComma.StartsWith(m, StringComparison.Ordinal))))
            {
                return false;
            }
        }

        foreach (string marker in ConsequentLeadMarkers)
        {
            int searchStart = 0;
            while (searchStart < body.Length)
            {
                int idx = body.IndexOf(marker, searchStart, StringComparison.Ordinal);
                if (idx < 0)
                {
                    break;
                }
                if (idx > 0)
                {
                    string after = body[(idx + marker.Length)..].Trim(edgeSet);
                    if (after.Length > 0)
                    {
                        if (marker == "就")
                        {
                            string withJiu = body[idx..];
                            if (NonConsequentJiuWords.Any(w => withJiu.StartsWith(w, StringComparison.Ordinal)))
                            {
                                searchStart = idx + marker.Length;
                                continue;
                            }
                        }
                        else if (marker == "再")
                        {
                            string beforeZai = body[..idx];
                            string withZai = body[idx..];
                            if (beforeZai.EndsWith('不')
                                || beforeZai.EndsWith('别')
                                || NonConsequentZaiWords.Any(w => withZai.StartsWith(w, StringComparison.Ordinal)))
                            {
                                searchStart = idx + marker.Length;
                                continue;
                            }
                        }
                        return false;
                    }
                }
                searchStart = idx + marker.Length;
            }
        }
        return true;
    }

    /// <summary>True when holding a bare verb/preface stub lacking a target noun.</summary>
    public bool HoldsIncompleteVerbStub(DateTimeOffset? now = null)
    {
        string? raw = GetHeld(now ?? SystemNanoClock.Shared.UtcNow);
        if (string.IsNullOrEmpty(raw))
        {
            return false;
        }
        raw = TrimClauseEdges(raw);
        if (raw.Length == 0)
        {
            return false;
        }
        if (IsPrefaceOnly(raw)
            || IsUnfinishedBaJiangClause(raw)
            || IsDanglingCondition(raw)
            || SpeechBargeIn.IsBareIncompleteCorrectionStub(raw))
        {
            return true;
        }
        string phrase = TranscriptCursor.Normalized(SpokenPrefix.Clean(raw));
        if (TrailingIncompleteVerbs.Any(v => phrase.EndsWith(v, StringComparison.Ordinal)))
        {
            return true;
        }
        if (phrase.EndsWith("我的", StringComparison.Ordinal) || phrase.EndsWith('的'))
        {
            string stem = phrase.EndsWith("我的", StringComparison.Ordinal) ? phrase[..^2] : phrase[..^1];
            if (stem.Length == 0 || TrailingIncompleteVerbs.Any(v => stem.EndsWith(v, StringComparison.Ordinal)))
            {
                return true;
            }
        }
        var parsed = AppTargetExtensions.ParseLaunchText(raw);
        return parsed.Explicit && parsed.Remainder.Length == 0;
    }

    /// <summary>True when <paramref name="s"/> is an unfinished spoken clause.</summary>
    public static bool IsUnfinishedClause(string? s)
    {
        if (string.IsNullOrEmpty(s) || s.Length > MaxTextLength)
        {
            return false;
        }
        var probe = new SpeechCommands();
        return probe.IsUnfinished(s);
    }

    /// <summary>True when <paramref name="raw"/> reads like conversational speech or a question.</summary>
    public static bool IsConversationalSpeech(string? raw)
    {
        if (!CanInterpretVisually(raw))
        {
            return false;
        }
        return ChatMarkers.Any(m => raw!.Contains(m, StringComparison.OrdinalIgnoreCase));
    }

    /// <summary>True when <paramref name="s"/> is a short clarification or homophone fix referencing a prior turn.</summary>
    public static bool IsClarification(string? s)
    {
        if (string.IsNullOrEmpty(s) || s.Length > 64 || AmbientMarkers.Any(m => s.Contains(m, StringComparison.Ordinal)))
        {
            return false;
        }
        if (s.Contains('《') && s.Contains('》')) return true;
        if (SearchSequence.ParseEpisodeLabel("播放" + s) is not null) return true;
        int di = s.LastIndexOf('第');
        if (di > 0 && (s.EndsWith('集') || s.EndsWith('话')) && s.Length - di <= 12) return true;

        string[] containsMarkers = ["字旁", "偏旁", "部首", "同音", "写成", "打成", "左边", "右边", "上面那个", "下面那个", "不是", "不对", "说错", "刚才", "怎么", "为什么", "没反应", "没点到", "重来", "重试", "再试", "重新", "单独"];
        if (containsMarkers.Any(m => s.Contains(m, StringComparison.Ordinal))) return true;

        string[] prefixMarkers = ["改", "换", "删", "加", "别", "先别", "应该是", "我要的是", "我说的是", "我想", "我要", "我需要", "看第", "看", "点", "搜", "找"];
        return prefixMarkers.Any(m => s.StartsWith(m, StringComparison.Ordinal));
    }

    /// <summary>
    /// Accepts an ASR final utterance, holding incomplete prefixes and returning complete
    /// executable clauses (bounded, regex-free).
    /// </summary>
    public IReadOnlyList<string> Accept(
        string? text,
        IReadOnlyList<AppTarget> apps,
        DateTimeOffset? now = null,
        bool expectReply = false,
        bool hasContext = false,
        bool allowVisualIntent = false)
    {
        if (string.IsNullOrEmpty(text) || text.Length > MaxTextLength)
        {
            return [];
        }

        DateTimeOffset ts = now ?? SystemNanoClock.Shared.UtcNow;
        bool IsCandidate(string utterance, bool ctx = false) =>
            (allowVisualIntent && CanInterpretVisually(utterance))
            || IsInstruction(utterance, ctx)
            || AppTargetExtensions.RequestedStart(utterance, apps) is not null;

        string? prefix = GetHeld(ts);
        bool dictating = ProtectsDictation(ts);
        string s = dictating || HasOpenQuote(text) ? TextRedaction.Trimmed(text) : TrimClauseEdges(text);

        if (!dictating)
        {
            if (prefix is null && !expectReply && SpeechBargeIn.IsPureExclamation(s))
            {
                return [];
            }
            if (prefix is null && !expectReply)
            {
                s = SpokenPrefix.Clean(s);
            }
            if (!expectReply && prefix is null && !(hasContext && IsClarification(s)))
            {
                string? filler = Fillers.FirstOrDefault(f => s.StartsWith(f, StringComparison.Ordinal));
                if (filler is not null)
                {
                    ReadOnlySpan<char> clean = s.AsSpan(filler.Length);
                    if (filler.Length == 1)
                    {
                        while (!clean.IsEmpty && clean[0] == filler[0]) clean = clean[1..];
                    }
                    s = clean.TrimStart(" \t，,。").ToString();
                }
            }
            if (TranscriptCursor.Normalized(s).Length == 0)
            {
                return [];
            }
        }

        if (s.Length == 0)
        {
            return [];
        }

        _pending = null;
        _heldAt = null;
        bool contextual = hasContext && (IsClarification(s) || SpeechBargeIn.SplitStop(s) is not null);

        if (prefix is not null && !s.StartsWith(prefix, StringComparison.Ordinal))
        {
            if (dictating)
            {
                s = JoinClauses(prefix, s);
            }
            else
            {
                string phrase = TranscriptCursor.Normalized(s);
                if (!contextual && phrase is "取消" or "取消前面" or "算了" or "不用了" or "不要" or "别" or "不对" or "先不弄了" or "不搜了" or "不用搜了")
                {
                    return [];
                }
                if (IsPrefaceOnly(prefix) && !expectReply && !contextual && !IsPrefaceOnly(s) && !IsCandidate(s))
                {
                    return [];
                }

                bool restart = (contextual && new[] { "不对", "不是", "说错", "重新", "改成", "换成", "不要", "别", "先别", "字旁", "偏旁", "部首", "同音", "写成", "打成" }
                        .Any(m => s.Contains(m, StringComparison.Ordinal)))
                    || AppTargetExtensions.ParseLaunchText(s).Explicit
                    || new[] { "重新", "改成", "取消前面", "算了", "不用了", "不要", "别", "不对", "换成", "还是" }
                        .Any(m => s.StartsWith(m, StringComparison.Ordinal));
                if (!restart && prefix is not ("然后" or "接着" or "接下来"))
                {
                    string? repeated = new[] { "搜索", "输入", "点击", "查找", "帮我", "给我", "替我" }
                        .FirstOrDefault(w => prefix.EndsWith(w, StringComparison.Ordinal) && s.StartsWith(w, StringComparison.Ordinal));
                    string head = repeated is null ? prefix : prefix[..^repeated.Length];
                    s = JoinClauses(head, s);
                }
            }
        }

        if (dictating && !HasOpenQuote(s))
        {
            s = TrimClauseEdges(s);
        }
        if (s.Length > MaxTextLength || !string.Equals(s, TextRedaction.Redact(s), StringComparison.Ordinal))
        {
            return [];
        }
        if (dictating && !HasOpenQuote(s) && !string.Equals(s, prefix, StringComparison.Ordinal))
        {
            return [s];
        }

        if (!expectReply
            && !contextual
            && prefix is null
            && !IsPrefaceOnly(s)
            && !IsDanglingCondition(s)
            && !SpeechBargeIn.IsBareIncompleteCorrectionStub(s)
            && !IsCandidate(s, hasContext))
        {
            return [];
        }

        var result = new List<string>(2);
        AppTarget? launchApp = AppTargetExtensions.RequestedStart(s, apps);
        if (launchApp is not null && SplitLaunch(s, launchApp) is (string first, string rest))
        {
            result.Add(first);
            s = rest;
            if (s.Length > 0 && !IsUnfinished(s) && !IsCandidate(s, ctx: true) && !IsClarification(s))
            {
                return result;
            }
        }

        if (s.Length == 0)
        {
            return result;
        }
        if (IsUnfinished(s))
        {
            _pending = s;
            _heldAt = ts;
        }
        else
        {
            result.Add(s);
        }
        return result;
    }

    /// <summary>Flushes a held prefix after user silence if it forms a valid instruction.</summary>
    public string? FlushPending(IReadOnlyList<AppTarget> apps, bool hasContext = true, DateTimeOffset? now = null)
    {
        DateTimeOffset ts = now ?? SystemNanoClock.Shared.UtcNow;
        if (ProtectsDictation(ts))
        {
            return null;
        }
        string? raw = GetHeld(ts);
        if (raw is null)
        {
            return null;
        }
        string cleaned = TrimClauseEdges(raw);
        _pending = null;
        _heldAt = null;
        if (cleaned.Length == 0 || IsPrefaceOnly(cleaned) || !string.Equals(cleaned, TextRedaction.Redact(cleaned), StringComparison.Ordinal))
        {
            return null;
        }
        if (IsInstruction(cleaned, hasContext)
            || (hasContext && IsClarification(cleaned))
            || AppTargetExtensions.RequestedStart(cleaned, apps) is not null)
        {
            return cleaned;
        }
        return null;
    }

    /// <summary>Clears any held incomplete prefix.</summary>
    public void Reset()
    {
        _pending = null;
        _heldAt = null;
    }

    /// <summary>Regex-free bounded keyword/prefix check identifying actionable desktop commands.</summary>
    public static bool IsInstruction(string? s, bool hasContext = false)
    {
        if (string.IsNullOrEmpty(s) || s.Length > MaxTextLength)
        {
            return false;
        }

        string lower = s.ToLowerInvariant();
        if (InstructionKeywords.Any(k => lower.Contains(k, StringComparison.Ordinal))
            || s.Contains("检索", StringComparison.Ordinal)
            || s.StartsWith("不对", StringComparison.Ordinal)
            || ScrollRequest.Parse(s) is not null
            || ShortcutRequest.Parse(s) is not null)
        {
            return true;
        }

        ReadOnlySpan<char> beginning = lower.AsSpan().TrimStart();
        string[] connectors = ["然后", "现在", "接着", "接下来", "再"];
        for (int i = 0; i < 6; i++)
        {
            string? c = MatchPrefix(beginning, connectors);
            if (c is null) break;
            beginning = beginning[c.Length..].TrimStart(" \t，,");
        }

        string[] polite = ["请你帮我", "请帮我", "麻烦帮我", "你帮我", "能不能帮我", "麻烦你", "请你", "帮我", "给我", "替我", "麻烦", "请帮", "请给", "能不能", "能否", "请"];
        for (int i = 0; i < 6; i++)
        {
            string? p = MatchPrefix(beginning, polite);
            if (p is null) break;
            beginning = beginning[p.Length..].TrimStart(" \t，,");
        }

        if (beginning.IsEmpty)
        {
            return false;
        }
        if (beginning.SequenceEqual("我想在") || beginning.SequenceEqual("我要在") || beginning.SequenceEqual("我需要在"))
        {
            return true;
        }
        if (beginning.StartsWith("给", StringComparison.Ordinal))
        {
            ReadOnlySpan<char> obj = beginning[1..];
            string[] recActions = ["发", "回", "写", "打", "传", "转", "寄", "送", "分享", "留言", "私信", "看", "播", "点", "搜", "开", "关", "设", "加", "删", "读", "念"];
            if (obj.IsEmpty || obj[0] is '了' or '过' or '出' or '到')
            {
                return false;
            }
            foreach (string a in recActions)
            {
                if (obj.Contains(a, StringComparison.Ordinal))
                {
                    return true;
                }
            }
            return false;
        }
        if (beginning.StartsWith("继续", StringComparison.Ordinal))
        {
            beginning = beginning[2..].TrimStart(" \t，,");
            if (beginning.IsEmpty || beginning.SequenceEqual("吧"))
            {
                return hasContext;
            }
        }
        foreach (string view in new[] { "你看一下", "你看看", "看一下", "看看", "查看", "看" })
        {
            if (beginning.StartsWith(view, StringComparison.Ordinal))
            {
                return beginning.Length > view.Length || hasContext;
            }
        }

        return MatchPrefix(beginning, LeadWords) is not null;
    }

    private string? GetHeld(DateTimeOffset now)
    {
        if (_pending is null || !_heldAt.HasValue)
        {
            return null;
        }
        return (now - _heldAt.Value) < HeldTtl ? _pending : null;
    }

    private static bool CanInterpretVisually(string? raw)
    {
        string trimmed = TextRedaction.Trimmed(raw);
        if (trimmed.Length is 0 or > 400
            || !string.Equals(trimmed, TextRedaction.Redact(trimmed), StringComparison.Ordinal)
            || AmbientMarkers.Any(m => trimmed.Contains(m, StringComparison.Ordinal)))
        {
            return false;
        }
        string norm = TranscriptCursor.Normalized(trimmed);
        return norm.Length >= 2 && !Fillers.Contains(norm, StringComparer.Ordinal);
    }

    private static bool IsPrefaceOnly(string s)
    {
        ReadOnlySpan<char> phrase = TranscriptCursor.Normalized(s).AsSpan();
        if (phrase.IsEmpty)
        {
            return false;
        }
        for (int i = 0; i < 8; i++)
        {
            string? word = MatchPrefix(phrase, Prefaces);
            if (word is null) break;
            phrase = phrase[word.Length..];
        }
        return phrase.IsEmpty;
    }

    private static string? MatchPrefix(ReadOnlySpan<char> span, string[] candidates)
    {
        foreach (string candidate in candidates)
        {
            if (span.StartsWith(candidate, StringComparison.Ordinal))
            {
                return candidate;
            }
        }
        return null;
    }

    private static bool HasOpenQuote(string s)
    {
        var stack = new Stack<char>();
        foreach (char ch in s)
        {
            if (stack.Count > 0 && ch == stack.Peek())
            {
                stack.Pop();
            }
            else
            {
                char? close = ch switch
                {
                    '“' => '”',
                    '‘' => '’',
                    '「' => '」',
                    '『' => '』',
                    '《' => '》',
                    '"' => '"',
                    _ => null,
                };
                if (close.HasValue)
                {
                    stack.Push(close.Value);
                }
            }
        }
        return stack.Count > 0;
    }

    private static bool IsUnfinishedBaJiangClause(string raw)
    {
        string s = TrimClauseEdges(SpokenPrefix.Clean(raw));
        for (int i = 0; i < 6; i++)
        {
            string? lead = Prefaces.FirstOrDefault(p => s.StartsWith(p, StringComparison.Ordinal))
                ?? Fillers.FirstOrDefault(f => s.StartsWith(f, StringComparison.Ordinal));
            if (lead is null) break;
            s = TrimClauseEdges(s[lead.Length..]);
        }
        if ((!s.StartsWith('把') && !s.StartsWith('将'))
            || new[] { "把握", "把手", "把柄", "把戏", "将来", "将军", "将近" }
                .Any(w => s.StartsWith(w, StringComparison.Ordinal)))
        {
            return false;
        }

        string afterPrep = TrimClauseEdges(s[1..]);
        if (afterPrep.Length <= 1)
        {
            return true;
        }
        string predicateZone = afterPrep[1..];
        return !BaPredicateMarkers.Any(m => predicateZone.Contains(m, StringComparison.Ordinal));
    }

    private bool IsUnfinished(string s)
    {
        if (HasOpenQuote(s)) return true;
        if (s.Length > 0 && "”’」』》\"".Contains(s[^1])) return false;

        string phrase = TranscriptCursor.Normalized(s);
        if (phrase.Length == 0) return false;
        if (IsPrefaceOnly(s)
            || IsUnfinishedBaJiangClause(s)
            || IsDanglingCondition(s)
            || SpeechBargeIn.IsBareIncompleteCorrectionStub(s))
        {
            return true;
        }
        if (DictationLeads.Any(d => phrase.EndsWith(d, StringComparison.Ordinal))) return true;

        int ordinal = phrase.LastIndexOf('第');
        if (ordinal >= 0 && ordinal + 1 < phrase.Length
            && phrase[(ordinal + 1)..].All(static c => char.IsDigit(c) || "一二三四五六七八九十百千万零两".Contains(c)))
        {
            string head = phrase[..ordinal];
            if (new[] { "选", "选择", "点击", "点开", "打开", "播放", "看", "想看", "要看" }.Any(h => head.EndsWith(h, StringComparison.Ordinal))
                || ((head.Contains("播放", StringComparison.Ordinal) || head.Contains('看'))
                    && !DictationLeads.Any(d => head.Contains(d, StringComparison.Ordinal))))
            {
                return true;
            }
        }

        if (new[] { "然后播放", "接着播放", "再帮我播放", "然后帮我播放", "然后我想看", "然后我要看", "然后看" }
            .Any(t => phrase.EndsWith(t, StringComparison.Ordinal) && phrase.Length > t.Length)
            && !DictationLeads.Any(d => phrase.Contains(d, StringComparison.Ordinal)))
        {
            return true;
        }

        if (phrase.EndsWith('的')
            && new[] { "搜索", "搜一下", "检索", "查找", "播放", "帮我找", "想看", "要看", "需要看", "帮我看", "打开", "点击", "点开" }
                .Any(t => phrase.Contains(t, StringComparison.Ordinal)))
        {
            return true;
        }

        string? matchedVerb = TrailingIncompleteVerbs.FirstOrDefault(v => phrase.EndsWith(v, StringComparison.Ordinal));
        if (matchedVerb is not null)
        {
            bool conditionalReferent = matchedVerb is "打开" or "帮我打开" or "请打开" or "给我打开" or "打开一下" or "点击" or "点一下" or "点开";
            if (!(conditionalReferent && SpeechSteering.IsConditionalFollowUp(s)))
            {
                return true;
            }
        }
        if (phrase == "看" || phrase.EndsWith("帮我看", StringComparison.Ordinal)) return true;
        if (phrase.EndsWith('搜'))
        {
            string before = phrase[..^1];
            if (before.Length == 0 || IsPrefaceOnly(before)
                || new[] { "里", "里面", "站内", "中", "上" }.Any(x => before.EndsWith(x, StringComparison.Ordinal)))
            {
                return true;
            }
        }

        var parsed = AppTargetExtensions.ParseLaunchText(s);
        return parsed.Explicit && parsed.Remainder.Length == 0;
    }

    private string JoinClauses(string left, string right)
    {
        string cleanRight = right;
        if (!HasOpenQuote(left) && !DictationLeads.Any(d => TranscriptCursor.Normalized(left).EndsWith(d, StringComparison.Ordinal)))
        {
            foreach (string filler in new[] { "呃，", "呃,", "嗯，", "嗯,", "啊，", "啊," })
            {
                if (cleanRight.StartsWith(filler, StringComparison.Ordinal))
                {
                    cleanRight = cleanRight[filler.Length..].TrimStart();
                    break;
                }
            }
        }
        if (left.Length > 0 && cleanRight.Length > 0
            && char.IsDigit(left[^1]) && char.IsDigit(cleanRight[0])
            && left.Contains('第'))
        {
            return left + cleanRight;
        }
        string glue = left.Length > 0 && cleanRight.Length > 0 && char.IsAscii(left[^1]) && char.IsAscii(cleanRight[0]) ? " " : string.Empty;
        return left + glue + cleanRight;
    }

    private static (string First, string Remainder)? SplitLaunch(string s, AppTarget app)
    {
        if (!AppTargetExtensions.ParseLaunchText(s).Explicit)
        {
            return null;
        }
        string[] links = ["然后", "接下来", "接着", "再帮我", "再搜索", "再输入"];
        int maxScan = Math.Min(s.Length, 151);
        for (int i = 1; i < maxScan; i++)
        {
            char ch = s[i];
            if ("“「『《\"‘".Contains(ch))
            {
                return null;
            }
            bool punct = "，,。；;".Contains(ch);
            if (!punct && ch is not ('然' or '接' or '再'))
            {
                continue;
            }
            ReadOnlySpan<char> rest = s.AsSpan(i).TrimStart(" \t，,。；;");
            string? link = MatchPrefix(rest, links);
            if (link is not null)
            {
                int skipLen = link.StartsWith('再') ? 1 : link.Length;
                rest = rest[skipLen..];
            }
            else
            {
                if (!punct) continue;
                ReadOnlySpan<char> req = rest;
                foreach (string w in new[] { "请你", "请", "麻烦你", "麻烦", "帮我", "给我", "替我" })
                {
                    if (req.StartsWith(w, StringComparison.Ordinal))
                    {
                        req = req[w.Length..];
                        break;
                    }
                }
                if (MatchPrefix(req, ["搜", "检索", "查找", "播放", "点播", "我想看", "我要看", "我需要看", "想看", "要看", "看", "点击", "点开", "选择", "新建"]) is null)
                {
                    continue;
                }
            }

            string first = TrimClauseEdges(s[..i]);
            if (!app.OnlyLaunch(first))
            {
                continue;
            }
            string next = TrimClauseEdges(rest.ToString());
            if (new[] { "不对", "不是", "取消", "不要", "别", "说错", "改成", "换成" }
                .Any(n => next.StartsWith(n, StringComparison.Ordinal)))
            {
                return null;
            }
            return (first, app.OnlyLaunch(next) ? string.Empty : next);
        }
        return null;
    }

    private static string TrimClauseEdges(string value) =>
        value.Trim(' ', '\t', '\r', '\n', '，', ',', '。', '！', '？', '!', '?', '；', ';');
}
