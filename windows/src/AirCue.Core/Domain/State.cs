using System.Security.Cryptography;
using System.Text;

namespace AirCue.Core.Domain;

/// <summary>Visual caret detection event classification mirroring <c>VisualCaretResult.Kind</c>.</summary>
public enum VisualCaretKind
{
    /// <summary>Insertion caret newly appeared after focus action.</summary>
    Appeared,
    /// <summary>Insertion caret blinked in place inside the editor band.</summary>
    Blinked,
}

/// <summary>
/// Combined visual caret and localized interior edit-state observation mirroring
/// <c>VisualCaretResult</c> and <c>LocalEditStateResult</c> in <c>Sources/VisualCaretDetector.swift</c>.
/// </summary>
public sealed record VisualCaretState(
    bool HasCaret,
    VisualCaretKind? Kind,
    ScreenPoint? PointGlobal,
    ScreenRect? ClampedEditorBand,
    double Confidence,
    long ObservedUptimeNs,
    bool IsActiveEditState = false,
    double LocalChangedRatio = 0.0)
{
    /// <summary>Default empty state indicating no verified caret.</summary>
    public static VisualCaretState None(long uptimeNs = 0) =>
        new(false, null, null, null, 0.0, uptimeNs);
}

/// <summary>
/// Tolerant 32×12 quantized luma fingerprint of a window's chat/title header region,
/// mirroring <c>HeaderVisualFingerprint</c> in <c>Sources/VisualCaretDetector.swift</c>.
/// </summary>
public sealed record HeaderVisualFingerprint(
    int Width,
    int Height,
    byte[] Luma,
    ScreenRect SampleRect)
{
    /// <summary>Compares two header fingerprints to catch recipient or tab switches.</summary>
    public bool Matches(
        HeaderVisualFingerprint other,
        double maxMeanDiff = 9.0,
        double maxChangedRatio = 0.14)
    {
        if (Width != other.Width || Height != other.Height || Luma.Length != other.Luma.Length || Luma.Length == 0)
        {
            return false;
        }

        int count = Luma.Length;
        const int cellDiffThreshold = 18;
        int diffSum = 0;
        int changedCells = 0;
        int selfBg = MedianLuma(Luma);
        int otherBg = MedianLuma(other.Luma);
        int fgCount = 0;
        int fgDiffSum = 0;
        int fgChangedCells = 0;

        for (int i = 0; i < count; i++)
        {
            int a = Luma[i];
            int b = other.Luma[i];
            int d = Math.Abs(a - b);
            diffSum += d;
            if (d >= cellDiffThreshold)
            {
                changedCells++;
            }
            if (Math.Abs(a - selfBg) >= 14 || Math.Abs(b - otherBg) >= 14)
            {
                fgCount++;
                fgDiffSum += d;
                if (d >= cellDiffThreshold)
                {
                    fgChangedCells++;
                }
            }
        }

        double meanDiff = (double)diffSum / count;
        double changedRatio = (double)changedCells / count;
        if (meanDiff > maxMeanDiff || changedRatio > maxChangedRatio)
        {
            return false;
        }

        if (fgCount >= 3 && fgChangedCells >= 3)
        {
            double fgMeanDiff = (double)fgDiffSum / fgCount;
            double fgChangedRatio = (double)fgChangedCells / fgCount;
            if (fgMeanDiff > maxMeanDiff * 2.2 && fgChangedRatio > 0.35)
            {
                return false;
            }
        }

        return true;
    }

    private static int MedianLuma(byte[] values)
    {
        if (values.Length == 0) return 0;
        var sorted = (byte[])values.Clone();
        Array.Sort(sorted);
        return sorted[sorted.Length / 2];
    }
}

/// <summary>
/// Deduplication and draft-verification entry in the send-attempt ledger,
/// mirroring <c>SendAttemptLedger.Record</c> and <c>R2DraftState</c> in <c>Sources/Session.swift</c>.
/// </summary>
public sealed record TurnLedgerEntry(
    Guid LogicalTaskId,
    int ProcessId,
    long WindowId,
    string ScopeKey,
    string Summary,
    string PendingDraft,
    bool EchoVerified,
    bool Sent,
    DateTimeOffset CreatedAt,
    DateTimeOffset ExpiresAt,
    int StepTyped = 0,
    int? ObservedPostDraftStep = null,
    HeaderVisualFingerprint? HeaderFingerprint = null)
{
    /// <summary>Default TTL for duplicate-send prevention (90 seconds).</summary>
    public static readonly TimeSpan DefaultTtl = TimeSpan.FromSeconds(90);

    /// <summary>Builds a deterministic scope key hashing draft text with SHA-256 so plaintext drafts never persist in scope keys.</summary>
    public static string BuildScopeKey(int pid, string windowTitle, string text)
    {
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(text ?? string.Empty));
        string digest = Convert.ToHexString(hash).ToLowerInvariant();
        return $"{pid}|{windowTitle}|{digest}";
    }

    /// <summary>True when this entry has expired at <paramref name="now"/>.</summary>
    public bool IsExpired(DateTimeOffset now) => now >= ExpiresAt;

    /// <summary>True when sending is still blocked pending draft echo verification or a post-draft observation.</summary>
    public bool BlocksSend => !EchoVerified || ObservedPostDraftStep is null;
}

/// <summary>High-level execution loop phase tracked in <see cref="ProgressState"/>.</summary>
public enum ProgressPhase
{
    /// <summary>No active run.</summary>
    Idle,
    /// <summary>Capturing window frame and accessibility tree.</summary>
    Observing,
    /// <summary>Waiting for planner proposal.</summary>
    Planning,
    /// <summary>Running Rust core review and local guards.</summary>
    Authorizing,
    /// <summary>Dispatching input or shell command.</summary>
    Dispatching,
    /// <summary>Collecting post-action visual/AX feedback.</summary>
    Verifying,
    /// <summary>Intercepted a stagnant repeat click.</summary>
    BlockedRepeat,
    /// <summary>Escalating to stronger planner model.</summary>
    Escalating,
    /// <summary>Paused awaiting user input or confirmation.</summary>
    Paused,
    /// <summary>Completed successfully.</summary>
    Completed,
    /// <summary>Terminated with failure.</summary>
    Failed,
}

/// <summary>Classification returned by <c>ProgressGuard</c> when blocking repeat clicks.</summary>
public enum BlockedRepeatVerdictKind
{
    /// <summary>First interception at a stagnant point.</summary>
    FirstIntercept,
    /// <summary>Repeated interception at the same stagnant point.</summary>
    RepeatedIntercept,
    /// <summary>A↔B ping-pong oscillation detected.</summary>
    PingPongDetected,
    /// <summary>Consecutive retry budget exhausted.</summary>
    Exhausted,
}

/// <summary>Verdict emitted when a stagnant repeat click is intercepted.</summary>
public readonly record struct BlockedRepeatVerdict(
    BlockedRepeatVerdictKind Kind,
    int ActualClicks,
    int BlockedRepeats);

/// <summary>
/// Immutable snapshot of <c>ProgressGuard</c> loop state for UI telemetry and testing.
/// </summary>
public sealed record ProgressState(
    ProgressPhase Phase,
    int Step,
    int IneffectiveCount,
    int SameActionCount,
    int ConsecutiveSameRun,
    int ActualClickCount,
    int BlockedRepeatCount,
    int ConsecutiveBlockedRepeats,
    int InteractionStateRevision,
    string? DeadZoneSummary = null,
    string? LastError = null,
    long UpdatedUptimeNs = 0)
{
    /// <summary>Initial idle progress state.</summary>
    public static ProgressState Initial => new(
        ProgressPhase.Idle, 0, 0, 0, 0, 0, 0, 0, 0);
}

/// <summary>
/// Single-use per-(attempt, step, observation) token mirroring <c>StepKey</c> in <c>Sources/Domain.swift</c>.
/// </summary>
public readonly record struct StepKey(
    Guid Attempt,
    int Step,
    Guid Token,
    DateTimeOffset ObservedAt)
{
    /// <summary>Issues a fresh unique step key.</summary>
    public static StepKey Create(Guid attempt, int step, DateTimeOffset observedAt) =>
        new(attempt, step, Guid.NewGuid(), observedAt);
}

/// <summary>Persisted run lifecycle state mirroring <c>RunState</c> in <c>Sources/Store.swift</c>.</summary>
public enum RunState
{
    /// <summary>Run is currently executing.</summary>
    Running,
    /// <summary>Run completed.</summary>
    Completed,
    /// <summary>Run stopped by user.</summary>
    Stopped,
    /// <summary>Run failed.</summary>
    Failed,
    /// <summary>Run paused waiting for user reply.</summary>
    Question,
}

/// <summary>Persisted execution history row mirroring <c>RunRecord</c>.</summary>
public sealed record RunRecord(
    string Id,
    string Goal,
    string Model,
    string App,
    DateTimeOffset Time,
    RunState State,
    string Result,
    string Note);

/// <summary>Persisted task row mirroring <c>TaskRecord</c>.</summary>
public sealed record TaskRecord(
    string Id,
    string RunId,
    string Title,
    RunState State,
    int Priority,
    DateTimeOffset Created);

/// <summary>Persisted working note row mirroring <c>NoteRecord</c>.</summary>
public sealed record NoteRecord(
    string Id,
    string? TaskId,
    string Path,
    string Contents,
    DateTimeOffset Touched);

/// <summary>Persisted realtime session reservation mirroring <c>RTCReservationRecord</c>.</summary>
public sealed record RtcReservationRecord(
    string Id,
    int ProcessId,
    string Endpoint,
    string Model,
    DateTimeOffset Created);

/// <summary>UI timeline trace item mirroring <c>Trace</c> in <c>Sources/Store.swift</c>.</summary>
public sealed record TraceEntry(
    Guid Id,
    string Text,
    string Detail,
    string Symbol,
    int ElapsedMs);
