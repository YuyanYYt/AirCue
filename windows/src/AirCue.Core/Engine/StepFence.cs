using AirCue.Core.Domain;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Engine;

/// <summary>
/// Execution phase of a single-use <see cref="StepFence"/> authorization slot.
/// </summary>
public enum StepFencePhase
{
    /// <summary>No observation is currently tracked.</summary>
    Idle,

    /// <summary>Observation recorded; awaiting planner authorization.</summary>
    Waiting,

    /// <summary>Action authorized for the current step; awaiting dispatch consumption.</summary>
    Proposed,

    /// <summary>Action has been consumed and is currently executing.</summary>
    Executing,

    /// <summary>Action execution completed.</summary>
    Completed,
}

/// <summary>
/// Single-use per-(attempt, step, observation) authorization fence mirroring macOS
/// <c>StepFence</c> in <c>Sources/Domain.swift</c>.
/// Guarantees that a stale, cancelled, superseded, or replayed proposal can never dispatch input twice.
/// </summary>
public sealed class StepFence
{
    private readonly object _lock = new();
    private StepKey? _active;
    private CoreAction? _authorized;
    private StepFencePhase _phase = StepFencePhase.Idle;

    /// <summary>Currently active <see cref="StepKey"/>, or <c>null</c> when idle.</summary>
    public StepKey? ActiveKey
    {
        get
        {
            lock (_lock)
            {
                return _active;
            }
        }
    }

    /// <summary>Current phase of the fence state machine.</summary>
    public StepFencePhase CurrentPhase
    {
        get
        {
            lock (_lock)
            {
                return _phase;
            }
        }
    }

    /// <summary>Action currently authorized or executing for <see cref="ActiveKey"/>, if any.</summary>
    public CoreAction? AuthorizedAction
    {
        get
        {
            lock (_lock)
            {
                return _authorized;
            }
        }
    }

    /// <summary>
    /// Issues a fresh single-use <see cref="StepKey"/> for an observation and enters <see cref="StepFencePhase.Waiting"/>.
    /// Any prior step authorization is immediately superseded.
    /// </summary>
    public StepKey Observe(Guid attempt, int step, DateTimeOffset observedAt)
    {
        var key = StepKey.Create(attempt, step, observedAt);
        lock (_lock)
        {
            _active = key;
            _authorized = null;
            _phase = StepFencePhase.Waiting;
        }
        return key;
    }

    /// <summary>
    /// Authorizes <paramref name="action"/> for <paramref name="key"/>.
    /// Throws <see cref="OperationCanceledException"/> if cancelled or if the fence is stale.
    /// </summary>
    public void Authorize(CoreAction action, StepKey key, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(action);
        ct.ThrowIfCancellationRequested();
        lock (_lock)
        {
            if (_phase != StepFencePhase.Waiting || _active != key)
            {
                throw new OperationCanceledException("Step fence rejected stale or out-of-order authorization.", ct);
            }
            _authorized = action;
            _phase = StepFencePhase.Proposed;
        }
    }

    /// <summary>
    /// Consumes the single-use authorization for <paramref name="key"/> immediately before input dispatch.
    /// Calling this method twice for the same key always throws <see cref="OperationCanceledException"/>.
    /// </summary>
    public void Consume(StepKey key, CoreAction action, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(action);
        ct.ThrowIfCancellationRequested();
        lock (_lock)
        {
            if (_phase != StepFencePhase.Proposed || _active != key || _authorized is null)
            {
                throw new OperationCanceledException("Step fence rejected replayed, stale, or unauthorized dispatch.", ct);
            }
            _authorized = action;
            _phase = StepFencePhase.Executing;
        }
    }

    /// <summary>Marks <paramref name="key"/> completed if it is currently executing.</summary>
    public void Finish(StepKey key)
    {
        lock (_lock)
        {
            if (_phase == StepFencePhase.Executing && _active == key)
            {
                _phase = StepFencePhase.Completed;
            }
        }
    }

    /// <summary>Invalidates and clears the fence if it belongs to <paramref name="attempt"/>.</summary>
    public void Invalidate(Guid attempt)
    {
        lock (_lock)
        {
            if (_active?.Attempt == attempt)
            {
                _active = null;
                _authorized = null;
                _phase = StepFencePhase.Idle;
            }
        }
    }

    /// <summary>Unconditionally resets the fence to <see cref="StepFencePhase.Idle"/>.</summary>
    public void Reset()
    {
        lock (_lock)
        {
            _active = null;
            _authorized = null;
            _phase = StepFencePhase.Idle;
        }
    }
}
