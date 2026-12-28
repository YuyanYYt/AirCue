using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Live;

/// <summary>Raised when a drag or hold gesture is interrupted by a pause or new voice turn.</summary>
public sealed class InterruptedDragException : Exception
{
    /// <summary>Initializes a new <see cref="InterruptedDragException"/>.</summary>
    public InterruptedDragException() : base("拖动操作被新语音或暂停中断。")
    {
    }
}

/// <summary>
/// Per-job side-effect gate mirroring macOS <c>LiveDispatchGate</c>.
/// Only mutations wait here; network reads, planning, and audio capture remain live
/// while incoming speech is decoded.
/// </summary>
public sealed class LiveDispatchGate
{
    private static readonly AsyncLocal<LiveDispatchGate?> Ambient = new();

    private enum GateState
    {
        Open,
        Paused,
        Cancelled,
    }

    private readonly object _gate = new();
    private readonly Dictionary<Guid, TaskCompletionSource<bool>> _waiters = [];
    private bool _hardPaused;
    private bool _softPaused;
    private bool _cancelled;
    private ulong _revision;

    /// <summary>Ambient gate scoped to the current async execution flow.</summary>
    public static LiveDispatchGate? Current
    {
        get => Ambient.Value;
        set => Ambient.Value = value;
    }

    /// <summary>Monotonic pause revision counter incremented on every open → paused transition.</summary>
    public ulong Generation
    {
        get { lock (_gate) return _revision; }
    }

    /// <summary>True when currently paused (hard or soft) awaiting utterance resolution.</summary>
    public bool IsPaused
    {
        get { lock (_gate) return !_cancelled && (_hardPaused || _softPaused); }
    }

    /// <summary>True when currently soft-paused without bumping <see cref="Generation"/>.</summary>
    public bool IsSoftPaused
    {
        get { lock (_gate) return !_cancelled && _softPaused; }
    }

    /// <summary>True when the ambient flow is open and permitted to commit mutations.</summary>
    public static bool MayCommit
    {
        get
        {
            LiveDispatchGate? gate = Current;
            return gate is null || gate.IsOpen;
        }
    }

    /// <summary>True when this gate instance is open and permitted to commit mutations.</summary>
    public bool IsOpen
    {
        get { lock (_gate) return !_cancelled && !_hardPaused && !_softPaused; }
    }

    /// <summary>Throws if cancelled or if the ambient gate is not open.</summary>
    public static void CheckCommit(CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        if (!MayCommit)
        {
            throw TargetMovedException.BeforeDispatch();
        }
    }

    /// <summary>
    /// Ensures a drag/hold gesture has not been invalidated by cancellation, pause,
    /// or even a brief pause-and-resume cycle since <paramref name="sinceGeneration"/>.
    /// </summary>
    public static void CheckDrag(ulong? sinceGeneration, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        LiveDispatchGate? gate = Current;
        if (gate is null)
        {
            return;
        }

        bool ok;
        lock (gate._gate)
        {
            ok = !gate._cancelled && !gate._hardPaused && !gate._softPaused
                && (!sinceGeneration.HasValue || gate._revision == sinceGeneration.Value);
        }
        if (!ok)
        {
            throw new InterruptedDragException();
        }
    }

    /// <summary>
    /// Sleeps in ≤12ms slices while enforcing drag/hold continuity against <see cref="Current"/>.
    /// </summary>
    public static async Task HoldAsync(
        int milliseconds,
        INanoClock? clock = null,
        CancellationToken ct = default)
    {
        INanoClock effective = clock ?? SystemNanoClock.Shared;
        LiveDispatchGate? gate = Current;
        if (gate is null)
        {
            await effective.DelayAsync(TimeSpan.FromMilliseconds(Math.Max(0, milliseconds)), ct).ConfigureAwait(false);
            return;
        }

        ulong generation = gate.Generation;
        long deadlineNs = effective.NowUptimeNs + Math.Max(0, milliseconds) * 1_000_000L;
        do
        {
            CheckDrag(generation, ct);
            long remainingMs = (deadlineNs - effective.NowUptimeNs) / 1_000_000L;
            if (remainingMs <= 0)
            {
                break;
            }
            int sliceMs = (int)Math.Min(12L, remainingMs);
            await effective.DelayAsync(TimeSpan.FromMilliseconds(sliceMs), ct).ConfigureAwait(false);
        }
        while (effective.NowUptimeNs < deadlineNs);

        CheckDrag(generation, ct);
    }

    /// <summary>Transitions Open → HardPaused and bumps <see cref="Generation"/>.</summary>
    public bool Pause()
    {
        lock (_gate)
        {
            if (_cancelled || _hardPaused)
            {
                return false;
            }
            _softPaused = false;
            _hardPaused = true;
            _revision++;
            return true;
        }
    }

    /// <summary>
    /// Transitions Open → SoftPaused WITHOUT bumping <see cref="Generation"/> so low-risk
    /// additive speech can resume seamlessly without invalidating pre-planned work.
    /// Returns the gate generation bound to this soft-pause session.
    /// </summary>
    public ulong PauseSoft()
    {
        lock (_gate)
        {
            if (!_cancelled && !_hardPaused && !_softPaused)
            {
                _softPaused = true;
            }
            return _revision;
        }
    }

    /// <summary>
    /// Clears ONLY <see cref="IsSoftPaused"/> when <paramref name="expectedGeneration"/> matches
    /// the current <see cref="Generation"/>; never clears a hard pause or cancellation.
    /// </summary>
    public void ResumeSoftPause(ulong expectedGeneration)
    {
        List<TaskCompletionSource<bool>> waiting;
        lock (_gate)
        {
            if (_cancelled || !_softPaused || _revision != expectedGeneration)
            {
                return;
            }
            _softPaused = false;
            if (_hardPaused)
            {
                return;
            }
            waiting = [.. _waiters.Values];
            _waiters.Clear();
        }
        foreach (TaskCompletionSource<bool> waiter in waiting)
        {
            waiter.TrySetResult(true);
        }
    }

    /// <summary>
    /// Promotes a soft pause (or open gate) to a hard pause AND bumps <see cref="Generation"/>
    /// so stale pre-planned actions and batches are strictly discarded.
    /// </summary>
    public void EscalateSoftPauseToHardInvalidation()
    {
        lock (_gate)
        {
            if (_cancelled || _hardPaused)
            {
                return;
            }
            _softPaused = false;
            _hardPaused = true;
            _revision++;
        }
    }

    /// <summary>Resumes all parked waiters (clears both hard and soft pause).</summary>
    public void Resume() => Settle(GateState.Open);

    /// <summary>Permanently cancels the gate and faults all parked waiters with cancellation.</summary>
    public void Cancel() => Settle(GateState.Cancelled);

    /// <summary>
    /// Waits without timers until the gate opens or is cancelled.
    /// Returns <c>true</c> if execution actually suspended.
    /// </summary>
    public async Task<bool> WaitAsync(CancellationToken ct = default)
    {
        bool suspended = false;
        while (true)
        {
            ct.ThrowIfCancellationRequested();
            TaskCompletionSource<bool>? tcs = null;
            Guid id = Guid.Empty;
            lock (_gate)
            {
                if (_cancelled)
                {
                    throw new OperationCanceledException(ct);
                }
                if (!_hardPaused && !_softPaused)
                {
                    return suspended;
                }
                suspended = true;
                id = Guid.NewGuid();
                tcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                _waiters[id] = tcs;
            }

            using CancellationTokenRegistration reg = ct.Register(() =>
            {
                TaskCompletionSource<bool>? removed;
                lock (_gate)
                {
                    _waiters.Remove(id, out removed);
                }
                removed?.TrySetCanceled(ct);
            });

            await tcs!.Task.ConfigureAwait(false);
        }
    }

    /// <summary>
    /// Awaits gate clearance before starting input (never between mouse-down and mouse-up)
    /// and re-validates focus/protection via caller-supplied callbacks if paused or superseded.
    /// </summary>
    public static async Task BeforeInputAsync(
        Observation? frame = null,
        ScreenPoint? point = null,
        ulong? sinceGeneration = null,
        Func<Observation, ScreenPoint?, CancellationToken, ValueTask<bool>>? verifyTargetAndProtection = null,
        CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        LiveDispatchGate? gate = Current;
        if (gate is null)
        {
            return;
        }

        bool waited = await gate.WaitAsync(ct).ConfigureAwait(false);
        if (!waited && (!sinceGeneration.HasValue || sinceGeneration.Value == gate.Generation))
        {
            return;
        }

        if (frame is not null)
        {
            if (frame.Accessibility.Secure)
            {
                throw new DiveError("当前输入受到保护，未继续操作。");
            }
            if (verifyTargetAndProtection is not null)
            {
                bool safe = await verifyTargetAndProtection(frame, point, ct).ConfigureAwait(false);
                if (!safe)
                {
                    throw new DiveError("当前窗口或输入焦点已改变，未继续操作。");
                }
            }
        }

        await gate.WaitAsync(ct).ConfigureAwait(false);
    }

    private void Settle(GateState next)
    {
        List<TaskCompletionSource<bool>> waiting;
        lock (_gate)
        {
            if (_cancelled)
            {
                return;
            }
            if (next == GateState.Cancelled)
            {
                _cancelled = true;
                _hardPaused = false;
                _softPaused = false;
                _revision++;
            }
            else if (next == GateState.Open)
            {
                _hardPaused = false;
                _softPaused = false;
            }
            waiting = [.. _waiters.Values];
            _waiters.Clear();
        }

        foreach (TaskCompletionSource<bool> waiter in waiting)
        {
            if (next == GateState.Cancelled)
            {
                waiter.TrySetCanceled();
            }
            else
            {
                waiter.TrySetResult(true);
            }
        }
    }
}
