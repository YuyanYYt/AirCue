using System.Text;
using AirCue.Core.Domain;
using AirCue.Core.Live;

namespace AirCue.Core.Routing;

/// <summary>Result of checking whether a field value ends with inline autocomplete.</summary>
public sealed record AutocompleteCheck(
    bool CanStrip,
    string Reason,
    int ValueLength,
    int SelectionLocation,
    int SelectionLength);

/// <summary>
/// Search field and result evidence helpers mirroring macOS <c>SearchEvidence</c>.
/// </summary>
public static class SearchEvidence
{
    private static readonly char[] EdgeChars = [' ', '\t', '\r', '\n', '\u200B', '\uFEFF'];
    private static readonly char[] InvisibleChars = ['\u200B', '\uFEFF'];

    /// <summary>Exact query match ignoring outer whitespace and zero-width markers.</summary>
    public static bool QueryMatches(string? text, string? expected)
    {
        string target = (expected ?? string.Empty).Trim(EdgeChars);
        return target.Length > 0 && string.Equals((text ?? string.Empty).Trim(EdgeChars), target, StringComparison.Ordinal);
    }

    /// <summary>Strictly validates a trailing inline-autocomplete suffix selection.</summary>
    public static AutocompleteCheck InspectTrailingAutocomplete(
        string value,
        int? selectionStartUtf16,
        int? selectionLengthUtf16,
        string expected)
    {
        string safeValue = value ?? string.Empty;
        string target = (expected ?? string.Empty).Trim(EdgeChars);
        int total = safeValue.Length;

        if (!selectionStartUtf16.HasValue || !selectionLengthUtf16.HasValue)
        {
            return new AutocompleteCheck(false, "no_sel_range", total, -1, -1);
        }
        int loc = selectionStartUtf16.Value;
        int len = selectionLengthUtf16.Value;
        if (loc < 0 || len < 0)
        {
            return new AutocompleteCheck(false, "negative_sel", total, loc, len);
        }
        if (len == 0)
        {
            return new AutocompleteCheck(false, "empty_sel", total, loc, 0);
        }
        if (loc == 0)
        {
            return new AutocompleteCheck(false, "full_or_leading_sel", total, 0, len);
        }
        if (loc > total || len > total - loc)
        {
            return new AutocompleteCheck(false, "oob_sel", total, loc, len);
        }
        if (len != total - loc)
        {
            return new AutocompleteCheck(false, "non_trailing_sel", total, loc, len);
        }
        if (loc < total && char.IsLowSurrogate(safeValue[loc]))
        {
            return new AutocompleteCheck(false, "split_boundary", total, loc, len);
        }
        if (target.Length == 0)
        {
            return new AutocompleteCheck(false, "empty_query", total, loc, len);
        }

        string prefix = safeValue[..loc].Trim(InvisibleChars);
        if (string.Equals(prefix, target, StringComparison.Ordinal))
        {
            return new AutocompleteCheck(true, "trailing_autocomplete", total, loc, len);
        }

        string reason = string.Equals(prefix, target, StringComparison.OrdinalIgnoreCase) ? "case_diff"
            : prefix.StartsWith("https://", StringComparison.OrdinalIgnoreCase) || prefix.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ? "scheme_prefix"
            : prefix.StartsWith("www.", StringComparison.OrdinalIgnoreCase) ? "www_prefix"
            : "prefix_mismatch";
        return new AutocompleteCheck(false, reason, total, loc, len);
    }

    /// <summary>True when a control role/label/geometry qualifies as a search input.</summary>
    public static bool EligibleEditor(ControlRole role, string label, string identifier, ScreenRect rect, bool webPage = false)
    {
        string hint = $"{label} {identifier}".ToLowerInvariant();
        if (webPage)
        {
            return role is ControlRole.TextField or ControlRole.SearchField or ControlRole.ComboBox or ControlRole.TextArea
                && rect.Width >= 62 && rect.Height is >= 11 and <= 120
                && !new[] { "地址栏", "address", "密码", "password", "url", "邮箱", "email", "登录", "验证码" }
                    .Any(k => hint.Contains(k, StringComparison.Ordinal));
        }

        return role is ControlRole.TextField or ControlRole.SearchField or ControlRole.ComboBox
            && rect.Width >= 62 && rect.Height is >= 11 and <= 82
            && !new[] { "message", "chat", "地址", "消息", "发送", "address", "密码", "password", "url", "评论", "comment", "filter", "邮箱", "email", "登录", "验证码" }
                .Any(k => hint.Contains(k, StringComparison.Ordinal));
    }

    /// <summary>True when <paramref name="point"/> lies within <paramref name="rect"/> with 2px tolerance.</summary>
    public static bool EditorContains(ScreenPoint point, ScreenRect rect) => rect.InsetBy(-2, -2).Contains(point);

    /// <summary>True when an automation ID / identifier names a search box.</summary>
    public static bool IsSearchIdentifier(string? raw)
    {
        if (string.IsNullOrEmpty(raw))
        {
            return false;
        }
        string[] tokens = raw.ToLowerInvariant().Split([' ', '\t', '_', '.', '-'], StringSplitOptions.RemoveEmptyEntries);
        return tokens.Any(static t => t is "search" or "searchinput" or "searchbox" or "searchfield");
    }

    /// <summary>True when visible text is a bare search placeholder prompt.</summary>
    public static bool MatchesPrompt(string? value)
    {
        string label = TextRedaction.Trimmed(value).ToLowerInvariant().Trim(' ', '。', '，', ',', '！', '!', '？', '?', '…', '.');
        return label is "搜索" or "查找" or "搜全网" or "搜一搜" or "搜一下" or "检索" or "搜尋" or "尋找"
            or "搜索内容" or "搜索关键词" or "输入关键词" or "请输入关键词" or "输入搜索词" or "输入关键字" or "请输入关键字"
            or "search" or "find" or "search here" or "enter keywords";
    }

    /// <summary>True when <paramref name="button"/> sits adjacent to the right edge of <paramref name="input"/>.</summary>
    public static bool Adjacent(ScreenRect input, ScreenRect button)
    {
        double gap = button.MinX - input.MaxX;
        return input.Width >= 70 && input.Height is >= 12 and <= 78
            && button.Width <= 180 && button.Height <= 90
            && Math.Abs(input.MidY - button.MidY) <= Math.Max(6, Math.Min(input.Height, button.Height) * 0.4)
            && gap >= -Math.Min(36, button.Width)
            && gap <= Math.Max(35, input.Height * 1.3);
    }

    /// <summary>True when <paramref name="value"/> explicitly reports search results or no matches for <paramref name="query"/>.</summary>
    public static bool ExplicitResult(string? value, string? query)
    {
        string label = RemoveWhitespace((value ?? string.Empty).ToLowerInvariant());
        string term = RemoveWhitespace((query ?? string.Empty).ToLowerInvariant());
        if (term.Length == 0 || !label.Contains(term, StringComparison.Ordinal) || !IsResultReport(label))
        {
            return false;
        }
        return new[] { "已搜索", "搜索结果", "查找结果", "检索结果", "搜寻结果", "搜尋結果", "resultsfor", "searchresults", "未找到", "没有找到", "找不到", "无匹配", "noresults" }
            .Any(k => label.Contains(k, StringComparison.Ordinal));
    }

    /// <summary>True when every whitespace-delimited term in <paramref name="query"/> appears in <paramref name="value"/>.</summary>
    public static bool IncludesTerms(string? value, string? query)
    {
        if (string.IsNullOrWhiteSpace(query) || string.IsNullOrEmpty(value))
        {
            return false;
        }
        string[] terms = query.ToLowerInvariant().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        string label = value.ToLowerInvariant();
        return terms.Length > 0 && terms.All(t => label.Contains(t, StringComparison.Ordinal));
    }

    /// <summary>True when at least two distinct interactive result rows match <paramref name="query"/>.</summary>
    public static bool ConfirmedRows(IReadOnlyList<AccessibilityItem> items, string query)
    {
        var rows = items.Where(item =>
            item.CanPress
            && item.Role is ControlRole.Link or ControlRole.Button or ControlRole.MenuButton
            && item.Frame.Height is >= 12 and <= 160
            && IsResultReport(item.Label)
            && IncludesTerms(item.Label, query)
            && (PlaybackIntent.IsControl(item)
                || (item.Label.Length >= query.Length + 4 && HasMediaMetadata(item.Label)))).ToList();

        if (rows.Count < 2)
        {
            return false;
        }
        AccessibilityItem first = rows[0];
        return rows.Skip(1).Any(r =>
            !string.Equals(r.Label, first.Label, StringComparison.Ordinal)
            && Math.Abs(r.Frame.MidY - first.Frame.MidY) > 18);
    }

    /// <summary>True when <paramref name="text"/> expresses zero search hits.</summary>
    public static bool NoMatches(string? text)
    {
        string s = (text ?? string.Empty).ToLowerInvariant();
        return new[] { "没有找到", "未找到", "没有搜索结果", "暂无结果", "无搜索结果", "没有匹配", "无匹配", "未显示", "没有显示", "未看到", "没有看到", "no results", "no matches" }
            .Any(k => s.Contains(k, StringComparison.Ordinal));
    }

    /// <summary>False for suggestions, search history, or loading indicators.</summary>
    public static bool IsResultReport(string? text)
    {
        string s = (text ?? string.Empty).ToLowerInvariant();
        if (s.Length == 0)
        {
            return false;
        }
        return !new[] { "最近搜索", "历史搜索", "搜索历史", "搜索记录", "热搜榜", "搜索建议", "联想词", "联想下拉", "正在搜索", "加载中", "猜你想搜", "仍在加载", "尚未加载", "未显示结果", "未看到结果", "recent searches", "search history", "suggestions" }
            .Any(k => s.Contains(k, StringComparison.Ordinal));
    }

    private static bool HasMediaMetadata(string label)
    {
        for (int i = 0; i < label.Length; i++)
        {
            char c = label[i];
            if (c == ':' && i >= 1 && i + 2 < label.Length
                && char.IsAsciiDigit(label[i - 1])
                && char.IsAsciiDigit(label[i + 1])
                && char.IsAsciiDigit(label[i + 2]))
            {
                return true;
            }
            if (c is '·' or '•')
            {
                int j = i + 1;
                while (j < label.Length && char.IsWhiteSpace(label[j])) j++;
                if (j < label.Length) return true;
            }
            if (c == '次' && i >= 1 && i + 2 < label.Length
                && label[i + 1] == '播' && label[i + 2] == '放'
                && char.IsAsciiDigit(label[i - 1]))
            {
                return true;
            }
        }
        return false;
    }

    private static string RemoveWhitespace(string value)
    {
        var sb = new StringBuilder(value.Length);
        foreach (char c in value)
        {
            if (!char.IsWhiteSpace(c)) sb.Append(c);
        }
        return sb.ToString();
    }
}

/// <summary>Window quadrant hint for disambiguating repeated button labels.</summary>
public enum SpatialRegion
{
    /// <summary>Entire window.</summary>
    Any,
    /// <summary>Left 45%.</summary>
    Left,
    /// <summary>Right 45%.</summary>
    Right,
    /// <summary>Top 42%.</summary>
    Top,
    /// <summary>Bottom 42%.</summary>
    Bottom,
}

/// <summary>Helper extensions for <see cref="SpatialRegion"/>.</summary>
public static class SpatialRegionExtensions
{
    /// <summary>Projects the region sub-rectangle within <paramref name="bounds"/>.</summary>
    public static ScreenRect SubrectOf(this SpatialRegion region, ScreenRect bounds) => region switch
    {
        SpatialRegion.Left => new ScreenRect(bounds.MinX, bounds.MinY, bounds.Width * 0.45, bounds.Height),
        SpatialRegion.Right => new ScreenRect(bounds.MinX + bounds.Width * 0.55, bounds.MinY, bounds.Width * 0.45, bounds.Height),
        SpatialRegion.Top => new ScreenRect(bounds.MinX, bounds.MinY, bounds.Width, bounds.Height * 0.42),
        SpatialRegion.Bottom => new ScreenRect(bounds.MinX, bounds.MinY + bounds.Height * 0.58, bounds.Width, bounds.Height * 0.42),
        _ => bounds,
    };

    /// <summary>True when <paramref name="point"/> lies within this sub-region of <paramref name="bounds"/>.</summary>
    public static bool Contains(this SpatialRegion region, ScreenPoint point, ScreenRect bounds) =>
        region.SubrectOf(bounds).Contains(point);
}

/// <summary>
/// Regex-free parser for direct single-target clicks mirroring <c>ClickRequest</c>.
/// </summary>
public static class ClickRequest
{
    private static readonly string[] ClickVerbs = ["点击一下", "点一下", "点击", "单击", "点开", "点", "click "];
    private static readonly string[] NonSingleCompounds = ["点播", "点歌", "点餐", "点菜", "点外卖", "点评", "点单"];
    private static readonly string[] Disqualifiers =
    [
        "，", ",", "；", ";", "。", "然后", "接着", "再点", "两次", "三次", "双击", "两下", "三下",
        "和", "并", "依次", "分别", "全部", "每一", "输入", "拖动", "打开后", "之后", "以后", "的同时", "发给", "再发", "一下再", "再选",
    ];

    private static readonly (string[] Prefixes, SpatialRegion Region)[] RegionPrefixes =
    [
        (["左侧栏里的", "侧边栏里的", "左侧栏的", "侧边栏的", "左侧的", "左边的", "左栏的", "侧栏的", "左侧栏", "侧边栏", "左侧", "左边", "左栏", "侧栏"], SpatialRegion.Left),
        (["右侧栏的", "右侧的", "右边的", "右栏的", "右侧", "右边", "右栏"], SpatialRegion.Right),
        (["顶部栏的", "顶栏的", "顶部的", "顶部栏", "顶栏", "顶部"], SpatialRegion.Top),
        (["底部栏的", "底栏的", "底部的", "底部栏", "底栏", "底部"], SpatialRegion.Bottom),
        (["上面的", "上方的", "下面的", "下方的", "上面", "上方", "下面", "下方"], SpatialRegion.Any),
    ];

    /// <summary>Parses a single unambiguous named click target (excluding ordinals and nested relational paths).</summary>
    public static (string Name, SpatialRegion Region)? NamedTarget(string? goal)
    {
        if (string.IsNullOrWhiteSpace(goal))
        {
            return null;
        }
        var (isExplicit, rest) = AppTargetExtensions.ParseLaunchText(goal);
        string scopedRest = StripScopedAppPrefix(rest);
        if (isExplicit || !IsSingle(goal))
        {
            return null;
        }

        string? verb = ClickVerbs.FirstOrDefault(v => scopedRest.StartsWith(v, StringComparison.OrdinalIgnoreCase));
        if (verb is null)
        {
            return null;
        }

        string raw = TextRedaction.Trimmed(scopedRest[verb.Length..]);
        SpatialRegion region = SpatialRegion.Any;
        foreach (var (prefixes, reg) in RegionPrefixes)
        {
            string? hit = prefixes.FirstOrDefault(p => raw.StartsWith(p, StringComparison.Ordinal));
            if (hit is not null)
            {
                region = reg;
                raw = TextRedaction.Trimmed(raw[hit.Length..]);
                break;
            }
        }

        if (new[] { "下面的", "上面的", "下方的", "上方的", "里面的", "里边的", "下的", "里的" }
            .Any(q => raw.Contains(q, StringComparison.Ordinal)))
        {
            return null;
        }

        foreach (string lead in new[] { "这个", "那个", "一下" })
        {
            if (raw.StartsWith(lead, StringComparison.Ordinal) && raw.Length > lead.Length)
            {
                raw = TextRedaction.Trimmed(raw[lead.Length..]);
            }
        }

        raw = raw.Trim('“', '”', '「', '」', '"', '\'', '‘', '’', ' ');
        foreach (string suffix in new[] { "这个按钮", "那个按钮", "按钮", "选项", "标签页", "标签", "菜单", "图标", "栏目", "入口", "吧", "一下", "啊" })
        {
            if (raw.Length > suffix.Length && raw.EndsWith(suffix, StringComparison.Ordinal))
            {
                raw = raw[..^suffix.Length].Trim('“', '”', '「', '」', '"', '\'', '‘', '’', ' ');
                break;
            }
        }

        if (raw.Length == 0
            || raw is "这里" or "那里" or "这个" or "那个" or "它" or "他" or "她"
            || ContainsOrdinal(raw)
            || IsExplicitWindowButtonCommand(rest))
        {
            return null;
        }

        return (raw, region);
    }

    /// <summary>Finds a unique pressable AX item matching the exact named target.</summary>
    public static AccessibilityItem? NamedButton(string? goal, IReadOnlyList<AccessibilityItem> items, ScreenRect? bounds = null)
    {
        var target = NamedTarget(goal);
        if (!target.HasValue)
        {
            return null;
        }

        AccessibilityItem? unique = null;
        foreach (AccessibilityItem item in items)
        {
            if (!item.CanPress || item.WindowControl
                || item.Role is not (ControlRole.Button or ControlRole.Tab or ControlRole.RadioButton
                    or ControlRole.Link or ControlRole.CheckBox or ControlRole.Switch))
            {
                continue;
            }
            if (!string.Equals(TextRedaction.Trimmed(item.Label), target.Value.Name, StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }
            if (bounds.HasValue && !target.Value.Region.Contains(item.Frame.Center, bounds.Value))
            {
                continue;
            }
            if (unique is not null)
            {
                return null;
            }
            unique = item;
        }
        return unique;
    }

    /// <summary>True when <paramref name="goal"/> requests clicking an ordinal search/list item.</summary>
    public static bool IsOrdinal(string? goal)
    {
        if (string.IsNullOrWhiteSpace(goal))
        {
            return false;
        }
        string text = AppTargetExtensions.ParseLaunchText(goal).Remainder;
        if (new[] { "窗口", "标签页", "选项卡", "最小化", "最大化", "关闭", "全屏", "退出", "输入", "发送" }
            .Any(t => text.Contains(t, StringComparison.Ordinal))
            || text.EndsWith("多集", StringComparison.Ordinal)
            || text.EndsWith("多话", StringComparison.Ordinal)
            || SearchSequence.ParseEpisodeLabel(goal) is not null)
        {
            return false;
        }

        int verbIdx = SearchSyntax.FirstVerbIndex(text);
        int ordIdx = text.IndexOf('第');
        if (verbIdx >= 0 && ordIdx >= 0 && verbIdx < ordIdx)
        {
            return false;
        }

        return ContainsOrdinal(text) && (IsSingle(goal) || PlaybackIntent.IsFirst(goal) || HasOrdinalActionPrefix(text));
    }

    /// <summary>True when a click target lies inside the top chrome/titlebar area.</summary>
    public static bool IsNavigationArea(ScreenPoint point, ScreenRect bounds)
    {
        double top = point.Y - bounds.MinY;
        return top < Math.Min(42, bounds.Height * 0.08) || (point.X - bounds.MinX < 105 && top < 55);
    }

    /// <summary>True when a single-click target violates chrome or ordinal protection rules.</summary>
    public static bool IsInvalidTarget(string? goal, bool ordinal, ScreenPoint point, ScreenRect bounds, bool isWindowButton)
    {
        if (ordinal && IsNavigationArea(point, bounds))
        {
            return true;
        }
        if (!isWindowButton)
        {
            return false;
        }
        string text = AppTargetExtensions.ParseLaunchText(goal).Remainder.ToLowerInvariant();
        return ordinal || !IsExplicitWindowButtonCommand(text);
    }

    /// <summary>True when <paramref name="goal"/> is a single direct click without chained actions.</summary>
    public static bool IsSingle(string? goal)
    {
        if (string.IsNullOrWhiteSpace(goal))
        {
            return false;
        }
        var (isExplicit, rest) = AppTargetExtensions.ParseLaunchText(goal);
        if (rest.Length is 0 or > 55)
        {
            return false;
        }
        if (isExplicit)
        {
            return goal.Contains("打开", StringComparison.Ordinal) && IsSingleExplicitResultOrdinal(rest);
        }

        string text = StripScopedAppPrefix(rest);
        if (text.StartsWith("我们", StringComparison.Ordinal) || text.StartsWith("咱们", StringComparison.Ordinal))
        {
            text = text[2..];
            if (text.StartsWith('再'))
            {
                text = text[1..];
            }
        }

        if (NonSingleCompounds.Any(c => text.StartsWith(c, StringComparison.Ordinal)))
        {
            return false;
        }

        string? verb = ClickVerbs.FirstOrDefault(v => text.StartsWith(v, StringComparison.OrdinalIgnoreCase));
        string tail;
        if (verb is not null)
        {
            tail = TextRedaction.Trimmed(text[verb.Length..]);
        }
        else if (text.StartsWith("选择第", StringComparison.Ordinal) || text.StartsWith("选第", StringComparison.Ordinal))
        {
            tail = text;
        }
        else
        {
            return false;
        }

        return tail.Length > 0 && !Disqualifiers.Any(d => tail.Contains(d, StringComparison.Ordinal));
    }

    private static string StripScopedAppPrefix(string rest)
    {
        if (ClickVerbs.Any(v => rest.StartsWith(v, StringComparison.OrdinalIgnoreCase)) || rest.StartsWith('点'))
        {
            return rest;
        }
        foreach (string loc in new[] { "里面", "里边", "里", "中", "上" })
        {
            foreach (string verb in ClickVerbs)
            {
                int idx = rest.IndexOf(loc + verb, StringComparison.OrdinalIgnoreCase);
                if (idx > 0 && idx <= 24)
                {
                    string head = TextRedaction.Trimmed(rest[..idx]);
                    if (head.Length > 0 && !new[] { "，", ",", "。", "；", ";", "搜索", "输入", "打开", "播放", "发送", "然后", "接着" }
                        .Any(b => head.Contains(b, StringComparison.Ordinal)))
                    {
                        return TextRedaction.Trimmed(rest[(idx + loc.Length)..]);
                    }
                }
            }
        }
        return rest;
    }

    private static bool IsOrdinalDigit(char c) => "一二三四五六七八九十0123456789".Contains(c);

    private static bool ContainsOrdinal(string text)
    {
        for (int i = 0; i + 1 < text.Length; i++)
        {
            if (text[i] == '第' && IsOrdinalDigit(text[i + 1]))
            {
                return true;
            }
        }
        return false;
    }

    private static bool HasOrdinalActionPrefix(string text)
    {
        string[] verbs = ["点击", "点开", "单击", "点一下", "播放", "选择"];
        for (int i = 0; i < text.Length; i++)
        {
            ReadOnlySpan<char> sub = text.AsSpan(i);
            foreach (string v in verbs)
            {
                if (sub.StartsWith(v, StringComparison.Ordinal))
                {
                    ReadOnlySpan<char> after = sub[v.Length..].TrimStart();
                    if (after.Length >= 2 && after[0] == '第' && IsOrdinalDigit(after[1]))
                    {
                        return true;
                    }
                }
            }
        }
        return false;
    }

    private static bool IsExplicitWindowButtonCommand(string text)
    {
        string lower = text.ToLowerInvariant();
        if (new[] { "关闭", "关掉", "关了", "关上", "还没关", "没关", "退出", "最小化", "最大化", "缩放窗口", "进入全屏", "退出全屏", "全屏", "close", "minimise", "minimize", "maximise", "maximize", "full screen", "quit" }
            .Any(k => lower.Contains(k, StringComparison.Ordinal)))
        {
            return true;
        }
        ReadOnlySpan<char> r = lower.AsSpan();
        foreach (string verb in new[] { "点一下", "点击", "单击", "按下", "点" })
        {
            if (r.StartsWith(verb, StringComparison.Ordinal))
            {
                r = r[verb.Length..].TrimStart();
                break;
            }
        }
        if (r.StartsWith("左上角的", StringComparison.Ordinal)) r = r[4..];
        else if (r.StartsWith("左上角", StringComparison.Ordinal)) r = r[3..];
        if (r.StartsWith("窗口的", StringComparison.Ordinal)) r = r[3..];
        else if (r.StartsWith("窗口", StringComparison.Ordinal)) r = r[2..];

        foreach (string t in new[] { "关闭按钮", "关闭窗口", "关闭当前窗口", "最小化", "最大化", "缩放窗口", "进入全屏", "退出全屏", "全屏", "close window", "minimise", "minimize", "maximise", "maximize", "full screen" })
        {
            if (r.StartsWith(t, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    private static bool IsSingleExplicitResultOrdinal(string s)
    {
        if (!s.StartsWith('第'))
        {
            return false;
        }
        ReadOnlySpan<char> rest = s.AsSpan(1);
        int startLen = rest.Length;
        while (!rest.IsEmpty && IsOrdinalDigit(rest[0]))
        {
            rest = rest[1..];
        }
        if (rest.Length == startLen)
        {
            return false;
        }
        if (!rest.IsEmpty && "个条项".Contains(rest[0]))
        {
            rest = rest[1..];
        }
        foreach (string noun in new[] { "搜索结果", "结果", "网站", "链接", "选项", "网页", "条目" })
        {
            if (rest.StartsWith(noun, StringComparison.Ordinal))
            {
                rest = rest[noun.Length..];
                break;
            }
        }
        return rest.IsEmpty;
    }
}

/// <summary>Regex-free syntax helpers keeping action boundaries outside quotes.</summary>
public static class SearchSyntax
{
    /// <summary>Input field noun tokens.</summary>
    public static readonly string[] Fields = ["搜索输入框", "搜索框", "搜索栏", "搜索条", "查找框", "检索框", "输入框", "对话框"];

    /// <summary>Locative suffixes after field nouns.</summary>
    public static readonly string[] Places = ["里面", "里边", "上面", "中", "里", "内", "上"];

    /// <summary>Search action verb prefixes.</summary>
    public static readonly string[] Verbs = ["搜索一下", "查找一下", "找一下", "搜一下", "搜索", "搜一搜", "检索", "查找", "搜", "search for ", "search "];

    private static readonly string[] Nouns = [.. Fields, "搜索引擎"];

    /// <summary>True when quotes/brackets are balanced.</summary>
    public static bool Balanced(string? value)
    {
        if (string.IsNullOrEmpty(value))
        {
            return true;
        }
        var stack = new Stack<char>();
        foreach (char c in value)
        {
            if (stack.Count > 0 && c == stack.Peek())
            {
                stack.Pop();
            }
            else
            {
                char? close = c switch
                {
                    '“' => '”',
                    '「' => '」',
                    '『' => '』',
                    '《' => '》',
                    '"' => '"',
                    '‘' => '’',
                    _ => null,
                };
                if (close.HasValue)
                {
                    stack.Push(close.Value);
                }
                else if (c is '”' or '」' or '』' or '》' or '’')
                {
                    return false;
                }
            }
        }
        return stack.Count == 0;
    }

    /// <summary>Extracts the owner prefix before a field noun ("在百度搜索框里" → "在百度").</summary>
    public static string? FieldOwner(string? raw)
    {
        string text = TextRedaction.Trimmed(raw);
        string? place = Places.FirstOrDefault(p => text.EndsWith(p, StringComparison.Ordinal));
        if (place is not null)
        {
            text = TextRedaction.Trimmed(text[..^place.Length]);
        }
        string? field = Fields.FirstOrDefault(f => text.EndsWith(f, StringComparison.Ordinal));
        if (field is null)
        {
            return null;
        }
        text = TextRedaction.Trimmed(text[..^field.Length]);
        if (text.EndsWith('的'))
        {
            text = TextRedaction.Trimmed(text[..^1]);
        }
        return text;
    }

    /// <summary>Finds index of first search verb outside field nouns and quotes, or -1.</summary>
    public static int FirstVerbIndex(string? text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return -1;
        }
        int i = 0;
        while (i < text.Length)
        {
            ReadOnlySpan<char> rest = text.AsSpan(i);
            string? field = null;
            foreach (string n in Nouns)
            {
                if (rest.StartsWith(n, StringComparison.Ordinal))
                {
                    field = n;
                    break;
                }
            }
            if (field is not null)
            {
                i += field.Length;
                continue;
            }
            if (rest[0] is '“' or '「' or '『' or '《' or '"' or '‘')
            {
                return -1;
            }
            foreach (string v in Verbs)
            {
                if (rest.StartsWith(v, StringComparison.OrdinalIgnoreCase))
                {
                    return i;
                }
            }
            i++;
        }
        return -1;
    }
}

/// <summary>Single explicit search command parsed locally without hardcoding apps or providers.</summary>
public sealed record SearchCommand(string Query)
{
    private static readonly string[] MediaNouns = ["电视剧", "电影", "影片", "作品", "歌曲", "音乐", "小说", "文章", "视频", "剧", "歌", "书"];

    /// <summary>Parses a single explicit search command targeting <paramref name="target"/>.</summary>
    public static SearchCommand? Parse(string? goal, AppTarget target)
    {
        ArgumentNullException.ThrowIfNull(target);
        if (string.IsNullOrWhiteSpace(goal))
        {
            return null;
        }

        string s = TextRedaction.Trimmed(SpokenPrefix.Clean(goal)).Trim('，', ',', '。', '！', '？', '?', '；', ';', ' ');
        static bool Strip(ref string value, string[] choices)
        {
            foreach (string token in choices.OrderByDescending(static c => c.Length))
            {
                if (value.StartsWith(token, StringComparison.OrdinalIgnoreCase))
                {
                    value = TextRedaction.Trimmed(value[token.Length..]).Trim('，', ',', '。', '！', '？', '；', ';', ' ');
                    return true;
                }
            }
            return false;
        }

        static void StripPoliteness(ref string value)
        {
            string[] polite = ["接下来", "接着", "然后", "现在", "再", "并且", "并", "麻烦你", "请你", "请", "麻烦", "please ", "你来", "你", "能不能", "能否", "试着", "尝试一下", "尝试", "试试", "替我", "帮我", "给我"];
            for (int i = 0; i < 5; i++)
            {
                if (!Strip(ref value, polite)) break;
            }
        }

        StripPoliteness(ref s);
        string original = s;
        Strip(ref s, ["打开一下", "打开", "切换到", "切到", "在", "使用", "用", "进入", "去"]);
        Strip(ref s, ["我的"]);
        string[] aliases = target.GetAliases().Where(static a => a.Length >= 2).ToArray();
        if (aliases.Length > 0 && Strip(ref s, aliases))
        {
            Strip(ref s, ["应用程序", "应用", "软件", "客户端", "桌面版", "播放器", "浏览器", "视频", "app"]);
            Strip(ref s, ["里面", "中", "里", "上"]);
            StripPoliteness(ref s);
        }
        else
        {
            s = original;
        }

        int verbIdx = SearchSyntax.FirstVerbIndex(s);
        if (verbIdx > 0)
        {
            string location = TextRedaction.Trimmed(s[..verbIdx]).Trim('，', ',', '。', '！', '？', '；', ';', ' ');
            for (int i = 0; i < 4; i++)
            {
                string? suffix = new[] { "然后", "去", "再", "帮我", "请你", "给我" }
                    .FirstOrDefault(x => location.EndsWith(x, StringComparison.Ordinal));
                if (suffix is null) break;
                location = TextRedaction.Trimmed(location[..^suffix.Length]).Trim('，', ',', '。', '！', '？', '；', ';', ' ');
            }
            string? owner = SearchSyntax.FieldOwner(location);
            if (owner is not null && (owner.Length == 0 || owner == "在"))
            {
                s = s[verbIdx..];
            }
        }

        Strip(ref s, ["去"]);
        if (!SearchSyntax.Balanced(s) || !Strip(ref s, SearchSyntax.Verbs))
        {
            return null;
        }

        if (s.StartsWith("索框", StringComparison.Ordinal)
            || s.StartsWith("框", StringComparison.Ordinal)
            || s.StartsWith("一下", StringComparison.Ordinal))
        {
            return null;
        }

        if (s.EndsWith('吧') && s.Length >= 3) s = s[..^1];
        if (s.Length >= 4 && s.StartsWith('呃')) s = s[1..];

        if (s.Length is 0 or > 120
            || !string.Equals(TextRedaction.Redact(s), s, StringComparison.Ordinal)
            || s.Contains('\n') || s.Contains('\r')
            || new[] { "然后", "接着", "再帮我", "再打开", "并且", "不要", "再点", "并", "接下来", "是否", "？", "；", ";", "，", ",", "点击", "再输入", "再选择" }
                .Any(b => s.Contains(b, StringComparison.Ordinal)))
        {
            return null;
        }

        if (!target.WebCapable)
        {
            if (s.StartsWith("一首", StringComparison.Ordinal) && (s.EndsWith("的歌", StringComparison.Ordinal) || s.EndsWith("的歌曲", StringComparison.Ordinal)))
            {
                int dropTail = s.EndsWith("的歌曲", StringComparison.Ordinal) ? 3 : 2;
                string inner = s[2..^dropTail];
                if (inner.Length is >= 1 and <= 30 && !ContainsForbiddenTitleChars(inner))
                {
                    s = inner;
                }
            }
            else if (s.EndsWith("的一首歌", StringComparison.Ordinal) || s.EndsWith("的一首歌曲", StringComparison.Ordinal))
            {
                int dropTail = s.EndsWith("的一首歌曲", StringComparison.Ordinal) ? 5 : 4;
                string inner = s[..^dropTail];
                if (inner.Length is >= 1 and <= 30 && !ContainsForbiddenTitleChars(inner))
                {
                    s = inner;
                }
            }
        }

        s = StripQuotedMediaSuffix(s);
        s = SplitPossessiveTitle(s);
        if (s.StartsWith('《') && s.EndsWith('》') && s.Length >= 3)
        {
            string inner = s[1..^1];
            if (!inner.Contains('《') && !inner.Contains('》'))
            {
                s = inner;
            }
        }

        string text = s.Trim(' ', '\t', '「', '」', '“', '”', '"');
        return text.Length == 0 ? null : new SearchCommand(text);
    }

    private static bool ContainsForbiddenTitleChars(string text) =>
        text.IndexOfAny(['《', '》', '“', '”', '「', '」', '"', '的']) >= 0;

    private static string StripQuotedMediaSuffix(string s)
    {
        int close = s.LastIndexOf('》');
        if (close <= 0) return s;
        int open = s[..close].LastIndexOf('《');
        if (open < 0 || s[(open + 1)..close].Contains('《')) return s;
        string tail = s[(close + 1)..].TrimStart();
        if (tail.Length < 3 || (tail[0] is not ('这' or '那')) || !"部个首本篇条".Contains(tail[1])) return s;
        return MediaNouns.Contains(tail[2..], StringComparer.Ordinal) ? s[..(close + 1)] : s;
    }

    private static string SplitPossessiveTitle(string s)
    {
        if (!s.EndsWith('》')) return s;
        int open = s.IndexOf('《');
        if (open <= 0) return s;
        string title = s[(open + 1)..^1];
        if (title.Length == 0 || title.Contains('《') || title.Contains('》')) return s;
        string before = TextRedaction.Trimmed(s[..open]);
        if (!before.EndsWith('的')) return s;
        string owner = before[..^1];
        if (owner.Length is < 1 or > 42 || owner.IndexOfAny(['《', '》', '“', '”', '「', '」', '"']) >= 0) return s;
        return $"{owner} {title}";
    }
}

/// <summary>
/// Search command optionally paired with a follow-up click or episode selection.
/// Uses a pure C# Chinese numeral parser (zero regex, locale-independent).
/// </summary>
public sealed record SearchSequence(SearchCommand Command, string? FollowUp)
{
    private static readonly string[] SepConnectors = ["接下来", "然后", "接着", "并且", "再", "并"];
    private static readonly string[] SepFollowVerbs =
    [
        "我需要看", "我想看", "我要看", "帮我看", "给我看", "替我看", "想看", "要看",
        "点一下", "打开第", "选择第", "点击", "点开", "单击", "选第", "播放", "点播", "观看", "看第",
    ];

    /// <summary>Extracts an exact episode number string (e.g. "631") from an episode request.</summary>
    public static string? ParseEpisodeLabel(string? goal)
    {
        if (string.IsNullOrWhiteSpace(goal))
        {
            return null;
        }
        string raw = TextRedaction.Trimmed(SpokenPrefix.Clean(goal))
            .Trim(' ', '\t', '\r', '\n', '，', ',', '。', '！', '!')
            .TrimEnd('吧', '啊', '呢', '呀', '哦', '呗', '哈');
        if ((!raw.EndsWith('集') && !raw.EndsWith('话')) || !SearchSyntax.Balanced(raw))
        {
            return null;
        }

        string stripped = raw.StartsWith("并且", StringComparison.Ordinal) ? TextRedaction.Trimmed(raw[2..]) : raw;
        var (isExplicit, rest) = AppTargetExtensions.ParseLaunchText(stripped);
        string phrase = string.Concat(rest.Where(static c => !char.IsWhiteSpace(c)));
        if (phrase.Length <= 1)
        {
            return null;
        }
        phrase = phrase[..^1]; // Drop trailing 集 / 话
        if (phrase.StartsWith("的第", StringComparison.Ordinal))
        {
            phrase = phrase[1..];
        }

        string[] mediaVerbs = ["我需要看", "我想看", "我要看", "帮我看", "给我看", "替我看", "想看", "要看", "帮我放", "给我放", "播放一下", "点播", "播放", "观看", "点开", "点击", "选择", "切换到", "跳到", "跳转到", "选", "放", "看"];
        string? verb = mediaVerbs.FirstOrDefault(v => phrase.StartsWith(v, StringComparison.Ordinal));
        if (verb is not null)
        {
            phrase = phrase[verb.Length..].TrimStart('，', ',', ' ');
            foreach (string filler in new[] { "呃", "嗯", "那个" })
            {
                if (phrase.StartsWith(filler, StringComparison.Ordinal))
                {
                    string after = phrase[filler.Length..].TrimStart('，', ',', ' ');
                    if (after.Contains('第'))
                    {
                        phrase = after;
                        break;
                    }
                }
            }
        }

        string[] blockedTitleTokens = ["搜索", "输入", "然后", "回复", "发给", "点击", "不要", "取消", "到", "至", "，", ","];
        int marker = phrase.LastIndexOf('第');
        if (marker >= 0)
        {
            string title = phrase[..marker];
            if (title.Length > 0 && !((verb is not null || isExplicit) && !title.Contains('第')
                && !blockedTitleTokens.Any(b => title.Contains(b, StringComparison.Ordinal))))
            {
                return null;
            }
            phrase = phrase[(marker + 1)..];
        }
        else if (verb is null)
        {
            return null;
        }
        else
        {
            int split = -1;
            for (int i = phrase.Length - 1; i >= 0; i--)
            {
                if (!IsNumberGlyph(phrase[i]))
                {
                    split = i;
                    break;
                }
            }
            if (split >= 0 && split < phrase.Length - 1)
            {
                string title = phrase[..(split + 1)];
                string tail = phrase[(split + 1)..];
                string[] countMarkers = [.. blockedTitleTokens, "多", "共", "一共", "总计", "全", "看了", "更新", "大约", "大概", "左右", "约"];
                if (!countMarkers.Any(b => title.Contains(b, StringComparison.Ordinal)))
                {
                    phrase = tail;
                }
            }
        }

        if (phrase.Length is 0 or > 12)
        {
            return null;
        }

        // Fast path: pure ASCII/full-width digits.
        long asciiValue = 0;
        bool allDigits = true;
        foreach (char c in phrase)
        {
            int d = c switch
            {
                >= '0' and <= '9' => c - '0',
                >= '０' and <= '９' => c - '０',
                _ => -1,
            };
            if (d < 0)
            {
                allDigits = false;
                break;
            }
            asciiValue = asciiValue * 10 + d;
        }
        if (allDigits)
        {
            return asciiValue is >= 1 and <= 999999 ? asciiValue.ToString(System.Globalization.CultureInfo.InvariantCulture) : null;
        }

        // Pure C# Chinese integer numeral parser.
        int? chineseVal = ParseChinesePositiveInteger(phrase);
        return chineseVal is >= 1 and <= 999999
            ? chineseVal.Value.ToString(System.Globalization.CultureInfo.InvariantCulture)
            : null;
    }

    /// <summary>Parses a search command with an optional follow-up click or episode request.</summary>
    public static SearchSequence? Parse(string? goal, AppTarget target, bool allowImplicitWatch = true)
    {
        ArgumentNullException.ThrowIfNull(target);
        if (string.IsNullOrWhiteSpace(goal))
        {
            return null;
        }

        var boundary = FindFollowUpBoundary(goal);
        if (boundary.HasValue)
        {
            string prefix = goal[..boundary.Value.Start];
            string tail = TextRedaction.Trimmed(goal[boundary.Value.End..]);
            string follow = tail.StartsWith("并且", StringComparison.Ordinal) ? TextRedaction.Trimmed(tail[2..]) : tail;
            var words = AppTargetExtensions.ParseLaunchText(follow);
            bool play = PlaybackIntent.IsFirst(follow)
                || ParseEpisodeLabel(follow) is not null
                || (!words.Explicit && words.Remainder is "播放" or "播放它" or "播放这个");
            if (SearchSyntax.Balanced(prefix) && SearchSyntax.Balanced(tail)
                && (ClickRequest.IsSingle(tail) || play))
            {
                SearchCommand? search = SearchCommand.Parse(prefix, target);
                if (search is not null)
                {
                    return new SearchSequence(search, tail);
                }
            }
        }

        SearchCommand? direct = SearchCommand.Parse(goal, target);
        if (direct is not null)
        {
            return new SearchSequence(direct, null);
        }

        return allowImplicitWatch ? ParseDirectWatchEpisode(goal, target) : null;
    }

    /// <summary>Parses a strict positive Chinese integer (1..999999) without regex or locale dependencies.</summary>
    internal static int? ParseChinesePositiveInteger(string raw)
    {
        string s = raw.Replace('〇', '零').Replace('两', '二');
        if (s.Length == 0)
        {
            return null;
        }

        bool hasUnit = s.Any(static c => c is '十' or '百' or '千' or '万');
        if (!hasUnit)
        {
            long acc = 0;
            foreach (char c in s)
            {
                int d = ChineseDigit(c);
                if (d < 0) return null;
                acc = acc * 10 + d;
                if (acc > 999999) return null;
            }
            return acc > 0 ? (int)acc : null;
        }

        long total = 0;
        long section = 0;
        int? currentDigit = null;
        foreach (char c in s)
        {
            int d = ChineseDigit(c);
            if (d >= 0)
            {
                currentDigit = d == 0 ? null : d;
                continue;
            }
            long unit = c switch
            {
                '十' => 10,
                '百' => 100,
                '千' => 1000,
                '万' => 10000,
                _ => -1,
            };
            if (unit < 0)
            {
                return null;
            }
            if (unit == 10000)
            {
                if (currentDigit.HasValue) section += currentDigit.Value;
                total += (section == 0 ? 1 : section) * unit;
                section = 0;
                currentDigit = null;
            }
            else
            {
                long mult = currentDigit ?? 1;
                section += mult * unit;
                currentDigit = null;
            }
        }
        if (currentDigit.HasValue)
        {
            section += currentDigit.Value;
        }
        long final = total + section;
        return final is >= 1 and <= 999999 ? (int)final : null;
    }

    private static int ChineseDigit(char c) => c switch
    {
        '零' => 0, '一' => 1, '二' => 2, '三' => 3, '四' => 4,
        '五' => 5, '六' => 6, '七' => 7, '八' => 8, '九' => 9,
        _ => -1,
    };

    private static bool IsNumberGlyph(char c) =>
        c is (>= '0' and <= '9') or (>= '０' and <= '９')
        or '零' or '〇' or '一' or '二' or '两' or '三' or '四' or '五' or '六' or '七' or '八' or '九'
        or '十' or '百' or '千' or '万';

    private static (int Start, int End)? FindFollowUpBoundary(string goal)
    {
        for (int i = 0; i < goal.Length; i++)
        {
            ReadOnlySpan<char> sub = goal.AsSpan(i);
            int endOffset = -1;
            if ("，,。；;".Contains(sub[0]))
            {
                int skip = 1;
                while (skip < sub.Length && char.IsWhiteSpace(sub[skip])) skip++;
                endOffset = i + skip;
            }
            else
            {
                string? conn = null;
                foreach (string c in SepConnectors)
                {
                    if (sub.StartsWith(c, StringComparison.Ordinal))
                    {
                        conn = c;
                        break;
                    }
                }
                if (conn is not null)
                {
                    endOffset = i + conn.Length;
                }
            }

            if (endOffset >= 0 && endOffset < goal.Length)
            {
                ReadOnlySpan<char> check = goal.AsSpan(endOffset);
                foreach (string lead in new[] { "然后", "接着", "并且", "再" })
                {
                    if (check.StartsWith(lead, StringComparison.Ordinal))
                    {
                        check = check[lead.Length..];
                        break;
                    }
                }
                if (check.StartsWith("帮我", StringComparison.Ordinal))
                {
                    check = check[2..];
                }
                foreach (string v in SepFollowVerbs)
                {
                    if (check.StartsWith(v, StringComparison.Ordinal))
                    {
                        return (i, endOffset);
                    }
                }
            }
        }
        return null;
    }

    private static SearchSequence? ParseDirectWatchEpisode(string goal, AppTarget target)
    {
        string s = TextRedaction.Trimmed(SpokenPrefix.Clean(goal)).Trim('，', ',', '。', '！', '？', '；', ';', '!', ' ');
        if (!SearchSyntax.Balanced(s)
            || new[] { "输入", "写入", "发送", "回复", "发给", "不要", "取消", "搜索" }
                .Any(b => s.Contains(b, StringComparison.Ordinal)))
        {
            return null;
        }

        string[] watchVerbs = ["我需要看", "我想看", "我要看", "帮我看", "给我看", "替我看", "想看", "要看", "帮我播放", "我要播放", "我想播放", "播放一下", "点播", "播放", "观看", "看"];
        string? verb = watchVerbs.FirstOrDefault(v => s.StartsWith(v, StringComparison.Ordinal));
        if (verb is null)
        {
            return null;
        }
        s = TextRedaction.Trimmed(s[verb.Length..]);
        if ((!s.EndsWith('集') && !s.EndsWith('话')))
        {
            return null;
        }
        int marker = s.LastIndexOf('第');
        if (marker <= 0)
        {
            return null;
        }
        string? epNum = ParseEpisodeLabel("播放" + s[marker..]);
        if (epNum is null)
        {
            return null;
        }
        string title = TextRedaction.Trimmed(s[..marker]).TrimEnd('的', '里', '中', ' ');
        if (title.StartsWith('《') && title.EndsWith('》') && title.Length >= 3)
        {
            title = title[1..^1];
        }
        title = title.Trim('「', '」', '“', '”', '"', ' ');
        if (title.Length is 0 or > 60 || title.Contains('第')
            || title.Contains("然后", StringComparison.Ordinal)
            || title.Contains("接着", StringComparison.Ordinal))
        {
            return null;
        }
        _ = target;
        return new SearchSequence(new SearchCommand(title), $"播放第{epNum}集");
    }
}

/// <summary>Focused input region identity mirroring macOS <c>AddressedControl</c>.</summary>
public sealed record AddressedControl(
    ScreenRect Frame,
    int Tag,
    bool VisuallySelected = false,
    ScreenRect? PageBounds = null)
{
    /// <summary>True when both controls refer to the same overlapping input editor.</summary>
    public bool SameEditor(AddressedControl other) => Tag == other.Tag && OverlapsEditor(other);

    /// <summary>True when focus settled on the same horizontal editor row.</summary>
    public bool SameRowAfterFocus(AddressedControl other)
    {
        if (Tag != other.Tag || Math.Abs(Frame.MidY - other.Frame.MidY) >= Math.Max(8, Math.Min(Frame.Height, other.Frame.Height) / 2))
        {
            return false;
        }
        ScreenRect common = Frame.Intersect(other.Frame);
        return !common.IsEmpty && common.Width >= Math.Min(Frame.Width, other.Frame.Width) * 0.45;
    }

    /// <summary>True when editor bounds overlap substantially (tolerating clear buttons and dropdown resizing).</summary>
    public bool OverlapsEditor(AddressedControl other)
    {
        ScreenRect overlap = Frame.Intersect(other.Frame);
        if (overlap.IsEmpty || Math.Min(Frame.Width, other.Frame.Width) <= 0 || Math.Min(Frame.Height, other.Frame.Height) <= 0)
        {
            return false;
        }
        return overlap.Width >= Math.Min(Frame.Width, other.Frame.Width) * 0.68
            && overlap.Height >= Math.Min(Frame.Height, other.Frame.Height) * 0.58
            && Math.Abs(Frame.MidY - other.Frame.MidY) <= Math.Max(10, Math.Min(Frame.Height, other.Frame.Height) * 0.45);
    }
}

/// <summary>Cross-platform browser address-bar and plain-query validation helpers.</summary>
public static class BrowserSearch
{
    /// <summary>True when geometry and metadata match a browser omnibox/address bar.</summary>
    public static bool IsAddressShape(
        string label,
        string identifier,
        ScreenRect rect,
        ScreenRect bounds,
        bool toolbar,
        bool afterShortcut)
    {
        if (!bounds.Contains(rect.Center) || rect.Width < 112 || rect.Height > 90
            || rect.MidY - bounds.MinY > Math.Min(185, Math.Max(105, bounds.Height * 0.25)))
        {
            return false;
        }
        string name = $"{label} {identifier}".ToLowerInvariant();
        if (new[] { "地址", "网址", "智能搜索", "address", "location bar", "url", "omnibox", "smart search", "unifiedfield" }
            .Any(k => name.Contains(k, StringComparison.Ordinal)))
        {
            return true;
        }
        return afterShortcut && toolbar && (TextRedaction.Trimmed(name).Length == 0
            || name.Contains("search", StringComparison.Ordinal)
            || name.Contains("搜索", StringComparison.Ordinal));
    }

    /// <summary>True for blank/new-tab browser window titles.</summary>
    public static bool IsBlankTitle(string? title)
    {
        string t = TextRedaction.Trimmed(title).ToLowerInvariant();
        string[] blanks = ["新标签页", "新建标签页", "新建标签", "起始页", "空白页", "无标题", "new tab", "start page", "about:blank", "blank page", "untitled"];
        return blanks.Any(b => string.Equals(t, b, StringComparison.Ordinal)
            || t.StartsWith(b + " - ", StringComparison.Ordinal)
            || t.StartsWith(b + " — ", StringComparison.Ordinal));
    }

    /// <summary>True when <paramref name="query"/> is safe plain search text (no URI/path prefix, no secrets, no controls).</summary>
    public static bool IsPlainQuery(string? query)
    {
        if (string.IsNullOrEmpty(query) || query.Length > 120)
        {
            return false;
        }
        if (!string.Equals(query, TextRedaction.Redact(query), StringComparison.Ordinal))
        {
            return false;
        }
        foreach (char c in query)
        {
            if (char.IsControl(c))
            {
                return false;
            }
        }
        return !HasUriPrefix(query);
    }

    /// <summary>True when a non-blank window title contains <paramref name="query"/> ignoring whitespace and case.</summary>
    public static bool ResultTitleContains(string? title, string? query)
    {
        static string Norm(string s)
        {
            var sb = new StringBuilder(s.Length);
            foreach (char c in s.ToLowerInvariant())
            {
                if (!char.IsWhiteSpace(c)) sb.Append(c);
            }
            return sb.ToString();
        }
        string term = Norm(query ?? string.Empty);
        return term.Length > 0 && !IsBlankTitle(title) && Norm(title ?? string.Empty).Contains(term, StringComparison.Ordinal);
    }

    private static bool HasUriPrefix(string query)
    {
        ReadOnlySpan<char> s = query.AsSpan().TrimStart();
        if (s.IsEmpty)
        {
            return false;
        }
        if (s[0] == '/' || s.StartsWith("~/", StringComparison.Ordinal) || s.StartsWith("\\\\", StringComparison.Ordinal))
        {
            return true;
        }
        if (!char.IsAsciiLetter(s[0]))
        {
            return false;
        }
        // Windows drive path (e.g. C:\foo) or RFC 3986 URI scheme (e.g. http:, file:).
        for (int i = 1; i < s.Length; i++)
        {
            char ch = s[i];
            if (ch == ':')
            {
                return true;
            }
            if (!(char.IsAsciiLetterOrDigit(ch) || ch is '+' or '.' or '-'))
            {
                return false;
            }
        }
        return false;
    }
}
