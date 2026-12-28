using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Routing;

/// <summary>Relative scroll direction mirroring macOS <c>ScrollRequest.Direction</c>.</summary>
public enum ScrollDirection
{
    /// <summary>Scroll downward (negative vertical delta).</summary>
    Down,
    /// <summary>Scroll upward (positive vertical delta).</summary>
    Up,
    /// <summary>Scroll left (positive horizontal delta).</summary>
    Left,
    /// <summary>Scroll right (negative horizontal delta).</summary>
    Right,
}

/// <summary>
/// Regex-free parser for single relative scroll instructions mirroring <c>ScrollRequest</c>.
/// Leaves multi-step or destination-based requests to the visual planner.
/// </summary>
public sealed record ScrollRequest(ScrollDirection Direction, bool Short)
{
    private static readonly string[] LeadingPrefixes = ["继续", "接着", "再", "稍微", "请", "帮我"];
    private static readonly string[] Prepositions = ["向", "往", "朝"];
    private static readonly string[] ScrollVerbs = ["滑动", "滚动", "滑", "滚", "翻", "浏览"];
    private static readonly string[] Extents = ["一下", "一点点", "一点", "一页", "一屏"];
    private static readonly string[] RepeatFillers = ["你好呀", "你好啊", "您好", "你好", "嗨", "喂", "好的", "好", "嗯", "呃", "那个", "那么", "那就"];
    private static readonly string[] RepeatConnectors = ["接下来", "然后", "现在"];
    private static readonly string[] RepeatCourtesy = ["麻烦你", "麻烦", "请你", "请", "你来", "能不能", "能否", "帮我", "给我", "替我"];
    private static readonly string[] RepeatMarkers = ["继续", "接着", "再", "多"];
    private static readonly string[] RepeatVerbs = ["滑动", "滚动", "翻页", "滑", "滚", "翻"];
    private static readonly string[] ShortExtents = ["一点点", "一点", "一下"];
    private static readonly string[] PageExtents = ["一页", "一屏"];

    /// <summary>Parses a directional scroll command (e.g. "往下滑一点", "向上滚动一页").</summary>
    public static ScrollRequest? Parse(string? goal)
    {
        if (string.IsNullOrWhiteSpace(goal) || goal.Length > 80)
        {
            return null;
        }

        var (isExplicit, rest) = AppTargetExtensions.ParseLaunchText(goal);
        if (isExplicit)
        {
            return null;
        }

        string raw = StripWhitespaceAndEdgePunct(rest);
        bool isShort = raw.Contains("一点", StringComparison.Ordinal) || raw.Contains("稍微", StringComparison.Ordinal);

        ReadOnlySpan<char> s = raw.AsSpan();
        int guard = 0;
        while (guard++ < 8)
        {
            string? prefix = MatchPrefix(s, LeadingPrefixes);
            if (prefix is null)
            {
                break;
            }
            s = s[prefix.Length..];
        }

        string? prep = MatchPrefix(s, Prepositions);
        if (prep is not null)
        {
            s = s[prep.Length..];
        }

        if (s.IsEmpty)
        {
            return null;
        }

        ScrollDirection? direction = s[0] switch
        {
            '下' => ScrollDirection.Down,
            '上' => ScrollDirection.Up,
            '左' => ScrollDirection.Left,
            '右' => ScrollDirection.Right,
            _ => null,
        };
        if (!direction.HasValue)
        {
            return null;
        }
        s = s[1..];

        string? verb = MatchPrefix(s, ScrollVerbs);
        if (verb is null)
        {
            return null;
        }
        s = s[verb.Length..];

        string? extent = MatchPrefix(s, Extents);
        if (extent is not null)
        {
            s = s[extent.Length..];
        }

        if (s.SequenceEqual("吧"))
        {
            s = ReadOnlySpan<char>.Empty;
        }

        return s.IsEmpty ? new ScrollRequest(direction.Value, isShort) : null;
    }

    /// <summary>
    /// Resolves directionless repeat-scroll utterances (e.g. "再滚一点", "继续滑", "scroll more")
    /// against a recent <see cref="ScrollRequest"/>.
    /// </summary>
    public static ScrollRequest? ParseRepeat(string? goal, ScrollRequest last)
    {
        ArgumentNullException.ThrowIfNull(last);
        if (string.IsNullOrWhiteSpace(goal) || goal.Length > 80)
        {
            return null;
        }
        if (AppTargetExtensions.HasAmbiguousRoutingMarker(goal))
        {
            return null;
        }
        if (AppTargetExtensions.ParseLaunchText(goal).Explicit)
        {
            return null;
        }
        if (Parse(goal) is not null)
        {
            return null;
        }

        string trimmed = TrimEdgesAndPunctuation(goal);
        if (trimmed.Length == 0)
        {
            return null;
        }

        foreach (char c in trimmed)
        {
            if ("\n\r\"'“”‘’「」『』《》上左右顶底".Contains(c))
            {
                return null;
            }
        }

        // Unambiguous English repeat-scroll phrases.
        string english = string.Join(' ', trimmed.ToLowerInvariant().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        if (english.StartsWith("please ", StringComparison.Ordinal))
        {
            english = TrimEdgesAndPunctuation(english["please ".Length..]);
        }

        switch (english)
        {
            case "scroll more":
            case "scroll some more":
            case "scroll further":
            case "scroll again":
            case "keep scrolling":
            case "continue scrolling":
                return new ScrollRequest(last.Direction, last.Short);
            case "scroll a bit more":
            case "scroll a little more":
            case "scroll a little bit more":
                return new ScrollRequest(last.Direction, true);
            case "scroll one more page":
            case "scroll another page":
            case "one more page":
                return new ScrollRequest(last.Direction, false);
        }

        // Unambiguous Chinese repeat-scroll grammar.
        string compact = RemoveWhitespace(trimmed);
        ReadOnlySpan<char> s = compact.AsSpan();
        for (int i = 0; i < 4; i++)
        {
            bool advanced = false;
            string? f = MatchPrefix(s, RepeatFillers);
            if (f is not null)
            {
                s = s[f.Length..].TrimStart('，', ',');
                advanced = true;
            }
            string? conn = MatchPrefix(s, RepeatConnectors);
            if (conn is not null)
            {
                s = s[conn.Length..].TrimStart('，', ',');
                advanced = true;
            }
            string? p = MatchPrefix(s, RepeatCourtesy);
            if (p is not null)
            {
                s = s[p.Length..].TrimStart('，', ',');
                advanced = true;
            }
            if (!advanced)
            {
                break;
            }
        }

        if (s.IsEmpty)
        {
            return null;
        }
        foreach (char c in s)
        {
            if (char.IsPunctuation(c))
            {
                return null;
            }
        }

        if (s.StartsWith("再来", StringComparison.Ordinal))
        {
            ReadOnlySpan<char> rest = s[2..];
            string? pageExtent = MatchPrefix(rest, PageExtents);
            if (pageExtent is null)
            {
                return null;
            }
            rest = rest[pageExtent.Length..];
            if (rest.SequenceEqual("吧"))
            {
                rest = ReadOnlySpan<char>.Empty;
            }
            return rest.IsEmpty ? new ScrollRequest(last.Direction, false) : null;
        }

        bool sawRepeat = false;
        bool sawSlight = false;
        for (int i = 0; i < 5; i++)
        {
            string? rep = MatchPrefix(s, RepeatMarkers);
            if (rep is not null)
            {
                sawRepeat = true;
                s = s[rep.Length..];
            }
            else if (s.StartsWith("稍微", StringComparison.Ordinal))
            {
                sawSlight = true;
                s = s[2..];
            }
            else if (s.StartsWith("帮我", StringComparison.Ordinal) || s.StartsWith("给我", StringComparison.Ordinal))
            {
                s = s[2..];
            }
            else if (s.StartsWith("请", StringComparison.Ordinal))
            {
                s = s[1..];
            }
            else
            {
                break;
            }
        }

        if (!sawRepeat)
        {
            return null;
        }

        string? verb = MatchPrefix(s, RepeatVerbs);
        if (verb is null)
        {
            return null;
        }
        s = s[verb.Length..];

        bool? shortOverride = verb == "翻页" ? false : (sawSlight ? true : null);
        string? shortMatch = MatchPrefix(s, ShortExtents);
        if (shortMatch is not null)
        {
            s = s[shortMatch.Length..];
            shortOverride = true;
        }
        else
        {
            string? pageMatch = MatchPrefix(s, PageExtents);
            if (pageMatch is not null)
            {
                s = s[pageMatch.Length..];
                shortOverride = false;
            }
        }

        if (s.SequenceEqual("吧"))
        {
            s = ReadOnlySpan<char>.Empty;
        }

        return s.IsEmpty ? new ScrollRequest(last.Direction, shortOverride ?? last.Short) : null;
    }

    /// <summary>Builds a normalized scroll <see cref="CoreAction"/> scaled to <paramref name="bounds"/>.</summary>
    public CoreAction ToAction(ScreenRect bounds)
    {
        bool vertical = Direction is ScrollDirection.Down or ScrollDirection.Up;
        double extent = vertical ? bounds.Height : bounds.Width;
        int magnitude = (int)Math.Clamp(extent * (Short ? 0.2 : 0.62), 30.0, 720.0);
        int delta = (Direction is ScrollDirection.Down or ScrollDirection.Right) ? -magnitude : magnitude;
        return new CoreAction
        {
            Kind = ActionKind.Scroll,
            X = 540,
            Y = 550,
            Dx = vertical ? 0 : delta,
            Dy = vertical ? delta : 0,
        };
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

    private static string StripWhitespaceAndEdgePunct(string value) =>
        RemoveWhitespace(TrimEdgesAndPunctuation(value));

    private static string RemoveWhitespace(string value)
    {
        var sb = new System.Text.StringBuilder(value.Length);
        foreach (char c in value)
        {
            if (!char.IsWhiteSpace(c))
            {
                sb.Append(c);
            }
        }
        return sb.ToString();
    }

    private static string TrimEdgesAndPunctuation(string value)
    {
        int start = 0;
        int end = value.Length - 1;
        while (start <= end && (char.IsWhiteSpace(value[start]) || char.IsPunctuation(value[start])))
        {
            start++;
        }
        while (end >= start && (char.IsWhiteSpace(value[end]) || char.IsPunctuation(value[end])))
        {
            end--;
        }
        return start <= end ? value[start..(end + 1)] : string.Empty;
    }
}

/// <summary>
/// Ephemeral 15-second memory of the most recent executed <see cref="ScrollRequest"/>.
/// </summary>
public sealed class RecentScrollMemory
{
    /// <summary>Time-to-live for directionless repeat-scroll follow-ups (15 seconds).</summary>
    public static readonly TimeSpan Ttl = TimeSpan.FromSeconds(15);

    private readonly INanoClock _clock;
    private ScrollRequest? _last;
    private DateTimeOffset? _recordedAt;

    /// <summary>Initializes memory using <paramref name="clock"/>.</summary>
    public RecentScrollMemory(INanoClock? clock = null)
    {
        _clock = clock ?? SystemNanoClock.Shared;
    }

    /// <summary>Stores the last executed scroll request.</summary>
    public void Remember(ScrollRequest request, DateTimeOffset? now = null)
    {
        ArgumentNullException.ThrowIfNull(request);
        _last = request;
        _recordedAt = now ?? _clock.UtcNow;
    }

    /// <summary>Clears cached scroll state.</summary>
    public void Clear()
    {
        _last = null;
        _recordedAt = null;
    }

    /// <summary>Returns the cached request if still within TTL.</summary>
    public ScrollRequest? Active(DateTimeOffset? now = null)
    {
        if (_last is null || !_recordedAt.HasValue)
        {
            return null;
        }
        TimeSpan elapsed = (now ?? _clock.UtcNow) - _recordedAt.Value;
        return elapsed >= TimeSpan.Zero && elapsed <= Ttl ? _last : null;
    }

    /// <summary>Resolves a directionless repeat-scroll command against the active cached request.</summary>
    public ScrollRequest? Resolve(string? goal, DateTimeOffset? now = null)
    {
        ScrollRequest? active = Active(now);
        return active is null ? null : ScrollRequest.ParseRepeat(goal, active);
    }
}

/// <summary>Standalone media transport intent.</summary>
public enum MediaTransportIntent
{
    /// <summary>Pause current playback.</summary>
    Pause,
    /// <summary>Resume or start playback.</summary>
    Resume,
}

/// <summary>
/// Regex-free parser and accessibility verifier for standalone media transport commands
/// mirroring <c>MediaIntent</c> in <c>Sources/DirectCommands.swift</c>.
/// </summary>
public static class MediaIntent
{
    private static readonly string[] MediaNouns = ["音乐", "视频", "歌曲", "播放", "音频", "歌", "它"];
    private static readonly string[] MediaTails = ["音乐", "视频", "歌曲", "音频"];
    private static readonly string[] PlayVerbs = ["继续播放", "开始播放", "恢复播放", "播放"];

    /// <summary>Returns the opposite toggle intent.</summary>
    public static MediaTransportIntent Opposite(this MediaTransportIntent intent) =>
        intent == MediaTransportIntent.Pause ? MediaTransportIntent.Resume : MediaTransportIntent.Pause;

    /// <summary>Localized verb string.</summary>
    public static string Verb(this MediaTransportIntent intent) =>
        intent == MediaTransportIntent.Pause ? "暂停" : "播放";

    /// <summary>Parses a standalone pause/resume media utterance.</summary>
    public static MediaTransportIntent? Parse(string? goal)
    {
        if (string.IsNullOrWhiteSpace(goal) || goal.Length > 64)
        {
            return null;
        }

        var (isExplicit, restStr) = AppTargetExtensions.ParseLaunchText(goal);
        if (isExplicit)
        {
            return null;
        }

        string s = string.Concat(restStr.Where(static c => !char.IsWhiteSpace(c))).TrimEnd('。', '！', '!');
        if (string.Equals(s, "pause", StringComparison.OrdinalIgnoreCase))
        {
            return MediaTransportIntent.Pause;
        }

        ReadOnlySpan<char> rest = s.AsSpan();
        if (rest.StartsWith("把", StringComparison.Ordinal))
        {
            ReadOnlySpan<char> trimmedBa = rest[1..];
            if (trimmedBa.StartsWith("正在播放的", StringComparison.Ordinal))
            {
                trimmedBa = trimmedBa[5..];
            }
            else if (trimmedBa.StartsWith("当前", StringComparison.Ordinal))
            {
                trimmedBa = trimmedBa[2..];
            }
            bool matchedNoun = false;
            foreach (string noun in MediaNouns)
            {
                if (trimmedBa.StartsWith(noun, StringComparison.Ordinal))
                {
                    rest = trimmedBa[noun.Length..];
                    matchedNoun = true;
                    break;
                }
            }
            if (!matchedNoun)
            {
                rest = s.AsSpan();
            }
        }

        if (rest.StartsWith("暂停", StringComparison.Ordinal))
        {
            rest = rest[2..];
            if (rest.StartsWith("一下", StringComparison.Ordinal))
            {
                rest = rest[2..];
            }
            foreach (string tail in MediaTails)
            {
                if (rest.StartsWith(tail, StringComparison.Ordinal))
                {
                    rest = rest[tail.Length..];
                    break;
                }
            }
            if (rest.SequenceEqual("吧") || rest.SequenceEqual("就行了"))
            {
                rest = ReadOnlySpan<char>.Empty;
            }
            if (rest.IsEmpty)
            {
                return MediaTransportIntent.Pause;
            }
        }

        string lower = s.ToLowerInvariant();
        if (lower is "播放" or "播放吧" or "播放一下" or "播放一下吧" or "开始播放" or "开始播放吧"
            or "继续播放" or "继续播放吧" or "恢复播放" or "恢复播放吧" or "继续播放音乐"
            or "继续播放视频" or "恢复播放音乐" or "play" or "resume")
        {
            return MediaTransportIntent.Resume;
        }

        foreach (string verb in PlayVerbs)
        {
            if (rest.StartsWith(verb, StringComparison.Ordinal))
            {
                rest = rest[verb.Length..];
                if (rest.StartsWith("一下", StringComparison.Ordinal))
                {
                    rest = rest[2..];
                }
                foreach (string tail in MediaTails)
                {
                    if (rest.StartsWith(tail, StringComparison.Ordinal))
                    {
                        rest = rest[tail.Length..];
                        break;
                    }
                }
                if (rest.SequenceEqual("吧") || rest.SequenceEqual("就行了") || rest.SequenceEqual("就可以了"))
                {
                    rest = ReadOnlySpan<char>.Empty;
                }
                if (rest.IsEmpty)
                {
                    return MediaTransportIntent.Resume;
                }
                break;
            }
        }

        return null;
    }

    /// <summary>Maps a button label to its transport action.</summary>
    public static MediaTransportIntent? ParseControlLabel(string? label) =>
        TextRedaction.Trimmed(label).ToLowerInvariant() switch
        {
            "暂停" or "暫停" or "暂停播放" or "pause" => MediaTransportIntent.Pause,
            "播放" or "继续播放" or "恢復播放" or "恢复播放" or "play" or "resume" => MediaTransportIntent.Resume,
            _ => null,
        };

    /// <summary>Returns -1 for previous, +1 for next, 0 otherwise.</summary>
    public static int NeighborDirection(string? label) =>
        TextRedaction.Trimmed(label).ToLowerInvariant() switch
        {
            "上一首" or "上一曲" or "上一个" or "上一个视频" or "上一集" or "后退" or "previous" or "previous track" or "skip back" => -1,
            "下一首" or "下一曲" or "下一个" or "下一个视频" or "下一集" or "前进" or "next" or "next track" or "skip forward" => 1,
            _ => 0,
        };

    /// <summary>Finds a unique player toggle control flanked by previous and next buttons.</summary>
    public static AccessibilityItem? FindControl(IReadOnlyList<AccessibilityItem> items)
    {
        ArgumentNullException.ThrowIfNull(items);
        var buttons = items.Where(static item =>
            item.Role is ControlRole.Button or ControlRole.MenuButton
            && !item.WindowControl
            && !item.Frame.IsEmpty
            && item.Frame.Height <= 92
            && item.Frame.Width <= 164).ToList();

        AccessibilityItem? unique = null;
        foreach (AccessibilityItem candidate in buttons)
        {
            if (!candidate.CanPress || ParseControlLabel(candidate.Label) is null)
            {
                continue;
            }

            ScreenRect rect = candidate.Frame;
            bool HasNeighbor(int sign) => buttons.Any(peer =>
            {
                double dx = (peer.Frame.MidX - rect.MidX) * sign;
                return NeighborDirection(peer.Label) == sign
                    && dx > 0
                    && dx <= Math.Max(130, rect.Width * 3)
                    && Math.Abs(peer.Frame.MidY - rect.MidY) <= Math.Max(10, rect.Height * 0.45);
            });

            if (HasNeighbor(-1) && HasNeighbor(1))
            {
                if (unique is not null)
                {
                    return null;
                }
                unique = candidate;
            }
        }
        return unique;
    }

    /// <summary>Confirms that the clicked transport button flipped to its opposite state.</summary>
    public static bool Confirmed(MediaTransportIntent intent, AccessibilityItem original, AccessibilityItem? current) =>
        current is not null
        && ParseControlLabel(original.Label) == intent
        && ParseControlLabel(current.Label) == intent.Opposite()
        && original.Frame.CloseTo(current.Frame, 6.0);
}

/// <summary>
/// Helpers for recognizing playback result commands mirroring <c>PlaybackIntent</c>.
/// </summary>
public static class PlaybackIntent
{
    private static readonly string[] ExcludedPlaybackLabels =
    [
        "播放全部", "全部播放", "播放列表", "播放队列", "play all", "playlist",
        "播放设置", "播放速度", "播放模式", "播放记录", "下一首", "上一首",
    ];

    /// <summary>True when <paramref name="goal"/> refers to playing a selected/anaphoric result ("播放这个").</summary>
    public static bool RefersToResult(string? goal)
    {
        var (isExplicit, restStr) = AppTargetExtensions.ParseLaunchText(goal);
        string effective = isExplicit && (goal?.Contains("打开", StringComparison.Ordinal) == true) ? "打开" + restStr : restStr;
        ReadOnlySpan<char> rest = effective.AsSpan();
        foreach (string p in new[] { "请", "帮我", "给我" })
        {
            if (rest.StartsWith(p, StringComparison.Ordinal))
            {
                rest = rest[p.Length..];
                break;
            }
        }

        bool matchedVerb = false;
        foreach (string v in new[] { "播放", "点开", "点击", "打开", "放" })
        {
            if (rest.StartsWith(v, StringComparison.Ordinal))
            {
                rest = rest[v.Length..];
                matchedVerb = true;
                break;
            }
        }
        if (!matchedVerb)
        {
            return false;
        }

        if (rest.StartsWith("一下", StringComparison.Ordinal))
        {
            rest = rest[2..];
        }

        bool matchedObj = false;
        foreach (string obj in new[] { "这首歌", "这一首", "这一部", "这首", "这个", "它", "他", "她" })
        {
            if (rest.StartsWith(obj, StringComparison.Ordinal))
            {
                rest = rest[obj.Length..];
                matchedObj = true;
                break;
            }
        }
        if (!matchedObj)
        {
            return false;
        }

        return rest.IsEmpty || rest.SequenceEqual("吧") || rest.SequenceEqual("就行了") || rest.SequenceEqual("就可以了");
    }

    /// <summary>True when <paramref name="goal"/> asks to play the first search result.</summary>
    public static bool IsFirst(string? goal)
    {
        var (isExplicit, restStr) = AppTargetExtensions.ParseLaunchText(goal);
        if (isExplicit)
        {
            return false;
        }

        ReadOnlySpan<char> rest = restStr.AsSpan();
        if (rest.StartsWith("并且", StringComparison.Ordinal)) rest = rest[2..];
        else if (rest.StartsWith("并", StringComparison.Ordinal)) rest = rest[1..];
        if (rest.StartsWith("帮我", StringComparison.Ordinal)) rest = rest[2..];
        if (!rest.StartsWith("播放", StringComparison.Ordinal)) return false;
        rest = rest[2..];
        if (rest.StartsWith("一下", StringComparison.Ordinal)) rest = rest[2..];
        if (!rest.StartsWith("第一", StringComparison.Ordinal) && !rest.StartsWith("第1", StringComparison.Ordinal)) return false;
        rest = rest[2..];
        if (!rest.IsEmpty && "个条首集项".Contains(rest[0])) rest = rest[1..];
        foreach (string noun in new[] { "搜索结果", "结果", "歌曲", "视频", "音乐", "歌" })
        {
            if (rest.StartsWith(noun, StringComparison.Ordinal))
            {
                rest = rest[noun.Length..];
                break;
            }
        }
        return rest.IsEmpty || rest.SequenceEqual("吧");
    }

    /// <summary>True when a control label denotes a Pause action.</summary>
    public static bool IsPauseLabel(string? label)
    {
        string lower = TextRedaction.Trimmed(label).ToLowerInvariant();
        if (lower.StartsWith("暂停", StringComparison.Ordinal) || lower.StartsWith("暫停", StringComparison.Ordinal))
        {
            return true;
        }
        if (!lower.StartsWith("pause", StringComparison.Ordinal))
        {
            return false;
        }
        if (lower.Length == 5)
        {
            return true;
        }
        char next = lower[5];
        return !(char.IsLetterOrDigit(next) || next == '_');
    }

    /// <summary>True when <paramref name="item"/> is an eligible single-item Play/Pause control.</summary>
    public static bool IsControl(AccessibilityItem item)
    {
        ArgumentNullException.ThrowIfNull(item);
        if (!item.CanPress
            || item.Role is not (ControlRole.Button or ControlRole.Link or ControlRole.MenuButton)
            || item.Frame.Height >= 92)
        {
            return false;
        }

        string label = TextRedaction.Trimmed(item.Label).ToLowerInvariant();
        if (ExcludedPlaybackLabels.Any(e => label.Contains(e, StringComparison.Ordinal)))
        {
            return false;
        }
        if (IsPauseLabel(label))
        {
            return true;
        }

        ReadOnlySpan<char> rest;
        if (label.StartsWith("播放", StringComparison.Ordinal)) rest = label.AsSpan(2);
        else if (label.StartsWith("play", StringComparison.Ordinal)) rest = label.AsSpan(4);
        else return false;

        if (rest.IsEmpty)
        {
            return true;
        }
        char next = rest[0];
        return char.IsWhiteSpace(next) || "「《“·:：".Contains(next);
    }

    /// <summary>Finds the first playback control inside an unambiguous single column of controls.</summary>
    public static AccessibilityItem? FindFirst(IReadOnlyList<AccessibilityItem> items, string? query = null)
    {
        var candidates = items.Where(IsControl).OrderBy(static i => i.Frame.MidY).ToList();
        if (candidates.Count < 2)
        {
            return null;
        }

        AccessibilityItem head = candidates[0];
        for (int i = 1; i < candidates.Count; i++)
        {
            AccessibilityItem a = candidates[i - 1];
            AccessibilityItem b = candidates[i];
            if (Math.Abs(b.Frame.MidX - head.Frame.MidX) > 12.0
                || Math.Abs(b.Frame.Height - head.Frame.Height) > 6.0
                || b.Frame.MidY - a.Frame.MidY <= Math.Min(a.Frame.Height, b.Frame.Height) * 0.7)
            {
                return null;
            }
        }

        if (query is not null && !SearchEvidence.IncludesTerms(head.Label, query))
        {
            return null;
        }
        return head;
    }

    /// <summary>Confirms playback transitioned to a Pause state after clicking.</summary>
    public static bool Confirmed(
        IReadOnlyList<AccessibilityItem> before,
        IReadOnlyList<AccessibilityItem> after,
        ScreenPoint? point)
    {
        foreach (AccessibilityItem item in after)
        {
            if (!IsControl(item) || !IsPauseLabel(item.Label))
            {
                continue;
            }
            bool here = point.HasValue && item.Frame.InsetBy(-5, -5).Contains(point.Value);
            bool newlyAppeared = !before.Any(b => IsPauseLabel(b.Label) && b.Frame.CloseTo(item.Frame, 5.0));
            if (here || newlyAppeared)
            {
                return true;
            }
        }
        return false;
    }
}
