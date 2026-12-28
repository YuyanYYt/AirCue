using System.Globalization;
using System.Text;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Engine;

/// <summary>
/// Concrete foreground target snapshot captured prior to a destructive close/quit action
/// mirroring macOS <c>DestructiveSnapshot</c> in <c>Sources/DestructiveGuard.swift</c>.
/// </summary>
public sealed record DestructiveSnapshot(
    int ProcessId,
    string AppId,
    long WindowId,
    int? TabCount,
    string Title,
    string AppName)
{
    /// <summary>True when <paramref name="other"/> represents the exact same close/quit target.</summary>
    public bool SameTarget(DestructiveSnapshot other, MenuIntent intent)
    {
        ArgumentNullException.ThrowIfNull(other);
        if (ProcessId != other.ProcessId || !string.Equals(AppId, other.AppId, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        return intent switch
        {
            MenuIntent.Quit => true,
            MenuIntent.CloseWindow => WindowId != 0 && WindowId == other.WindowId,
            MenuIntent.CloseTab => WindowId != 0 && WindowId == other.WindowId
                && ((TabCount.HasValue && other.TabCount.HasValue)
                    ? (TabCount.Value == other.TabCount.Value && string.Equals(Title, other.Title, StringComparison.Ordinal))
                    : (!string.IsNullOrEmpty(Title) && string.Equals(Title, other.Title, StringComparison.Ordinal))),
            _ => WindowId == other.WindowId,
        };
    }

    /// <summary>Constructs a snapshot from an <see cref="Observation"/>.</summary>
    public static DestructiveSnapshot FromObservation(Observation frame, int? tabCount = null)
    {
        ArgumentNullException.ThrowIfNull(frame);
        return new DestructiveSnapshot(
            frame.ProcessId,
            frame.BundleOrAppId,
            frame.WindowId,
            tabCount,
            frame.Accessibility.WindowTitle,
            frame.AppName);
    }
}

/// <summary>Recorded destructive close/quit attempt for idempotency and causal-cascade protection.</summary>
public sealed record DestructiveRecord(
    MenuIntent Intent,
    DestructiveSnapshot Before,
    bool Verified,
    int? VoiceEpoch,
    long SpeechStartedUptimeNs,
    long CompletedUptimeNs,
    DateTimeOffset CompletedAt);

/// <summary>Classification returned by <see cref="DestructiveGuard"/>.</summary>
public enum DestructiveDecisionKind
{
    /// <summary>Action may proceed (or proceed through normal confirmation).</summary>
    Allow,

    /// <summary>Blocked because this speech turn already verified a close/quit.</summary>
    BlockDuplicateTurn,

    /// <summary>Blocked because user began speaking within the 800ms causal reaction window after a close.</summary>
    BlockCausalCascade,

    /// <summary>Unconditionally hard-blocked; user confirmation may NEVER override this verdict.</summary>
    HardBlock,
}

/// <summary>Outcome emitted by <see cref="DestructiveGuard"/> checks.</summary>
public sealed record DestructiveDecision(DestructiveDecisionKind Kind, string Reason = "")
{
    /// <summary>Allow verdict singleton.</summary>
    public static DestructiveDecision Allow { get; } = new(DestructiveDecisionKind.Allow);

    /// <summary>True if the action is permitted to continue.</summary>
    public bool IsAllowed => Kind == DestructiveDecisionKind.Allow;

    /// <summary>True if unconditionally hard-blocked.</summary>
    public bool IsHardBlocked => Kind == DestructiveDecisionKind.HardBlock;
}

/// <summary>
/// Causal idempotency and immutable hard-block guard faithfully ported from macOS
/// <c>DestructiveGuard.swift</c> with RFC-v2 hard-block guarantees:
/// <list type="bullet">
/// <item>Per-turn close limit (hard cap = 1 verified close per speech turn unless batch/explicit multi-app).</item>
/// <item>800ms causal cascade block preventing accidental closure of newly exposed windows/tabs.</item>
/// <item>Physical liveness first: never blocks retries when the prior target is still open.</item>
/// <item><c>userConfirmed</c> NEVER overrides <c>HardBlock</c> / <see cref="ReviewDecision.Block"/>.</item>
/// </list>
/// </summary>
public sealed class DestructiveGuard
{
    /// <summary>Causal visual reaction window after a verified close (800ms in nanoseconds).</summary>
    public const long CausalReactionWindowNs = 800_000_000L;

    private static readonly HashSet<string> EditableRoles = new(StringComparer.OrdinalIgnoreCase)
    {
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
        "Edit", "Document",
    };

    private static readonly HashSet<string> ItemContainerRoles = new(StringComparer.OrdinalIgnoreCase)
    {
        "AXTable", "AXOutline", "AXList", "AXRow", "AXCell", "AXBrowser", "AXCollection",
        "List", "ListItem", "Tree", "TreeItem", "DataGrid", "DataItem", "Table", "TabItem",
    };

    private static readonly string[] RepeatOrBatchMarkers =
    [
        "再关", "再退", "再删", "又关", "继续关", "继续删",
        "下一个", "另一个", "再一个", "再关一个", "再删一个",
        "全部", "所有", "全都", "一起", "依次", "批量",
        "两个", "三个", "四个", "五个", "2个", "3个", "两页", "三页", "几个", "多个", "多关",
    ];

    private static readonly string[] BatchMarkers =
    [
        "批量", "依次",
        "全部关闭", "关闭全部", "全部删除", "删除全部", "全部退出", "退出全部",
        "全都关", "全都删", "清空全部", "全部清空",
        "所有窗口", "所有标签", "所有页面", "所有文件", "关闭所有", "删除所有", "退出所有",
    ];

    private static readonly string[][] StutterGroups =
    [
        ["关闭", "关掉", "关了", "关上", "关一下"],
        ["退出", "退出一下"],
        ["删除", "删掉", "删了", "删一下"],
    ];

    private static readonly string[] StutterFillers = ["呃", "嗯", "那个", "就是"];

    private static readonly string[] SafeCancelUndoTerms =
    [
        "取消", "cancel", "撤回删除", "撤销", "undo", "恢复", "restore",
    ];

    private static readonly string[] NegatedCancelDisclaimers =
    [
        "不可取消", "无法取消", "不能取消", "不可撤销", "无法撤销", "不能撤销",
        "不可恢复", "无法恢复", "不能恢复", "不可逆",
        "cannot be undone", "can't be undone", "irreversible", "non-reversible",
    ];

    private static readonly string[] UnambiguousDeleteTerms =
    [
        "永久删除", "彻底删除", "移到废纸篓", "移至废纸篓", "移到回收站", "移至回收站",
        "清空回收站", "清空废纸篓", "permanently delete", "delete permanently",
        "move to trash", "move to recycle bin", "empty recycle bin", "empty trash",
    ];

    private static readonly string[] DeleteLabelTerms =
    [
        "删除", "删掉", "移到废纸篓", "移至废纸篓", "移到回收站", "移至回收站",
        "移除", "清空", "delete", "remove", "move to trash", "move to recycle bin",
    ];

    private readonly object _lock = new();
    private readonly INanoClock _clock;
    private DestructiveRecord? _lastClose;

    /// <summary>Initializes a new <see cref="DestructiveGuard"/>.</summary>
    public DestructiveGuard(INanoClock? clock = null)
    {
        _clock = clock ?? SystemNanoClock.Shared;
    }

    /// <summary>Most recently recorded close/quit action, if any.</summary>
    public DestructiveRecord? LastClose
    {
        get
        {
            lock (_lock) return _lastClose;
        }
    }

    /// <summary>Clears recorded close history.</summary>
    public void Reset()
    {
        lock (_lock)
        {
            _lastClose = null;
        }
    }

    /// <summary>Records a close/quit execution attempt and verification outcome.</summary>
    public void RecordClose(
        MenuIntent intent,
        DestructiveSnapshot before,
        bool verified,
        int? voiceEpoch,
        long speechStartedUptimeNs,
        long? completedUptimeNs = null,
        DateTimeOffset? completedAt = null)
    {
        ArgumentNullException.ThrowIfNull(before);
        var record = new DestructiveRecord(
            intent,
            before,
            verified,
            voiceEpoch,
            speechStartedUptimeNs,
            completedUptimeNs ?? _clock.NowUptimeNs,
            completedAt ?? _clock.UtcNow);
        lock (_lock)
        {
            _lastClose = record;
        }
    }

    /// <summary>
    /// Enforces the absolute RFC-v2 invariant that <paramref name="userConfirmed"/> NEVER overrides
    /// a Rust core <c>HardBlock</c> or <see cref="ReviewDecision.Block"/> verdict.
    /// </summary>
    public static ReviewDecision EnforceImmutableHardBlock(ReviewResult review, bool userConfirmed)
    {
        ArgumentNullException.ThrowIfNull(review);
        if (review.IsHardBlocked)
        {
            return ReviewDecision.Block;
        }
        if (review.Decision == ReviewDecision.Confirm && userConfirmed)
        {
            return ReviewDecision.Allow;
        }
        return review.Decision;
    }

    /// <summary>
    /// Evaluates whether a <see cref="ReviewResult"/> permits execution after considering
    /// <paramref name="userConfirmed"/>. Hard blocks are unconditionally immutable.
    /// </summary>
    public static DestructiveDecision EvaluateReviewVerdict(ReviewResult review, bool userConfirmed)
    {
        ArgumentNullException.ThrowIfNull(review);
        if (review.IsHardBlocked)
        {
            string reason = string.IsNullOrWhiteSpace(review.Reason)
                ? "动作已被核心安全策略硬阻止，用户确认无法覆盖此限制。"
                : review.Reason;
            return new DestructiveDecision(DestructiveDecisionKind.HardBlock, reason);
        }
        return DestructiveDecision.Allow;
    }

    /// <summary>
    /// Evaluates a close/quit request for per-turn duplicate suppression and 800ms causal cascade protection.
    /// Note that <paramref name="hardBlocked"/> and <paramref name="userConfirmed"/> obey strict
    /// non-override semantics: <paramref name="userConfirmed"/> NEVER bypasses <paramref name="hardBlocked"/>.
    /// </summary>
    public DestructiveDecision EvaluateClose(
        MenuIntent intent,
        DestructiveSnapshot currentTarget,
        bool named,
        string utterance,
        int? voiceEpoch,
        long speechStartedUptimeNs,
        long reactionWindowNs = CausalReactionWindowNs,
        bool hardBlocked = false,
        bool userConfirmed = false)
    {
        ArgumentNullException.ThrowIfNull(currentTarget);
        if (hardBlocked)
        {
            return new DestructiveDecision(
                DestructiveDecisionKind.HardBlock,
                "目标属于受保护或硬阻止操作，即使已确认也不允许关闭。");
        }

        DestructiveRecord? last;
        lock (_lock)
        {
            last = _lastClose;
        }

        if (last is null || !last.Verified)
        {
            return DestructiveDecision.Allow;
        }

        // Physical liveness first: if the exact prior target is still open on screen, always permit retry.
        if (currentTarget.SameTarget(last.Before, last.Intent))
        {
            return DestructiveDecision.Allow;
        }

        string safeUtterance = utterance ?? string.Empty;

        // Per-turn hard cap = 1 verified close per speech turn unless batch or explicit progressive multi-app.
        if (voiceEpoch.HasValue && last.VoiceEpoch == voiceEpoch.Value && !IsBatchDestructive(safeUtterance))
        {
            bool explicitDifferentApp = named
                && !string.Equals(currentTarget.AppId, last.Before.AppId, StringComparison.OrdinalIgnoreCase)
                && HasExplicitRepeatOrBatch(safeUtterance);
            if (!explicitDifferentApp)
            {
                return new DestructiveDecision(
                    DestructiveDecisionKind.BlockDuplicateTurn,
                    "本轮语音已关闭目标窗口或页面，已拦截重复关闭。");
            }
        }

        // Explicit progression/batch phrasing bypasses causal cascade guard (never bypasses HardBlock).
        if (HasExplicitRepeatOrBatch(safeUtterance))
        {
            return DestructiveDecision.Allow;
        }

        bool sameAppOrGeneric = !named || string.Equals(currentTarget.AppId, last.Before.AppId, StringComparison.OrdinalIgnoreCase);
        if (sameAppOrGeneric)
        {
            long cutoff = SaturatingAdd(last.CompletedUptimeNs, Math.Max(0, reactionWindowNs));
            if (speechStartedUptimeNs <= cutoff)
            {
                return new DestructiveDecision(
                    DestructiveDecisionKind.BlockCausalCascade,
                    $"刚才的窗口或页面已经关闭，当前新露出的「{currentTarget.AppName}」已保留；如也要关闭它请再说一次。");
            }
        }

        _ = userConfirmed;
        return DestructiveDecision.Allow;
    }

    /// <summary>
    /// Evaluates whether an item-level delete action may execute under hard-block and per-turn limits.
    /// <paramref name="userConfirmed"/> may allow a second non-hard-blocked delete, but NEVER overrides <paramref name="hardBlocked"/>.
    /// </summary>
    public static DestructiveDecision EvaluateItemDelete(
        CoreAction action,
        string focusedRole,
        string targetLabel,
        int itemDeletesCompleted,
        string utterance,
        bool hardBlocked = false,
        bool userConfirmed = false)
    {
        ArgumentNullException.ThrowIfNull(action);
        if (hardBlocked)
        {
            return new DestructiveDecision(
                DestructiveDecisionKind.HardBlock,
                "删除操作已被安全策略硬阻止，用户确认无法覆盖。");
        }
        if (!IsItemDeleteAction(action, focusedRole, targetLabel))
        {
            return DestructiveDecision.Allow;
        }
        if (itemDeletesCompleted >= 1 && !IsBatchDestructive(utterance ?? string.Empty) && !userConfirmed)
        {
            return new DestructiveDecision(
                DestructiveDecisionKind.BlockDuplicateTurn,
                "本轮已执行一次删除操作，为防止连续误删，请确认是否继续删除。");
        }
        return DestructiveDecision.Allow;
    }

    /// <summary>Compact structured receipt injected into planner prompts (valid for 20s).</summary>
    public string? SummaryForModel(DateTimeOffset? now = null)
    {
        DestructiveRecord? last;
        lock (_lock)
        {
            last = _lastClose;
        }
        if (last is null)
        {
            return null;
        }

        double age = ((now ?? _clock.UtcNow) - last.CompletedAt).TotalSeconds;
        if (age < 0 || age > 20)
        {
            return null;
        }

        string ageText = age.ToString("F1", CultureInfo.InvariantCulture);
        string trimmedTitle = TextRedaction.Trimmed(last.Before.Title);
        string titlePart = trimmedTitle.Length == 0
            ? string.Empty
            : $"「{TextRedaction.TruncateCharacters(trimmedTitle, 36)}」";
        string intentDesc = last.Intent.GetDescription();

        return last.Verified
            ? $"最近关闭回执：{ageText}秒前已核实完成{intentDesc}（{last.Before.AppName}{titlePart}）；若原目标已不在屏幕上且用户只是催促上一句，切勿误关新露出的页面/窗口；若用户看到新画面后要求关闭新页面，则正常调用 close。"
            : $"最近关闭回执：{ageText}秒前尝试{intentDesc}（{last.Before.AppName}{titlePart}）未确认关闭；若原窗口仍在屏幕上且用户重说关闭，请立即重试 close。";
    }

    /// <summary>True for editable text roles where backspace/delete edit text rather than deleting list items.</summary>
    public static bool IsEditableRole(string role) => EditableRoles.Contains(role ?? string.Empty);

    /// <summary>True when text explicitly requests repeating or batching destructive actions outside quotes.</summary>
    public static bool HasExplicitRepeatOrBatch(string text)
    {
        string stripped = StripQuotedSegments(text ?? string.Empty);
        foreach (string marker in RepeatOrBatchMarkers)
        {
            if (stripped.Contains(marker, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    /// <summary>True when text explicitly requests a batch destructive operation outside quotes.</summary>
    public static bool IsBatchDestructive(string text)
    {
        string stripped = StripQuotedSegments(text ?? string.Empty);
        foreach (string marker in BatchMarkers)
        {
            if (stripped.Contains(marker, StringComparison.Ordinal))
            {
                return true;
            }
        }
        return false;
    }

    /// <summary>
    /// Folds consecutive stuttered destructive verbs outside quotes without affecting progression or batch counts.
    /// </summary>
    public static string CollapseStutteredVerbs(string raw)
    {
        if (string.IsNullOrEmpty(raw) || ContainsQuote(raw) || IsBatchDestructive(raw))
        {
            return raw ?? string.Empty;
        }

        string text = raw;
        bool changed = true;
        int passes = 0;
        while (changed && passes < 6)
        {
            changed = false;
            passes++;
            foreach (string[] group in StutterGroups)
            {
                foreach (string first in group)
                {
                    int searchStart = 0;
                    while (searchStart < text.Length)
                    {
                        int r1 = text.IndexOf(first, searchStart, StringComparison.Ordinal);
                        if (r1 < 0)
                        {
                            break;
                        }
                        int cursor = r1 + first.Length;
                        while (cursor < text.Length)
                        {
                            char ch = text[cursor];
                            if (char.IsWhiteSpace(ch) || ch is '，' or ',' or '、' or '…')
                            {
                                cursor++;
                            }
                            else
                            {
                                string? filler = FindPrefix(text, cursor, StutterFillers);
                                if (filler is not null)
                                {
                                    cursor += filler.Length;
                                }
                                else
                                {
                                    break;
                                }
                            }
                        }

                        string? second = FindPrefix(text, cursor, group);
                        if (second is not null)
                        {
                            text = string.Concat(text.AsSpan(0, r1), second, text.AsSpan(cursor + second.Length));
                            changed = true;
                            break;
                        }
                        searchStart = r1 + first.Length;
                    }
                    if (changed) break;
                }
                if (changed) break;
            }
        }
        return text;
    }

    /// <summary>
    /// True for item-level destructive deletions on both macOS and Windows key mappings
    /// (<c>CMD+BACKSPACE</c>, <c>DELETE</c>, <c>SHIFT+DELETE</c>, <c>CTRL+D</c>, or bare
    /// <c>BACKSPACE</c>/<c>FORWARD_DELETE</c> in non-editable list/container roles, or delete button labels).
    /// </summary>
    public static bool IsItemDeleteAction(CoreAction action, string focusedRole, string targetLabel = "")
    {
        ArgumentNullException.ThrowIfNull(action);
        if (action.Kind == ActionKind.Key)
        {
            if (IsEditableRole(focusedRole) || action.Keys is null || action.Keys.Count == 0)
            {
                return false;
            }
            string chord = string.Join('+', ProgressGuard.NormalizeChordTokens(action.Keys));
            if (chord is "CMD+BACKSPACE" or "SHIFT+DELETE" or "CTRL+D")
            {
                return true;
            }
            return (chord is "BACKSPACE" or "FORWARD_DELETE" or "DELETE")
                && ItemContainerRoles.Contains(focusedRole ?? string.Empty);
        }

        if (action.Kind is ActionKind.Click or ActionKind.ClickElement)
        {
            string lower = StripEvasionChars(TextRedaction.Trimmed(targetLabel)).ToLowerInvariant();
            if (lower.Length == 0)
            {
                return false;
            }
            string withoutDisclaimers = lower;
            foreach (string disclaimer in NegatedCancelDisclaimers)
            {
                withoutDisclaimers = withoutDisclaimers.Replace(disclaimer, " ", StringComparison.Ordinal);
            }
            bool startsWithCancel = SafeCancelUndoTerms.Any(safe => withoutDisclaimers.StartsWith(safe, StringComparison.Ordinal));
            if (!startsWithCancel)
            {
                foreach (string term in UnambiguousDeleteTerms)
                {
                    if (withoutDisclaimers.Contains(term, StringComparison.Ordinal))
                    {
                        return true;
                    }
                }
            }
            foreach (string safe in SafeCancelUndoTerms)
            {
                if (withoutDisclaimers.Contains(safe, StringComparison.Ordinal))
                {
                    return false;
                }
            }
            foreach (string term in DeleteLabelTerms)
            {
                if (withoutDisclaimers.Contains(term, StringComparison.Ordinal))
                {
                    return true;
                }
            }
        }

        return false;
    }

    internal static string StripEvasionChars(string input)
    {
        if (string.IsNullOrEmpty(input))
        {
            return string.Empty;
        }
        var sb = new StringBuilder(input.Length);
        foreach (Rune rune in input.EnumerateRunes())
        {
            int v = rune.Value;
            bool isEvasion = v is 0x00AD or 0x034F or 0x061C or 0x3164 or 0xFEFF or 0xFFA0
                || v is >= 0x115F and <= 0x1160
                || v is >= 0x17B4 and <= 0x17B5
                || v is >= 0x180B and <= 0x180E
                || v is >= 0x200B and <= 0x200F
                || v is >= 0x202A and <= 0x202E
                || v is >= 0x2060 and <= 0x2069
                || v is >= 0xFE00 and <= 0xFE0F
                || v is >= 0xE0100 and <= 0xE01EF;
            if (!isEvasion)
            {
                sb.Append(rune.ToString());
            }
        }
        return sb.ToString();
    }

    private static long SaturatingAdd(long a, long b)
    {
        if (b > 0 && a > long.MaxValue - b)
        {
            return long.MaxValue;
        }
        return a + b;
    }

    private static string? FindPrefix(string text, int startIndex, string[] candidates)
    {
        foreach (string c in candidates)
        {
            if (text.AsSpan(startIndex).StartsWith(c.AsSpan(), StringComparison.Ordinal))
            {
                return c;
            }
        }
        return null;
    }

    private static bool ContainsQuote(string text)
    {
        foreach (char ch in text)
        {
            if (ch is '"' or '\'' or '`' or '“' or '”' or '‘' or '’' or '「' or '」' or '《' or '》' or '（' or '）')
            {
                return true;
            }
        }
        return false;
    }

    private static string StripQuotedSegments(string text)
    {
        if (!ContainsQuote(text))
        {
            return text;
        }
        var sb = new StringBuilder(text.Length);
        char? closeQuote = null;
        foreach (char ch in text)
        {
            if (closeQuote.HasValue)
            {
                if (ch == closeQuote.Value)
                {
                    closeQuote = null;
                }
                continue;
            }
            char? expectedClose = ch switch
            {
                '"' => '"',
                '\'' => '\'',
                '`' => '`',
                '“' => '”',
                '‘' => '’',
                '「' => '」',
                '《' => '》',
                '（' => '）',
                _ => null,
            };
            if (expectedClose.HasValue)
            {
                closeQuote = expectedClose;
                continue;
            }
            sb.Append(ch);
        }
        return sb.ToString();
    }
}
