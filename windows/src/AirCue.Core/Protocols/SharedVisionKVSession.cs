using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using AirCue.Core.Domain;
using AirCue.Core.Interop;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Protocols;

/// <summary>
/// Strict append-only multi-turn Shared KV-cache session mirroring macOS
/// <c>SharedVisionKVSession</c> in <c>Sources/SharedKVMemory.swift</c>:
/// 1. Immutable Message 0 (<c>system</c> / <c>instructions</c>) locked for the active signature.
/// 2. Strict alternating <c>user -&gt; assistant</c> committed turns across fast (<c>thinking: off</c>)
///    and on-demand low-thinking reflection (<c>thinking: low</c>).
/// 3. Block hysteresis compaction preserving archived snippets instead of mutating every turn.
/// 4. Ephemeral probes so <c>ambient_ignored</c> and reflection calls never mutate committed KV history.
/// 5. Lossless interrupt commits preserving exact executed history and strict alternation.
/// </summary>
public sealed class SharedVisionKVSession
{
    /// <summary>Role of a committed or probe turn.</summary>
    public enum TurnRole
    {
        /// <summary>User observation turn.</summary>
        User,
        /// <summary>Assistant action/reply turn.</summary>
        Assistant,
    }

    /// <summary>
    /// Immutable session signature controlling prefix validity. Any mismatch resets committed turns.
    /// </summary>
    public sealed record Signature(
        string Endpoint,
        string Model,
        ApiProtocol ApiProtocol,
        bool GuideMode,
        bool UseToolCalls,
        bool SpeakWhileExecuting,
        bool WithElements,
        bool SiteEvidence = false,
        CoordinateSpace CoordinateSpace = CoordinateSpace.Norm1000);

    /// <summary>Stored turn record inside the append-only KV history.</summary>
    public sealed record Turn(
        TurnRole Role,
        string Text,
        string? ImageDataUrl,
        string? PreviousImageDataUrl,
        IReadOnlyList<string> ExtraImageDataUrls,
        IReadOnlyList<string> ExtraImageLabels,
        string StepTag,
        DateTimeOffset Timestamp);

    /// <summary>Maximum inline images retained before pruning old frames.</summary>
    public const int MaxInlineFrames = 8;

    /// <summary>Recent frames retained after pruning.</summary>
    public const int KeepRecentFramesAfterPrune = 4;

    /// <summary>Maximum committed turns before block hysteresis compaction triggers.</summary>
    public const int MaxTurnsBeforeCompaction = 36;

    /// <summary>Tail turns kept verbatim after compaction.</summary>
    public const int KeepTailTurnsAfterCompaction = 18;

    /// <summary>Maximum archived summary snippet entries retained.</summary>
    public const int MaxArchivedSnippets = 60;

    /// <summary>Maximum character length per archived snippet line.</summary>
    public const int MaxSnippetChars = 180;

    private readonly object _lock = new();
    private Signature? _signature;
    private string _systemPrompt = string.Empty;
    private readonly List<Turn> _turns = [];
    private readonly List<string> _archivedSnippets = [];
    private ulong _generation;
    private int _prefixEpoch;

    /// <summary>Monotonic session generation incremented on resets or signature changes.</summary>
    public ulong CurrentGeneration
    {
        get { lock (_lock) { return _generation; } }
    }

    /// <summary>Monotonic epoch incremented whenever the committed prefix changes shape.</summary>
    public int PrefixEpoch
    {
        get { lock (_lock) { return _prefixEpoch; } }
    }

    /// <summary>Number of committed turns currently held.</summary>
    public int TurnCount
    {
        get { lock (_lock) { return _turns.Count; } }
    }

    /// <summary>Number of archived summary snippets accumulated from compactions.</summary>
    public int ArchivedSnippetCount
    {
        get { lock (_lock) { return _archivedSnippets.Count; } }
    }

    /// <summary>Immutable snapshot of archived summary snippets.</summary>
    public IReadOnlyList<string> ArchivedSnippetEntries
    {
        get { lock (_lock) { return [.. _archivedSnippets]; } }
    }

    /// <summary>Total count of inline image attachments across committed turns.</summary>
    public int AttachedImageCount
    {
        get
        {
            lock (_lock)
            {
                return CountImagesLocked();
            }
        }
    }

    /// <summary>Clears signature, prompt, turns, and archived snippets, advancing generation.</summary>
    public void Reset()
    {
        lock (_lock)
        {
            _signature = null;
            _systemPrompt = string.Empty;
            _turns.Clear();
            _archivedSnippets.Clear();
            _generation++;
            _prefixEpoch++;
        }
    }

    /// <summary>
    /// Ensures immutable Message 0 matches <paramref name="signature"/>. If the endpoint, model,
    /// protocol, or tool signature changes, starts a clean prefix and advances generation.
    /// </summary>
    public string EnsureSystemPrompt(string prompt, Signature signature)
    {
        ArgumentNullException.ThrowIfNull(prompt);
        ArgumentNullException.ThrowIfNull(signature);
        lock (_lock)
        {
            if (_signature == signature && _systemPrompt.Length > 0)
            {
                return _systemPrompt;
            }
            bool wasInitialized = _signature is not null;
            _signature = signature;
            _systemPrompt = prompt;
            _turns.Clear();
            _archivedSnippets.Clear();
            if (wasInitialized)
            {
                _generation++;
            }
            _prefixEpoch++;
            return _systemPrompt;
        }
    }

    /// <summary>
    /// Computes a deterministic SHA-256 hex digest of the locked system prompt and committed turns
    /// serialized with sorted keys via <see cref="StrictJson.SerializeCanonical"/>.
    /// </summary>
    public string ComputePrefixSha256()
    {
        string canonical;
        lock (_lock)
        {
            var messages = new List<Dictionary<string, object?>>(_turns.Count + 1)
            {
                new() { ["role"] = "system", ["content"] = _systemPrompt },
            };
            foreach (Turn turn in _turns)
            {
                messages.Add(FormatChatTurn(turn));
            }
            canonical = StrictJson.SerializeCanonical(messages);
        }
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(canonical));
        return Convert.ToHexStringLower(hash);
    }

    /// <summary>
    /// Builds OpenAI <c>/chat/completions</c> messages with an ephemeral trailing user turn
    /// WITHOUT mutating committed turns.
    /// </summary>
    public IReadOnlyList<Dictionary<string, object?>> BuildChatMessages(
        string systemPrompt,
        Signature signature,
        string userText,
        ReadOnlyMemory<byte>? image = null,
        ReadOnlyMemory<byte>? previousImage = null,
        IReadOnlyList<ReadOnlyMemory<byte>>? extraImages = null,
        IReadOnlyList<string>? extraImageLabels = null)
    {
        string lockedSys = EnsureSystemPrompt(systemPrompt, signature);
        Turn[] snapshot;
        lock (_lock)
        {
            snapshot = [.. _turns];
        }

        var messages = new List<Dictionary<string, object?>>(snapshot.Length + 3)
        {
            new() { ["role"] = "system", ["content"] = lockedSys },
        };
        foreach (Turn t in snapshot)
        {
            messages.Add(FormatChatTurn(t));
        }
        if (snapshot.Length > 0 && snapshot[^1].Role == TurnRole.User)
        {
            messages.Add(new Dictionary<string, object?> { ["role"] = "assistant", ["content"] = "(interrupted before reply)" });
        }

        var probe = CreateProbeTurn(userText, image, previousImage, extraImages, extraImageLabels);
        messages.Add(FormatChatTurn(probe));
        return messages;
    }

    /// <summary>
    /// Builds ephemeral reflection <c>/chat/completions</c> messages reusing immutable Message 0
    /// and committed turns without mutating KV state.
    /// </summary>
    public IReadOnlyList<Dictionary<string, object?>> BuildEphemeralReflectionChatMessages(
        string systemPrompt,
        Signature signature,
        string reflectionPrompt,
        ReadOnlyMemory<byte>? latestFrame = null,
        IReadOnlyList<ReadOnlyMemory<byte>>? extraImages = null,
        IReadOnlyList<string>? extraImageLabels = null) =>
        BuildChatMessages(systemPrompt, signature, reflectionPrompt, latestFrame, previousImage: null, extraImages, extraImageLabels);

    /// <summary>
    /// Builds OpenAI <c>/responses</c> instructions and input array with an ephemeral trailing user turn
    /// WITHOUT mutating committed turns.
    /// </summary>
    public (string Instructions, IReadOnlyList<Dictionary<string, object?>> Input) BuildResponsesInput(
        string systemPrompt,
        Signature signature,
        string userText,
        ReadOnlyMemory<byte>? image = null,
        ReadOnlyMemory<byte>? previousImage = null,
        IReadOnlyList<ReadOnlyMemory<byte>>? extraImages = null,
        IReadOnlyList<string>? extraImageLabels = null)
    {
        string lockedSys = EnsureSystemPrompt(systemPrompt, signature);
        Turn[] snapshot;
        lock (_lock)
        {
            snapshot = [.. _turns];
        }

        var input = new List<Dictionary<string, object?>>(snapshot.Length + 2);
        foreach (Turn t in snapshot)
        {
            input.Add(FormatResponsesTurn(t));
        }
        if (snapshot.Length > 0 && snapshot[^1].Role == TurnRole.User)
        {
            input.Add(new Dictionary<string, object?> { ["role"] = "assistant", ["content"] = "(interrupted before reply)" });
        }

        var probe = CreateProbeTurn(userText, image, previousImage, extraImages, extraImageLabels);
        input.Add(FormatResponsesTurn(probe));
        return (lockedSys, input);
    }

    /// <summary>
    /// Builds ephemeral reflection <c>/responses</c> instructions and input sharing the committed KV prefix.
    /// </summary>
    public (string Instructions, IReadOnlyList<Dictionary<string, object?>> Input) BuildEphemeralReflectionResponsesInput(
        string systemPrompt,
        Signature signature,
        string reflectionPrompt,
        ReadOnlyMemory<byte>? latestFrame = null,
        IReadOnlyList<ReadOnlyMemory<byte>>? extraImages = null,
        IReadOnlyList<string>? extraImageLabels = null) =>
        BuildResponsesInput(systemPrompt, signature, reflectionPrompt, latestFrame, previousImage: null, extraImages, extraImageLabels);

    /// <summary>
    /// Commits a completed <c>(user, assistant)</c> exchange onto the append-only tail.
    /// Defaults to Option A (<paramref name="commitImages"/> = <c>false</c>) so past turns remain
    /// immutable text deltas preserving server-side KV-cache prefix hits across long tasks.
    /// </summary>
    public bool CommitTurn(
        string userText,
        ReadOnlyMemory<byte>? image,
        ReadOnlyMemory<byte>? previousImage,
        string assistantReply,
        string stepTag = "",
        ulong? expectedGeneration = null,
        bool commitImages = false)
    {
        _ = previousImage;
        lock (_lock)
        {
            if (expectedGeneration.HasValue && expectedGeneration.Value != _generation)
            {
                return false;
            }
            DateTimeOffset now = DateTimeOffset.UtcNow;
            if (_turns.Count > 0 && _turns[^1].Role == TurnRole.User)
            {
                _turns.Add(new Turn(TurnRole.Assistant, "(interrupted before reply)", null, null, [], [], "interrupted", now));
            }

            string cleanReply = StrictJson.StripThinkingBlocks(assistantReply);
            string? committedImageUrl = commitImages && image is { IsEmpty: false } img
                ? EncodeJpegDataUrl(img.Span)
                : null;

            _turns.Add(new Turn(TurnRole.User, userText, committedImageUrl, null, [], [], stepTag, now));
            _turns.Add(new Turn(
                TurnRole.Assistant,
                cleanReply.Length == 0 ? "(no reply)" : cleanReply,
                null,
                null,
                [],
                [],
                stepTag,
                now));

            CompactIfNeededLocked();
            return true;
        }
    }

    /// <summary>
    /// Records already-dispatched work after a mid-task interrupt while preserving strict
    /// <c>user -&gt; assistant</c> turn alternation.
    /// </summary>
    public bool RecordLosslessInterrupt(string note, ulong? expectedGeneration = null)
    {
        string clean = TextRedaction.Trimmed(note);
        if (clean.Length == 0)
        {
            return false;
        }

        lock (_lock)
        {
            if (expectedGeneration.HasValue && expectedGeneration.Value != _generation)
            {
                return false;
            }
            DateTimeOffset now = DateTimeOffset.UtcNow;
            if (_turns.Count > 0 && _turns[^1].Role == TurnRole.User)
            {
                _turns.Add(new Turn(TurnRole.Assistant, $"# interrupted: {clean}", null, null, [], [], "interrupted", now));
            }
            else
            {
                _turns.Add(new Turn(TurnRole.User, $"[实时打断] {clean}", null, null, [], [], "interrupted", now));
                _turns.Add(new Turn(TurnRole.Assistant, "已收到打断，停止未派发动作，不重复已生效操作。", null, null, [], [], "interrupted_ack", now));
            }
            return true;
        }
    }

    /// <summary>
    /// Strips older inline image data URLs while keeping text history intact.
    /// </summary>
    public int PruneOldImages(int keepRecentFrames = KeepRecentFramesAfterPrune)
    {
        lock (_lock)
        {
            return PruneOldImagesLocked(keepRecentFrames);
        }
    }

    private int CountImagesLocked()
    {
        int total = 0;
        for (int i = 0; i < _turns.Count; i++)
        {
            Turn t = _turns[i];
            if (t.ImageDataUrl is not null) total++;
            if (t.PreviousImageDataUrl is not null) total++;
            total += t.ExtraImageDataUrls.Count;
        }
        return total;
    }

    private int PruneOldImagesLocked(int keepRecentFrames)
    {
        int kept = 0;
        int pruned = 0;
        for (int idx = _turns.Count - 1; idx >= 0; idx--)
        {
            Turn t = _turns[idx];
            bool hasImg = t.ImageDataUrl is not null;
            bool hasPrev = t.PreviousImageDataUrl is not null;
            bool hasExtra = t.ExtraImageDataUrls.Count > 0;
            if (!hasImg && !hasPrev && !hasExtra)
            {
                continue;
            }

            string updatedText = t.Text;
            string? updatedImg = t.ImageDataUrl;
            string? updatedPrev = t.PreviousImageDataUrl;
            IReadOnlyList<string> updatedExtra = t.ExtraImageDataUrls;
            IReadOnlyList<string> updatedLabels = t.ExtraImageLabels;

            if (hasExtra)
            {
                pruned += t.ExtraImageDataUrls.Count;
                updatedExtra = [];
                updatedLabels = [];
            }
            if (hasPrev)
            {
                updatedPrev = null;
                pruned++;
            }
            if (hasImg)
            {
                if (kept < keepRecentFrames)
                {
                    kept++;
                }
                else
                {
                    updatedImg = null;
                    if (!updatedText.Contains("[历史帧已归档]", StringComparison.Ordinal))
                    {
                        updatedText += "\n[历史帧已归档]";
                    }
                    pruned++;
                }
            }

            _turns[idx] = t with
            {
                Text = updatedText,
                ImageDataUrl = updatedImg,
                PreviousImageDataUrl = updatedPrev,
                ExtraImageDataUrls = updatedExtra,
                ExtraImageLabels = updatedLabels,
            };
        }

        if (pruned > 0)
        {
            _prefixEpoch++;
        }
        return pruned;
    }

    private void CompactIfNeededLocked()
    {
        if (CountImagesLocked() > MaxInlineFrames)
        {
            _ = PruneOldImagesLocked(KeepRecentFramesAfterPrune);
        }
        if (_turns.Count <= MaxTurnsBeforeCompaction)
        {
            return;
        }

        bool hasExistingSummary = _turns.Count >= 2
            && string.Equals(_turns[0].StepTag, "compaction_summary_user", StringComparison.Ordinal)
            && string.Equals(_turns[1].StepTag, "compaction_summary_assistant", StringComparison.Ordinal);

        int effectiveCount = _turns.Count - (hasExistingSummary ? 2 : 0);
        int actualDrop = ((effectiveCount - KeepTailTurnsAfterCompaction) / 2) * 2;
        if (actualDrop < 2 || actualDrop >= effectiveCount)
        {
            return;
        }

        if (hasExistingSummary)
        {
            _turns.RemoveRange(0, 2);
        }

        List<Turn> evicted = _turns.GetRange(0, actualDrop);
        _turns.RemoveRange(0, actualDrop);

        foreach (Turn t in evicted)
        {
            string roleTag = t.Role == TurnRole.User ? "(user): " : "(assistant): ";
            string compactLine = StrictJson.StripThinkingBlocks(t.Text).Replace('\n', ' ').Trim();
            int maxBody = Math.Max(16, MaxSnippetChars - roleTag.Length);
            string clipped = compactLine.Length > maxBody
                ? TextRedaction.TruncateCharacters(compactLine, maxBody - 3) + "..."
                : compactLine;
            _archivedSnippets.Add(roleTag + clipped);
        }

        if (_archivedSnippets.Count > MaxArchivedSnippets)
        {
            _archivedSnippets.RemoveRange(0, _archivedSnippets.Count - MaxArchivedSnippets);
        }

        string summaryText = "[较早步骤压缩摘要]\n" + string.Join('\n', _archivedSnippets);
        DateTimeOffset now = DateTimeOffset.UtcNow;
        _turns.Insert(0, new Turn(TurnRole.User, summaryText, null, null, [], [], "compaction_summary_user", now));
        _turns.Insert(1, new Turn(TurnRole.Assistant, "已了解较早步骤摘要，继续基于最新画面推进。", null, null, [], [], "compaction_summary_assistant", now));
        _prefixEpoch++;
    }

    private static Turn CreateProbeTurn(
        string userText,
        ReadOnlyMemory<byte>? image,
        ReadOnlyMemory<byte>? previousImage,
        IReadOnlyList<ReadOnlyMemory<byte>>? extraImages,
        IReadOnlyList<string>? extraImageLabels)
    {
        var extraUrls = new List<string>();
        if (extraImages is { Count: > 0 })
        {
            for (int i = 0; i < extraImages.Count; i++)
            {
                if (!extraImages[i].IsEmpty)
                {
                    extraUrls.Add(EncodeJpegDataUrl(extraImages[i].Span));
                }
            }
        }
        return new Turn(
            TurnRole.User,
            userText,
            image is { IsEmpty: false } img ? EncodeJpegDataUrl(img.Span) : null,
            previousImage is { IsEmpty: false } prev ? EncodeJpegDataUrl(prev.Span) : null,
            extraUrls,
            extraImageLabels ?? [],
            "probe",
            DateTimeOffset.UtcNow);
    }

    private static Dictionary<string, object?> FormatChatTurn(Turn turn)
    {
        if (turn.Role == TurnRole.Assistant)
        {
            return new Dictionary<string, object?>
            {
                ["role"] = "assistant",
                ["content"] = turn.Text,
            };
        }

        if (turn.ImageDataUrl is null && turn.PreviousImageDataUrl is null && turn.ExtraImageDataUrls.Count == 0)
        {
            return new Dictionary<string, object?>
            {
                ["role"] = "user",
                ["content"] = turn.Text,
            };
        }

        var parts = new List<Dictionary<string, object?>>
        {
            new() { ["type"] = "text", ["text"] = turn.Text },
        };

        for (int idx = 0; idx < turn.ExtraImageDataUrls.Count; idx++)
        {
            string customLabel = idx < turn.ExtraImageLabels.Count ? TextRedaction.Trimmed(turn.ExtraImageLabels[idx]) : string.Empty;
            string label = customLabel.Length == 0 ? $"【回顾历史参考帧 #{idx + 1}】" : customLabel;
            parts.Add(new Dictionary<string, object?> { ["type"] = "text", ["text"] = label });
            parts.Add(new Dictionary<string, object?>
            {
                ["type"] = "image_url",
                ["image_url"] = new Dictionary<string, object?> { ["url"] = turn.ExtraImageDataUrls[idx] },
            });
        }

        if (turn.PreviousImageDataUrl is not null)
        {
            parts.Add(new Dictionary<string, object?> { ["type"] = "text", ["text"] = "【上一帧画面（动作前对比）】" });
            parts.Add(new Dictionary<string, object?>
            {
                ["type"] = "image_url",
                ["image_url"] = new Dictionary<string, object?> { ["url"] = turn.PreviousImageDataUrl },
            });
            if (turn.ImageDataUrl is not null)
            {
                parts.Add(new Dictionary<string, object?> { ["type"] = "text", ["text"] = "【当前最新画面（请以此帧坐标为准）】" });
            }
        }
        else if (turn.ExtraImageDataUrls.Count > 0 && turn.ImageDataUrl is not null)
        {
            parts.Add(new Dictionary<string, object?> { ["type"] = "text", ["text"] = "【当前最新画面（请以此帧坐标为准）】" });
        }

        if (turn.ImageDataUrl is not null)
        {
            parts.Add(new Dictionary<string, object?>
            {
                ["type"] = "image_url",
                ["image_url"] = new Dictionary<string, object?> { ["url"] = turn.ImageDataUrl },
            });
        }

        return new Dictionary<string, object?>
        {
            ["role"] = "user",
            ["content"] = parts,
        };
    }

    private static Dictionary<string, object?> FormatResponsesTurn(Turn turn)
    {
        if (turn.Role == TurnRole.Assistant)
        {
            return new Dictionary<string, object?>
            {
                ["role"] = "assistant",
                ["content"] = turn.Text,
            };
        }

        if (turn.ImageDataUrl is null && turn.PreviousImageDataUrl is null && turn.ExtraImageDataUrls.Count == 0)
        {
            return new Dictionary<string, object?>
            {
                ["role"] = "user",
                ["content"] = new List<Dictionary<string, object?>>
                {
                    new() { ["type"] = "input_text", ["text"] = turn.Text },
                },
            };
        }

        var parts = new List<Dictionary<string, object?>>
        {
            new() { ["type"] = "input_text", ["text"] = turn.Text },
        };

        for (int idx = 0; idx < turn.ExtraImageDataUrls.Count; idx++)
        {
            string customLabel = idx < turn.ExtraImageLabels.Count ? TextRedaction.Trimmed(turn.ExtraImageLabels[idx]) : string.Empty;
            string label = customLabel.Length == 0 ? $"【回顾历史参考帧 #{idx + 1}】" : customLabel;
            parts.Add(new Dictionary<string, object?> { ["type"] = "input_text", ["text"] = label });
            parts.Add(new Dictionary<string, object?> { ["type"] = "input_image", ["image_url"] = turn.ExtraImageDataUrls[idx] });
        }

        if (turn.PreviousImageDataUrl is not null)
        {
            parts.Add(new Dictionary<string, object?> { ["type"] = "input_text", ["text"] = "【上一帧画面（动作前对比）】" });
            parts.Add(new Dictionary<string, object?> { ["type"] = "input_image", ["image_url"] = turn.PreviousImageDataUrl });
            if (turn.ImageDataUrl is not null)
            {
                parts.Add(new Dictionary<string, object?> { ["type"] = "input_text", ["text"] = "【当前最新画面（请以此帧坐标为准）】" });
            }
        }
        else if (turn.ExtraImageDataUrls.Count > 0 && turn.ImageDataUrl is not null)
        {
            parts.Add(new Dictionary<string, object?> { ["type"] = "input_text", ["text"] = "【当前最新画面（请以此帧坐标为准）】" });
        }

        if (turn.ImageDataUrl is not null)
        {
            parts.Add(new Dictionary<string, object?> { ["type"] = "input_image", ["image_url"] = turn.ImageDataUrl });
        }

        return new Dictionary<string, object?>
        {
            ["role"] = "user",
            ["content"] = parts,
        };
    }

    private static string EncodeJpegDataUrl(ReadOnlySpan<byte> imageBytes) =>
        "data:image/jpeg;base64," + Convert.ToBase64String(imageBytes);
}

/// <summary>
/// Signals informing <see cref="ReflectionPolicy"/> whether an on-demand low-think reflection
/// turn should be invoked over the shared KV-cache prefix.
/// </summary>
public sealed record ReflectionTriggerContext(
    int StepsSinceLastReflection,
    int ConsecutiveIneffectiveSteps,
    int DetectedCycleLength,
    bool ShellFailureStreak,
    bool ClaimedDonePendingVerification,
    int BurstStepThreshold = 4);

/// <summary>
/// Policy governing on-demand same-model low-thinking reflection over a shared KV prefix.
/// </summary>
public static class ReflectionPolicy
{
    /// <summary>Decides whether to trigger an ephemeral low-think reflection call.</summary>
    public static bool ShouldReflect(ReflectionTriggerContext context)
    {
        ArgumentNullException.ThrowIfNull(context);
        return context.DetectedCycleLength > 0
            || context.ConsecutiveIneffectiveSteps >= 2
            || context.ShellFailureStreak
            || context.ClaimedDonePendingVerification
            || context.StepsSinceLastReflection >= Math.Max(1, context.BurstStepThreshold);
    }

    /// <summary>
    /// Selects <see cref="ThinkingMode.Low"/> when the active preset supports thinking,
    /// falling back to <see cref="ThinkingMode.Off"/> for non-thinking relays/models.
    /// </summary>
    public static ThinkingMode ResolveThinkingMode(ProviderPreset preset)
    {
        ArgumentNullException.ThrowIfNull(preset);
        return DiscoveredModel.GetThinkingSupport(preset).Supported
            ? ThinkingMode.Low
            : ThinkingMode.Off;
    }

    /// <summary>
    /// Formats a stage-reflection prompt with the strict tool-free JSON output contract.
    /// </summary>
    public static string BuildReflectionUserPrompt(string prompt)
    {
        string clean = TextRedaction.Trimmed(prompt);
        const string contract = """
            【纯质检输出协议 · 严禁调用 operate 工具】
            本轮为阶段质量核验与重规划模式，严禁调用任何工具（包括 operate）。请直接输出且仅输出一个合法 JSON 对象（不要 Markdown 代码块外的多余说明）：
            {"task_completed":false,"should_continue":true,"progress_made":true,"goal_progress_pct":0,"verified_evidence":"基于最新画面可见的已达成证据","missing_or_defect":"","next_action_plan":"下一步精确可执行方案（含快捷键/坐标/步骤）","prefer_shortcuts":false,"need_more_steps":false,"outcomes":["用户要求的第1项最终结果"],"proofs":[],"shell_command":null,"recall_range":null,"recall_last_n":null,"recall_keyword":null}
            规则：
            1) 仅当最新画面明确证明用户总目标已完整达成时才设 task_completed=true、should_continue=false，且 missing_or_defect 必须为空字符串 ""；
            2) 若因外部权限/登录/缺失素材等必须向用户提问而无法继续，设 task_completed=false、should_continue=false 并在 missing_or_defect 写清原因；
            3) 其余未完成情况设 task_completed=false、should_continue=true，在 next_action_plan 给出具体可执行步骤；如需探测/核验/处理媒体或文件可填 shell_command；如需回看早期截图可填 recall_range([起始步,结束步]) / recall_last_n / recall_keyword；
            4) 首次质检请在 outcomes 数组中按原顺序列出用户要求的各项最终结果；当 task_completed=true 时，必须在 proofs 数组中逐项填写最新画面上可直接证实的具体依据。
            """;

        if (clean.StartsWith("[MODE: POST_BURST_REFLECT]", StringComparison.Ordinal))
        {
            return clean.Contains("\"task_completed\"", StringComparison.Ordinal) ? clean : $"{clean}\n\n{contract}";
        }
        return $"[MODE: POST_BURST_REFLECT]\n{clean}\n\n{contract}";
    }
}

/// <summary>
/// Parsed JSON payload returned by a same-model low-thinking reflection call.
/// </summary>
public sealed record PostBurstReflection(
    bool TaskCompleted,
    bool ShouldContinue,
    bool ProgressMade,
    int GoalProgressPct,
    string VerifiedEvidence,
    string MissingOrDefect,
    string NextActionPlan,
    bool PreferShortcuts,
    bool NeedMoreSteps,
    IReadOnlyList<string> Outcomes,
    IReadOnlyList<string> Proofs,
    string? ShellCommand,
    int[]? RecallRange,
    int? RecallLastN,
    string? RecallKeyword)
{
    /// <summary>Attempts to parse a reflection JSON object strictly without failing on fenced output.</summary>
    public static PostBurstReflection? TryParse(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return null;
        }
        string stripped = StrictJson.StripCodeFence(StrictJson.StripThinkingBlocks(raw));
        string? extracted = StrictJson.ExtractBalancedObject(stripped);
        if (extracted is null)
        {
            return null;
        }
        try
        {
            using JsonDocument doc = StrictJson.ParseDocument(StrictJson.SanitizeCommas(extracted));
            JsonElement root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return null;
            }

            static bool GetBool(JsonElement obj, string name, bool fallback) =>
                obj.TryGetProperty(name, out JsonElement el) && el.ValueKind is JsonValueKind.True or JsonValueKind.False
                    ? el.GetBoolean()
                    : fallback;

            static string GetString(JsonElement obj, string name) =>
                obj.TryGetProperty(name, out JsonElement el) && el.ValueKind == JsonValueKind.String
                    ? el.GetString()?.Trim() ?? string.Empty
                    : string.Empty;

            static string? GetNullableString(JsonElement obj, string name) =>
                obj.TryGetProperty(name, out JsonElement el) && el.ValueKind == JsonValueKind.String
                    ? (el.GetString()?.Trim() is { Length: > 0 } s ? s : null)
                    : null;

            static IReadOnlyList<string> GetStringArray(JsonElement obj, string name)
            {
                if (!obj.TryGetProperty(name, out JsonElement el) || el.ValueKind != JsonValueKind.Array)
                {
                    return [];
                }
                var list = new List<string>();
                foreach (JsonElement item in el.EnumerateArray())
                {
                    if (item.ValueKind == JsonValueKind.String)
                    {
                        list.Add(item.GetString()?.Trim() ?? string.Empty);
                    }
                }
                return list;
            }

            int pct = root.TryGetProperty("goal_progress_pct", out JsonElement pctEl) && pctEl.TryGetInt32(out int p)
                ? Math.Clamp(p, 0, 100)
                : 0;

            int[]? recallRange = null;
            if (root.TryGetProperty("recall_range", out JsonElement rangeEl)
                && rangeEl.ValueKind == JsonValueKind.Array
                && rangeEl.GetArrayLength() == 2
                && rangeEl[0].TryGetInt32(out int r0)
                && rangeEl[1].TryGetInt32(out int r1))
            {
                recallRange = [r0, r1];
            }

            int? recallLastN = root.TryGetProperty("recall_last_n", out JsonElement lastEl) && lastEl.TryGetInt32(out int ln)
                ? ln
                : null;

            return new PostBurstReflection(
                TaskCompleted: GetBool(root, "task_completed", false),
                ShouldContinue: GetBool(root, "should_continue", true),
                ProgressMade: GetBool(root, "progress_made", false),
                GoalProgressPct: pct,
                VerifiedEvidence: SecretRedactor.Redact(GetString(root, "verified_evidence")),
                MissingOrDefect: SecretRedactor.Redact(GetString(root, "missing_or_defect")),
                NextActionPlan: SecretRedactor.Redact(GetString(root, "next_action_plan")),
                PreferShortcuts: GetBool(root, "prefer_shortcuts", false),
                NeedMoreSteps: GetBool(root, "need_more_steps", false),
                Outcomes: GetStringArray(root, "outcomes"),
                Proofs: GetStringArray(root, "proofs"),
                ShellCommand: GetNullableString(root, "shell_command"),
                RecallRange: recallRange,
                RecallLastN: recallLastN,
                RecallKeyword: GetNullableString(root, "recall_keyword"));
        }
        catch (JsonException)
        {
            return null;
        }
    }
}

/// <summary>
/// Progress- and reversion-aware repeating cycle detector for fast execution bursts,
/// mirroring <c>FastBurstCycleDetector</c> in <c>Sources/SharedKVMemory.swift</c>.
/// </summary>
public sealed class FastBurstCycleDetector
{
    /// <summary>Runaway ceiling permitting up to 4 productive period-1 repeats (e.g. high-risk or any non-progressing step).</summary>
    public const int ProductivePeriod1Ceiling = 5;

    /// <summary>Runaway ceiling for strictly non-high-risk monotonically progressing period-1 repeats.</summary>
    public const int ProductiveNonHighRiskCeiling = 12;

    private const int MaxHistory = 8;

    private sealed class Entry
    {
        public required string Sig { get; init; }
        public required bool Progressed { get; init; }
        public required string WindowKey { get; init; }
        public required int AxDigest { get; init; }
        public byte[]? VisualSample { get; set; }
        public required bool IsHighRisk { get; init; }
    }

    private readonly object _lock = new();
    private readonly List<Entry> _entries = [];
    private string? _consecutiveProductiveSig;
    private string _consecutiveProductiveWindowKey = string.Empty;
    private int _consecutiveProductiveCount;

    /// <summary>Number of retained scoped visual rollback fingerprint buffers (0 when idle or scrubbed).</summary>
    public int RetainedVisualSampleCount
    {
        get
        {
            lock (_lock)
            {
                int count = 0;
                for (int i = 0; i < _entries.Count; i++)
                {
                    if (_entries[i].VisualSample is not null)
                    {
                        count++;
                    }
                }
                return count;
            }
        }
    }

    /// <summary>Clears recorded action history and all scoped visual samples.</summary>
    public void Reset()
    {
        lock (_lock)
        {
            for (int i = 0; i < _entries.Count; i++)
            {
                _entries[i].VisualSample = null;
            }
            _entries.Clear();
            _consecutiveProductiveSig = null;
            _consecutiveProductiveWindowKey = string.Empty;
            _consecutiveProductiveCount = 0;
        }
    }

    /// <summary>
    /// Computes a timer-filtered structural digest of an <see cref="AccessibilityContext"/>
    /// so live clocks never mask real state-reversion oscillations.
    /// </summary>
    public static int ComputeAxDigest(AccessibilityContext ax)
    {
        ArgumentNullException.ThrowIfNull(ax);
        var hash = new HashCode();
        hash.Add(ax.WindowTitle, StringComparer.Ordinal);
        hash.Add(ax.FocusedRole);
        int limit = Math.Min(48, ax.Items.Count);
        for (int i = 0; i < limit; i++)
        {
            AccessibilityItem item = ax.Items[i];
            string clean = TextRedaction.Trimmed(item.Label);
            if (clean.Length == 0 || AccessibilityReadout.LooksLikeTimer(clean))
            {
                continue;
            }
            hash.Add(item.Role);
            hash.Add(clean, StringComparer.Ordinal);
        }
        return hash.ToHashCode();
    }

    /// <summary>Computes a stable window key for cycle-reversion comparisons.</summary>
    public static string ComputeWindowKey(Observation frame)
    {
        ArgumentNullException.ThrowIfNull(frame);
        string fx = frame.Accessibility.FocusedFrame is ScreenRect r
            ? $"{(int)Math.Round(r.MinX)}x{(int)Math.Round(r.MinY)}"
            : "-";
        return $"{frame.ProcessId}|{frame.WindowId}|{frame.Accessibility.WindowTitle}|{frame.Accessibility.FocusedRole}|{fx}";
    }

    /// <summary>
    /// Records a dispatched action and returns the detected repeating cycle length (<c>1</c>, <c>2</c>, or <c>3</c>),
    /// or <c>0</c> if no stuck cycle is present.
    /// Scoped <paramref name="visualSample"/> fingerprints are scrubbed immediately on window switch;
    /// callers MUST pass <c>null</c> for vault, secure, password, or limited-sharing frames.
    /// </summary>
    public int Record(
        CoreAction action,
        bool progressed = false,
        string windowKey = "",
        int axDigest = 0,
        byte[]? visualSample = null,
        bool isHighRisk = false)
    {
        ArgumentNullException.ThrowIfNull(action);
        if (!action.HasEffect)
        {
            return 0;
        }

        string sig = ComputeSignature(action);

        lock (_lock)
        {
            // Security invariant: scrub all retained visual samples whenever windowKey changes.
            if (_entries.Count > 0 && !string.Equals(_entries[^1].WindowKey, windowKey, StringComparison.Ordinal))
            {
                for (int i = 0; i < _entries.Count; i++)
                {
                    _entries[i].VisualSample = null;
                }
            }

            byte[]? retainedSample = visualSample is { Length: > 0 } ? (byte[])visualSample.Clone() : null;

            if (string.Equals(sig, _consecutiveProductiveSig, StringComparison.Ordinal)
                && progressed
                && !isHighRisk
                && string.Equals(windowKey, _consecutiveProductiveWindowKey, StringComparison.Ordinal))
            {
                _consecutiveProductiveCount++;
            }
            else if (progressed && !isHighRisk)
            {
                _consecutiveProductiveSig = sig;
                _consecutiveProductiveWindowKey = windowKey;
                _consecutiveProductiveCount = 1;
            }
            else
            {
                _consecutiveProductiveSig = null;
                _consecutiveProductiveWindowKey = string.Empty;
                _consecutiveProductiveCount = 0;
            }

            _entries.Add(new Entry
            {
                Sig = sig,
                Progressed = progressed,
                WindowKey = windowKey,
                AxDigest = axDigest,
                VisualSample = retainedSample,
                IsHighRisk = isHighRisk,
            });
            if (_entries.Count > MaxHistory)
            {
                _entries.RemoveRange(0, _entries.Count - MaxHistory);
            }
            return DetectCycleLengthLocked();
        }
    }

    /// <summary>Inspects the recorded history for period 1..3 repeating action loops.</summary>
    public int DetectCycleLength()
    {
        lock (_lock)
        {
            return DetectCycleLengthLocked();
        }
    }

    private int DetectCycleLengthLocked()
    {
        int n = _entries.Count;
        if (n < 2)
        {
            return 0;
        }

        if (string.Equals(_entries[n - 1].Sig, _entries[n - 2].Sig, StringComparison.Ordinal))
        {
            // Rule 1A: 2 consecutive non-progressing repeats -> immediate cycle.
            if (!_entries[n - 1].Progressed && !_entries[n - 2].Progressed)
            {
                return 1;
            }

            // Rule 1B: 3 consecutive identical actions that strictly revert UI state after an
            // intermediate change (AX digest reversion OR zero-AX visual sample reversion < 0.015 / >= 0.015).
            if (n >= 3
                && string.Equals(_entries[n - 1].Sig, _entries[n - 3].Sig, StringComparison.Ordinal)
                && string.Equals(_entries[n - 1].WindowKey, _entries[n - 3].WindowKey, StringComparison.Ordinal))
            {
                bool axReverted = _entries[n - 1].WindowKey.Length > 0
                    && _entries[n - 1].AxDigest == _entries[n - 3].AxDigest
                    && (!string.Equals(_entries[n - 1].WindowKey, _entries[n - 2].WindowKey, StringComparison.Ordinal)
                        || _entries[n - 1].AxDigest != _entries[n - 2].AxDigest);

                bool visualReverted = false;
                if (_entries[n - 1].VisualSample is { Length: > 0 } s1
                    && _entries[n - 2].VisualSample is { Length: > 0 } s2
                    && _entries[n - 3].VisualSample is { Length: > 0 } s3
                    && s1.Length == s2.Length
                    && s1.Length == s3.Length)
                {
                    visualReverted = CoreFfiClient.Delta(s1, s3) < 0.015
                        && CoreFfiClient.Delta(s1, s2) >= 0.015;
                }

                if (axReverted || visualReverted)
                {
                    return 1;
                }
            }

            // Rule 1C: runaway ceiling — 5 for high-risk or any run containing !progressed;
            // 12 for strictly non-high-risk monotonically progressing runs (tracked independently of MaxHistory = 8).
            int sameRun = 1;
            bool anyUnprogressedOrHighRisk = !_entries[n - 1].Progressed || _entries[n - 1].IsHighRisk;
            for (int idx = n - 2; idx >= 0; idx--)
            {
                if (string.Equals(_entries[idx].Sig, _entries[n - 1].Sig, StringComparison.Ordinal))
                {
                    sameRun++;
                    if (!_entries[idx].Progressed || _entries[idx].IsHighRisk)
                    {
                        anyUnprogressedOrHighRisk = true;
                    }
                }
                else
                {
                    break;
                }
            }

            if (anyUnprogressedOrHighRisk)
            {
                if (sameRun >= ProductivePeriod1Ceiling)
                {
                    return 1;
                }
            }
            else
            {
                int effectiveRun = string.Equals(_consecutiveProductiveSig, _entries[n - 1].Sig, StringComparison.Ordinal)
                    ? Math.Max(sameRun, _consecutiveProductiveCount)
                    : sameRun;
                if (effectiveRun >= ProductiveNonHighRiskCeiling)
                {
                    return 1;
                }
            }
        }

        for (int period = 2; period <= 3; period++)
        {
            if (n < period * 2)
            {
                continue;
            }
            bool match = true;
            var distinct = new HashSet<string>(StringComparer.Ordinal);
            for (int k = 0; k < period; k++)
            {
                string r = _entries[n - period + k].Sig;
                string p = _entries[n - period * 2 + k].Sig;
                if (!string.Equals(r, p, StringComparison.Ordinal))
                {
                    match = false;
                    break;
                }
                distinct.Add(r);
            }
            if (!match || distinct.Count <= 1)
            {
                continue;
            }

            Entry recentEnd = _entries[n - 1];
            Entry priorEnd = _entries[n - 1 - period];
            bool hasState = recentEnd.WindowKey.Length > 0 && priorEnd.WindowKey.Length > 0;
            bool reverted = hasState
                && string.Equals(recentEnd.WindowKey, priorEnd.WindowKey, StringComparison.Ordinal)
                && recentEnd.AxDigest == priorEnd.AxDigest;
            if (!recentEnd.Progressed || !priorEnd.Progressed || reverted || !hasState)
            {
                return period;
            }
        }

        return 0;
    }

    /// <summary>Computes a bucketed canonical signature for an action.</summary>
    public static string ComputeSignature(CoreAction action)
    {
        ArgumentNullException.ThrowIfNull(action);
        switch (action.Kind)
        {
            case ActionKind.Click:
            case ActionKind.Move:
            case ActionKind.Scroll:
            {
                int bx = ((action.X ?? 0) / 20) * 20;
                int by = ((action.Y ?? 0) / 20) * 20;
                if (action.Kind == ActionKind.Click)
                {
                    string btn = (action.Button ?? "left").ToLowerInvariant();
                    int cnt = Math.Max(1, action.Count ?? 1);
                    return $"click:{btn}:{cnt}@{bx},{by}";
                }
                string dy = action.Kind == ActionKind.Scroll ? ((action.Dy ?? 0) >= 0 ? ":up" : ":dn") : string.Empty;
                return $"{action.Kind.ToString().ToLowerInvariant()}@{bx},{by}{dy}";
            }
            case ActionKind.ClickElement:
                return $"click_element#{action.Id ?? -1}";
            case ActionKind.Key:
                return "key:" + string.Join('+', (action.Keys ?? []).Select(k => k.ToUpperInvariant()));
            case ActionKind.Text:
                return "text:" + TextRedaction.TruncateCharacters(TextRedaction.Trimmed(action.Text), 24);
            case ActionKind.Activate:
                return "activate:" + TextRedaction.Trimmed(action.App).ToLowerInvariant();
            case ActionKind.Close:
                return $"close:{action.CloseTargetRaw ?? string.Empty}:{action.App ?? string.Empty}";
            case ActionKind.Shell:
                return "shell:" + TextRedaction.TruncateCharacters(TextRedaction.Trimmed(action.Command), 80);
            case ActionKind.Stroke when action.Points is { Count: > 0 } pts:
                return $"stroke:{pts.Count}:{pts[0].X},{pts[0].Y}->{pts[^1].X},{pts[^1].Y}";
            default:
                return action.Kind.ToString().ToLowerInvariant();
        }
    }
}
