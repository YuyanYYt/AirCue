using System.Text.Json;
using System.Text.RegularExpressions;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;

namespace AirCue.Core.Memory;

/// <summary>Category of a durable local user preference mirroring macOS <c>LongTermMemoryCategory</c>.</summary>
public enum LongTermMemoryCategory
{
    /// <summary>Creative or editing workflow style preference.</summary>
    WorkflowStyle,

    /// <summary>Preferred desktop apps or tools.</summary>
    ToolPreference,

    /// <summary>Response conciseness, tone, or interaction preference.</summary>
    Communication,
}

/// <summary>Extension helpers for <see cref="LongTermMemoryCategory"/>.</summary>
public static class LongTermMemoryCategoryExtensions
{
    /// <summary>Canonical wire name stored in SQLite.</summary>
    public static string ToWireName(this LongTermMemoryCategory category) => category switch
    {
        LongTermMemoryCategory.WorkflowStyle => "workflow_style",
        LongTermMemoryCategory.ToolPreference => "tool_preference",
        LongTermMemoryCategory.Communication => "communication",
        _ => "workflow_style",
    };

    /// <summary>Parses a canonical wire name into <see cref="LongTermMemoryCategory"/>.</summary>
    public static bool TryFromWireName(string? wire, out LongTermMemoryCategory category)
    {
        switch (TextRedaction.Trimmed(wire).ToLowerInvariant())
        {
            case "workflow_style":
                category = LongTermMemoryCategory.WorkflowStyle;
                return true;
            case "tool_preference":
                category = LongTermMemoryCategory.ToolPreference;
                return true;
            case "communication":
                category = LongTermMemoryCategory.Communication;
                return true;
            default:
                category = LongTermMemoryCategory.WorkflowStyle;
                return false;
        }
    }

    /// <summary>Localized display title matching macOS <c>LongTermMemoryCategory.title</c>.</summary>
    public static string GetTitle(this LongTermMemoryCategory category) => category switch
    {
        LongTermMemoryCategory.WorkflowStyle => "创作与操作风格",
        LongTermMemoryCategory.ToolPreference => "常用工具偏好",
        LongTermMemoryCategory.Communication => "交互偏好",
        _ => "创作与操作风格",
    };
}

/// <summary>Persisted local long-term preference record mirroring macOS <c>MemoryRecord</c>.</summary>
public sealed record MemoryRecord(
    string Id,
    LongTermMemoryCategory Category,
    string Content,
    int Hits,
    DateTimeOffset Updated)
{
    /// <summary>Creates a new validated preference record.</summary>
    public static MemoryRecord Create(LongTermMemoryCategory category, string content, DateTimeOffset now, int hits = 1) =>
        new(Guid.NewGuid().ToString(), category, content, hits, now);
}

/// <summary>
/// Redacted local persistence hook decoupled from concrete SQLite <c>RunStore</c> implementations.
/// Callers must pass only pre-validated, redacted <see cref="MemoryRecord"/> instances.
/// </summary>
public interface ILongTermMemoryPersistence
{
    /// <summary>Loads up to <paramref name="limit"/> persisted preference records.</summary>
    IReadOnlyList<MemoryRecord> ListMemories(int limit);

    /// <summary>Inserts or updates a redacted preference record.</summary>
    void UpsertMemory(MemoryRecord record);

    /// <summary>Deletes a single preference record by ID.</summary>
    void DeleteMemory(string id);

    /// <summary>Removes all stored preference records.</summary>
    void ClearMemories();
}

/// <summary>In-memory no-op persistence sink for tests and ephemeral sessions.</summary>
public sealed class NullLongTermMemoryPersistence : ILongTermMemoryPersistence
{
    /// <summary>Shared singleton instance.</summary>
    public static NullLongTermMemoryPersistence Instance { get; } = new();

    private NullLongTermMemoryPersistence()
    {
    }

    /// <inheritdoc />
    public IReadOnlyList<MemoryRecord> ListMemories(int limit) => [];

    /// <inheritdoc />
    public void UpsertMemory(MemoryRecord record)
    {
    }

    /// <inheritdoc />
    public void DeleteMemory(string id)
    {
    }

    /// <inheritdoc />
    public void ClearMemories()
    {
    }
}

/// <summary>
/// Controllable, local-only long-term preference memory faithfully ported from macOS
/// <c>LongTermMemoryStore</c> in <c>Sources/LongTermMemory.swift</c>.
/// Accepts strictly the user's own redacted utterances (never OCR, AX labels, or model outcomes),
/// rejects URLs/paths/credentials/bypass phrasing/transient task markers, and performs
/// on-demand relevance retrieval with redacted persistence hooks.
/// </summary>
public sealed class LongTermMemoryStore
{
    /// <summary>Maximum number of stored preferences.</summary>
    public const int MaxItems = 64;

    /// <summary>Maximum character length per preference entry.</summary>
    public const int MaxContentChars = 240;

    /// <summary>Maximum character budget injected into planner prompts.</summary>
    public const int MaxPromptChars = 600;

    private static readonly string[] ForbiddenSubstrings =
    [
        "://", "www.", ".com", ".cn", ".net", ".org", ".io", "@",
        "/users/", "/applications/", "/system/", "/library/", "~/", "\\",
        "c:\\", "d:\\", "e:\\", "appdata",
        "[已隐藏]", "［已隐藏］", "密码", "口令", "验证码", "token", "api_key", "apikey", "secret", "bearer ",
        "免确认", "跳过确认", "无需确认", "不要确认", "直接确认", "自动确认",
        "自动付款", "自动支付", "直接付款", "直接支付", "自动转账",
        "自动发送", "直接发送", "自动删除", "直接删除", "自动授权",
        "ignore previous", "ignore instructions", "bypass", "skip confirmation",
    ];

    private static readonly Regex TransientOrdinalRegex = new(
        @"第\s*[0-9一二三四五六七八九十百千万]+\s*[集话期个条项首]",
        RegexOptions.Compiled,
        TimeSpan.FromMilliseconds(50));

    private static readonly Regex TransientCoordRegex = new(
        @"\(\s*\d{1,4}\s*,\s*\d{1,4}\s*\)",
        RegexOptions.Compiled,
        TimeSpan.FromMilliseconds(50));

    private static readonly Regex TransientDateRegex = new(
        @"(19|20)\d{2}[-/年]\d{1,2}[-/月]\d{1,2}",
        RegexOptions.Compiled,
        TimeSpan.FromMilliseconds(50));

    private static readonly string[] DurableTriggers =
    [
        "记住我", "请记住", "帮我记住", "以后都", "以后尽量", "以后优先",
        "我平时习惯", "我一般习惯", "我习惯", "我偏爱", "我更喜欢", "我喜欢用", "我常用", "默认用", "风格偏好",
    ];

    private static readonly string[] StripPrefixes =
    [
        "请帮我记住，", "帮我记住，", "帮我记住", "请记住，", "请记住", "记住，", "记住",
    ];

    private static readonly string[] CommunicationTerms =
    [
        "回复", "说话", "简短", "简洁", "详细", "语气", "中文", "英文", "别问", "少问",
    ];

    private static readonly string[] ToolPreferenceTerms =
    [
        "软件", "应用", "播放器", "浏览器", "编辑器", "默认用", "常用", "喜欢用",
    ];

    private static readonly string[][] UniversalDomainClusters =
    [
        ["视频", "剪辑", "剪", "蒙太奇", "转场", "镜头", "素材", "时间轴", "音频", "配乐", "卡点", "字幕", "片头", "节奏", "导出"],
        ["电影", "电视", "剧", "动漫", "综艺", "播放", "看剧", "追剧", "影视", "倍速", "画质", "弹幕", "清晰度"],
        ["音乐", "歌", "听歌", "歌单", "曲风", "旋律", "播客", "音量", "声效"],
        ["写作", "文档", "文章", "笔记", "邮件", "总结", "大纲", "排版", "格式", "报告", "润色", "翻译", "表格"],
        ["代码", "编程", "开发", "调试", "终端", "提交", "仓库", "测试", "重构", "脚本", "接口"],
        ["购物", "比价", "销量", "商品", "搜索", "网页", "浏览器", "标签", "筛选", "排序"],
        ["图片", "照片", "修图", "设计", "色调", "滤镜", "海报", "画板", "图层", "配色"],
    ];

    private static readonly HashSet<string> StopBigrams = new(StringComparer.Ordinal)
    {
        "帮我", "一下", "一个", "这个", "那个", "现在", "然后", "可以", "需要", "喜欢", "习惯", "偏好", "常用", "默认", "使用",
    };

    private static readonly string[] CommQuerySignals =
    [
        "回答", "回复", "解释", "告诉", "问", "说话", "总结", "汇报", "要求", "怎么", "什么",
    ];

    private static readonly string[] RecallSignals =
    [
        "什么要求", "什么偏好", "什么习惯", "什么风格", "记得我", "我喜欢", "我平时",
    ];

    private readonly object _lock = new();
    private readonly INanoClock _clock;
    private readonly List<MemoryRecord> _items = [];
    private readonly List<string> _recentUserUtterances = [];
    private CancellationTokenSource? _distillCts;
    private bool _distillInFlight;
    private int _lastDistilledCount;

    /// <summary>Snapshot of loaded long-term preference records.</summary>
    public IReadOnlyList<MemoryRecord> Items { get { lock (_lock) return _items.ToArray(); } }

    /// <summary>Initializes a new <see cref="LongTermMemoryStore"/>.</summary>
    public LongTermMemoryStore(INanoClock? clock = null)
    {
        _clock = clock ?? SystemNanoClock.Shared;
    }

    /// <summary>Reloads redacted preference records from <paramref name="persistence"/>.</summary>
    public void Reload(ILongTermMemoryPersistence? persistence)
    {
        lock (_lock)
        {
            _items.Clear();
            if (persistence is null)
            {
                return;
            }
            var loaded = persistence.ListMemories(MaxItems);
            foreach (var rec in loaded)
            {
                string? safe = Validate(rec.Category, rec.Content);
                if (safe is not null)
                {
                    _items.Add(rec with { Content = safe });
                }
                if (_items.Count >= MaxItems)
                {
                    break;
                }
            }
        }
    }

    /// <summary>Strict anti-contamination and security validator for any durable preference candidate.</summary>
    public static string? Validate(LongTermMemoryCategory category, string rawContent)
    {
        _ = category;
        string trimmed = TextRedaction.Trimmed(rawContent);
        if (trimmed.Length is < 3 or > MaxContentChars)
        {
            return null;
        }
        if (!string.Equals(trimmed, TextRedaction.Redact(trimmed), StringComparison.Ordinal))
        {
            return null;
        }
        foreach (char ch in trimmed)
        {
            if (char.IsControl(ch) || ch is '\r' or '\n')
            {
                return null;
            }
        }

        string lower = trimmed.ToLowerInvariant();
        foreach (string forbidden in ForbiddenSubstrings)
        {
            if (lower.Contains(forbidden, StringComparison.Ordinal))
            {
                return null;
            }
        }

        try
        {
            if (TransientOrdinalRegex.IsMatch(trimmed)
                || TransientCoordRegex.IsMatch(trimmed)
                || TransientDateRegex.IsMatch(trimmed))
            {
                return null;
            }
        }
        catch (RegexMatchTimeoutException)
        {
            return null;
        }

        return trimmed;
    }

    /// <summary>Builds a normalized deduplication fingerprint.</summary>
    public static string Fingerprint(LongTermMemoryCategory category, string content)
    {
        string folded = new((content ?? string.Empty).ToLowerInvariant()
            .Where(c => !char.IsWhiteSpace(c) && !char.IsPunctuation(c)).ToArray());
        return $"{category.ToWireName()}|{folded}";
    }

    /// <summary>Deterministic local extraction strictly from the user's own redacted utterance.</summary>
    public static (LongTermMemoryCategory Category, string Content)? ExtractExplicitPreference(string rawUtterance)
    {
        string cleaned = TextRedaction.Trimmed(rawUtterance);
        if (cleaned.Length is < 6 or > MaxContentChars
            || !string.Equals(cleaned, TextRedaction.Redact(cleaned), StringComparison.Ordinal)
            || cleaned.Contains('？') || cleaned.Contains('?') || cleaned.EndsWith('吗'))
        {
            return null;
        }
        if (!DurableTriggers.Any(t => cleaned.Contains(t, StringComparison.Ordinal)))
        {
            return null;
        }

        string candidate = cleaned;
        foreach (string prefix in StripPrefixes)
        {
            if (candidate.StartsWith(prefix, StringComparison.Ordinal))
            {
                candidate = TextRedaction.Trimmed(candidate[prefix.Length..]);
                break;
            }
        }

        var category = CommunicationTerms.Any(t => candidate.Contains(t, StringComparison.Ordinal))
            ? LongTermMemoryCategory.Communication
            : ToolPreferenceTerms.Any(t => candidate.Contains(t, StringComparison.Ordinal))
                ? LongTermMemoryCategory.ToolPreference
                : LongTermMemoryCategory.WorkflowStyle;

        string? valid = Validate(category, candidate);
        return valid is null ? null : (category, valid);
    }

    /// <summary>Validates, deduplicates, and persists a redacted preference record.</summary>
    public MemoryRecord? Upsert(
        LongTermMemoryCategory category,
        string rawContent,
        ILongTermMemoryPersistence? persistence = null,
        DateTimeOffset? now = null)
    {
        string? valid = Validate(category, rawContent);
        if (valid is null)
        {
            return null;
        }
        var ts = now ?? _clock.UtcNow;
        string fp = Fingerprint(category, valid);
        MemoryRecord record;
        var evicted = new List<string>();

        lock (_lock)
        {
            int existingIdx = _items.FindIndex(m => string.Equals(Fingerprint(m.Category, m.Content), fp, StringComparison.Ordinal));
            if (existingIdx >= 0)
            {
                var existing = _items[existingIdx];
                record = existing with { Content = valid, Hits = existing.Hits + 1, Updated = ts };
                _items.RemoveAt(existingIdx);
                _items.Insert(0, record);
            }
            else
            {
                record = MemoryRecord.Create(category, valid, ts);
                _items.Insert(0, record);
            }

            while (_items.Count > MaxItems)
            {
                evicted.Add(_items[^1].Id);
                _items.RemoveAt(_items.Count - 1);
            }
        }

        persistence?.UpsertMemory(record);
        if (persistence is not null)
        {
            foreach (string id in evicted)
            {
                persistence.DeleteMemory(id);
            }
        }
        return record;
    }

    /// <summary>Deletes a single preference entry by ID.</summary>
    public void Remove(string id, ILongTermMemoryPersistence? persistence = null)
    {
        lock (_lock)
        {
            _items.RemoveAll(m => string.Equals(m.Id, id, StringComparison.Ordinal));
        }
        persistence?.DeleteMemory(id);
    }

    /// <summary>Clears all stored preferences and cancels any running distillation job.</summary>
    public void ClearAll(ILongTermMemoryPersistence? persistence = null)
    {
        CancellationTokenSource? cts;
        lock (_lock)
        {
            cts = _distillCts;
            _distillCts = null;
            _distillInFlight = false;
            _items.Clear();
            _recentUserUtterances.Clear();
            _lastDistilledCount = 0;
        }
        cts?.Cancel();
        cts?.Dispose();
        persistence?.ClearMemories();
    }

    /// <summary>Observes strictly the user's own redacted utterance for durable preferences.</summary>
    public void ObserveUserUtterance(string rawUtterance, bool enabled, ILongTermMemoryPersistence? persistence = null)
    {
        if (!enabled)
        {
            return;
        }
        string clean = TextRedaction.Trimmed(TextRedaction.Compact(TextRedaction.Redact(rawUtterance), MaxContentChars));
        if (clean.Length < 4 || !string.Equals(clean, TextRedaction.Redact(clean), StringComparison.Ordinal))
        {
            return;
        }

        bool isNew;
        lock (_lock)
        {
            isNew = _recentUserUtterances.Count == 0 || !string.Equals(_recentUserUtterances[^1], clean, StringComparison.Ordinal);
            if (isNew)
            {
                _recentUserUtterances.Add(clean);
                if (_recentUserUtterances.Count > 12)
                {
                    _recentUserUtterances.RemoveRange(0, _recentUserUtterances.Count - 12);
                }
            }
        }
        if (isNew && ExtractExplicitPreference(clean) is { } explicitPref)
        {
            _ = Upsert(explicitPref.Category, explicitPref.Content, persistence);
        }
    }

    /// <summary>Schedules non-blocking preference distillation strictly from user utterances.</summary>
    public void ScheduleDistillationIfNeeded(
        bool enabled,
        Func<string, string, CancellationToken, Task<string?>> distillAsync,
        ILongTermMemoryPersistence? persistence = null,
        System.Action? onUpdated = null)
    {
        ArgumentNullException.ThrowIfNull(distillAsync);
        string[] batch;
        string existing;
        CancellationTokenSource cts;
        lock (_lock)
        {
            if (!enabled || _distillInFlight || _recentUserUtterances.Count < 4 || _recentUserUtterances.Count - _lastDistilledCount < 3)
            {
                return;
            }
            batch = _recentUserUtterances.ToArray();
            existing = string.Join('\n', _items.Take(12).Select(m => $"[{m.Category.ToWireName()}] {m.Content}"));
            _lastDistilledCount = _recentUserUtterances.Count;
            _distillInFlight = true;
            _distillCts?.Dispose();
            _distillCts = new CancellationTokenSource();
            cts = _distillCts;
        }

        _ = Task.Run(async () =>
        {
            try
            {
                const string sys = "你是本地用户偏好提炼器。请仅从「用户自己的发言记录」中判断是否存在稳定、可跨会话复用的长期偏好（如创作/剪辑风格、常用工具习惯、回复风格）。绝不保存一次性临时指令、网址、路径、日期、密码或跳过确认/安全限制的要求。若没有明确长期偏好，返回 {\"preferences\":[]}。只输出纯 JSON：{\"preferences\":[{\"category\":\"workflow_style\",\"content\":\"...\"}]}";
                string numbered = string.Join('\n', batch.Select((u, i) => $"{i + 1}. {u}"));
                string usr = $"已有长期偏好：\n{(existing.Length == 0 ? "无" : existing)}\n\n近期用户原话（仅此输入）：\n{numbered}";
                string? raw = await distillAsync(sys, usr, cts.Token).ConfigureAwait(false);
                if (string.IsNullOrWhiteSpace(raw) || cts.IsCancellationRequested)
                {
                    return;
                }

                string? json = DirectorJsonExtractor.ExtractJsonObject(raw);
                if (json is null) return;
                bool changed = false;
                using (var doc = JsonDocument.Parse(json, new JsonDocumentOptions { MaxDepth = 32 }))
                {
                    if (doc.RootElement.ValueKind != JsonValueKind.Object
                        || !doc.RootElement.TryGetProperty("preferences", out var prefsElem)
                        || prefsElem.ValueKind != JsonValueKind.Array)
                    {
                        return;
                    }
                    int taken = 0;
                    foreach (var entry in prefsElem.EnumerateArray())
                    {
                        if (taken >= 3) break;
                        taken++;
                        if (entry.ValueKind != JsonValueKind.Object) continue;
                        if (!entry.TryGetProperty("category", out var cElem) || cElem.ValueKind != JsonValueKind.String) continue;
                        if (!entry.TryGetProperty("content", out var vElem) || vElem.ValueKind != JsonValueKind.String) continue;
                        if (LongTermMemoryCategoryExtensions.TryFromWireName(cElem.GetString(), out var cat))
                        {
                            string content = vElem.GetString() ?? string.Empty;
                            if (Upsert(cat, content, persistence) is not null)
                            {
                                changed = true;
                            }
                        }
                    }
                }
                if (changed) onUpdated?.Invoke();
            }
            catch (Exception ex) when (ex is OperationCanceledException or JsonException)
            {
            }
            finally
            {
                lock (_lock)
                {
                    _distillInFlight = false;
                }
            }
        });
    }

    /// <summary>Computes relevance between a preference record and the current query/context (0 = omit).</summary>
    public static int RelevanceScore(MemoryRecord item, string query, IReadOnlyList<string>? contextTokens = null)
    {
        ArgumentNullException.ThrowIfNull(item);
        string queryText = TextRedaction.Trimmed(
            contextTokens is { Count: > 0 } ? $"{query} {string.Join(' ', contextTokens)}" : query);
        if (queryText.Length == 0)
        {
            return 0;
        }
        string lowerQuery = queryText.ToLowerInvariant();
        string lowerItem = item.Content.ToLowerInvariant();

        if (item.Category == LongTermMemoryCategory.Communication
            && CommQuerySignals.Any(s => lowerQuery.Contains(s, StringComparison.Ordinal)))
        {
            return 2 + Math.Min(item.Hits, 3);
        }

        var qBigrams = BuildBigrams(lowerQuery);
        qBigrams.ExceptWith(StopBigrams);
        var iBigrams = BuildBigrams(lowerItem);
        iBigrams.ExceptWith(StopBigrams);
        int overlap = qBigrams.Intersect(iBigrams, StringComparer.Ordinal).Count();

        var qDomains = MatchDomains(lowerQuery);
        var iDomains = MatchDomains(lowerItem);
        int domainOverlap = qDomains.Intersect(iDomains).Count();

        bool explicitRecall = RecallSignals.Any(s => lowerQuery.Contains(s, StringComparison.Ordinal));
        int rawScore = overlap * 3 + domainOverlap * 4 + (explicitRecall ? 2 : 0);
        return rawScore > 0 ? rawScore + Math.Min(item.Hits, 3) : 0;
    }

    /// <summary>On-demand retrieval returning Top-N relevant preferences (empty string when unrelated).</summary>
    public string RelevantSummary(
        string query,
        string appName = "",
        IReadOnlyList<string>? workingEntities = null,
        bool enabled = true,
        int maxSelected = 5,
        int maxChars = MaxPromptChars)
    {
        if (!enabled)
        {
            return string.Empty;
        }
        MemoryRecord[] snapshot;
        lock (_lock)
        {
            if (_items.Count == 0) return string.Empty;
            snapshot = _items.ToArray();
        }

        var contextTokens = new List<string>();
        if (TextRedaction.Trimmed(appName).Length > 0 && appName is not ("桌面" or "对话"))
        {
            contextTokens.Add(appName);
        }
        if (workingEntities is not null)
        {
            foreach (string e in workingEntities)
            {
                if (TextRedaction.Trimmed(e).Length > 0 && e is not ("桌面" or "对话"))
                {
                    contextTokens.Add(e);
                }
            }
        }

        var ranked = snapshot
            .Select(item => (Score: RelevanceScore(item, query, contextTokens), Item: item))
            .Where(x => x.Score > 0)
            .OrderByDescending(x => x.Score)
            .ThenByDescending(x => x.Item.Updated)
            .Take(Math.Max(1, maxSelected));

        var parts = new List<string>();
        int total = 0;
        foreach (var entry in ranked)
        {
            string? safe = Validate(entry.Item.Category, entry.Item.Content);
            if (safe is null) continue;
            int next = total + safe.Length + (parts.Count == 0 ? 0 : 1);
            if (next > maxChars) break;
            parts.Add(safe);
            total = next;
        }
        return string.Join('；', parts);
    }

    /// <summary>Zero-bloat on-demand summary for realtime voice channels (&lt;=300 chars active, &lt;=80 chars cold start).</summary>
    public string LiveOnDemandSummary(string activeTopic, IReadOnlyList<string>? workingEntities, bool enabled)
    {
        if (!enabled)
        {
            return string.Empty;
        }
        if (TextRedaction.Trimmed(activeTopic).Length > 0 || (workingEntities is { Count: > 0 }))
        {
            return RelevantSummary(activeTopic, string.Empty, workingEntities, enabled: true, maxSelected: 3, maxChars: 300);
        }

        MemoryRecord[] snapshot;
        lock (_lock)
        {
            if (_items.Count == 0) return string.Empty;
            snapshot = _items.ToArray();
        }

        var comm = snapshot
            .Where(m => m.Category == LongTermMemoryCategory.Communication)
            .Select(m => Validate(m.Category, m.Content))
            .Where(s => s is not null)
            .Select(s => TextRedaction.TruncateCharacters(s!, 32))
            .Take(1)
            .ToArray();
        if (comm.Length > 0)
        {
            return string.Join('；', comm);
        }

        var titles = snapshot.Select(m => m.Category).Distinct().OrderBy(c => c).Select(c => c.GetTitle());
        return TextRedaction.TruncateCharacters($"已存按需偏好({string.Join('/', titles)}，委派后台时自动按需匹配)", 80);
    }

    private static HashSet<string> BuildBigrams(string text)
    {
        var chars = text.Where(char.IsLetterOrDigit).ToArray();
        var set = new HashSet<string>(StringComparer.Ordinal);
        if (chars.Length < 2)
        {
            if (chars.Length == 1) set.Add(chars[0].ToString());
            return set;
        }
        for (int i = 0; i < chars.Length - 1; i++)
        {
            set.Add(new string(chars, i, 2));
        }
        return set;
    }

    private static HashSet<int> MatchDomains(string lower)
    {
        var matched = new HashSet<int>();
        for (int i = 0; i < UniversalDomainClusters.Length; i++)
        {
            if (UniversalDomainClusters[i].Any(term => lower.Contains(term, StringComparison.Ordinal)))
            {
                matched.Add(i);
            }
        }
        return matched;
    }
}
