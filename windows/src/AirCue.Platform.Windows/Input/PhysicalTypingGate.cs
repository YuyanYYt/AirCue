using AirCue.Core.Interfaces;

namespace AirCue.Platform.Windows.Input;

/// <summary>
/// Lock-free tracker for physical HID activity timestamps and self-injected synthetic input,
/// driving the 1.25-second physical typing holdoff gate for audio intake and dispatch guards.
/// </summary>
public sealed class PhysicalTypingGate
{
    private readonly INanoClock _clock;
    private readonly long _holdoffNs;
    private long _lastPhysicalKeyDownNs = long.MinValue;
    private long _lastPhysicalPointerEventNs = long.MinValue;
    private long _lastSyntheticInputNs = long.MinValue;
    private long _lastPhysicalInputNs = long.MinValue;

    /// <summary>Default physical typing holdoff window (1.25 seconds).</summary>
    public const double DefaultHoldoffSeconds = IAudioCaptureAndGuard.DefaultTypingHoldoffSeconds;

    /// <summary>Initializes a new typing gate with an optional holdoff window and monotonic clock.</summary>
    /// <param name="holdoffSeconds">Holdoff duration in seconds (defaults to 1.25s).</param>
    /// <param name="clock">Injectable monotonic clock (defaults to <see cref="SystemNanoClock.Shared"/>).</param>
    public PhysicalTypingGate(double holdoffSeconds = DefaultHoldoffSeconds, INanoClock? clock = null)
    {
        if (!double.IsFinite(holdoffSeconds) || holdoffSeconds < 0.0)
        {
            throw new ArgumentOutOfRangeException(nameof(holdoffSeconds), "Holdoff seconds must be finite and non-negative.");
        }

        _clock = clock ?? SystemNanoClock.Shared;
        HoldoffSeconds = holdoffSeconds;
        _holdoffNs = (long)Math.Round(holdoffSeconds * 1_000_000_000.0, MidpointRounding.AwayFromZero);
    }

    /// <summary>Configured holdoff window in seconds.</summary>
    public double HoldoffSeconds { get; }

    /// <summary>Elapsed seconds since the last physical (non-injected) keyboard down event.</summary>
    public double SecondsSinceLastPhysicalKeyDown => ElapsedSeconds(Interlocked.Read(ref _lastPhysicalKeyDownNs));

    /// <summary>Elapsed seconds since the last physical (non-injected) pointer event.</summary>
    public double SecondsSinceLastPhysicalPointerEvent => ElapsedSeconds(Interlocked.Read(ref _lastPhysicalPointerEventNs));

    /// <summary>Elapsed seconds since the last self-injected synthetic input event, or <c>null</c> if none.</summary>
    public double? SecondsSinceLastSyntheticInput
    {
        get
        {
            long ts = Interlocked.Read(ref _lastSyntheticInputNs);
            return ts == long.MinValue ? null : ElapsedSeconds(ts);
        }
    }

    /// <summary>Monotonic nanosecond timestamp of the latest physical HID event, or <c>null</c> if none.</summary>
    public long? LastPhysicalInputUptimeNs
    {
        get
        {
            long ts = Interlocked.Read(ref _lastPhysicalInputNs);
            return ts == long.MinValue ? null : ts;
        }
    }

    /// <summary>True when physical typing occurred within <see cref="HoldoffSeconds"/>.</summary>
    public bool IsGateActive => IsTypingBlocked();

    /// <summary>Records a verified physical (non-injected, non-sentinel) key-down event.</summary>
    public void RecordPhysicalKeyDown(long uptimeNs)
    {
        UpdateMax(ref _lastPhysicalKeyDownNs, uptimeNs);
        UpdateMax(ref _lastPhysicalInputNs, uptimeNs);
    }

    /// <summary>Records a verified physical (non-injected, non-sentinel) pointer event.</summary>
    public void RecordPhysicalPointerEvent(long uptimeNs)
    {
        UpdateMax(ref _lastPhysicalPointerEventNs, uptimeNs);
        UpdateMax(ref _lastPhysicalInputNs, uptimeNs);
    }

    /// <summary>Records a self-injected synthetic input timestamp.</summary>
    public void RecordSyntheticInput(long uptimeNs)
    {
        UpdateMax(ref _lastSyntheticInputNs, uptimeNs);
    }

    /// <summary>Returns <c>true</c> if physical typing holdoff is currently active.</summary>
    public bool IsTypingBlocked(long? nowUptimeNs = null)
    {
        long last = Interlocked.Read(ref _lastPhysicalKeyDownNs);
        if (last == long.MinValue)
        {
            return false;
        }

        long now = nowUptimeNs ?? _clock.NowUptimeNs;
        long delta = now - last;
        return delta >= 0 && delta < _holdoffNs;
    }

    /// <summary>Returns the remaining holdoff duration, or <see cref="TimeSpan.Zero"/> when clear.</summary>
    public TimeSpan GetRemainingHoldoff(long? nowUptimeNs = null)
    {
        long last = Interlocked.Read(ref _lastPhysicalKeyDownNs);
        if (last == long.MinValue)
        {
            return TimeSpan.Zero;
        }

        long now = nowUptimeNs ?? _clock.NowUptimeNs;
        long remainingNs = _holdoffNs - Math.Max(0L, now - last);
        return remainingNs <= 0 ? TimeSpan.Zero : TimeSpan.FromTicks(remainingNs / 100L);
    }

    /// <summary>Clears all recorded timestamps.</summary>
    public void Reset()
    {
        Interlocked.Exchange(ref _lastPhysicalKeyDownNs, long.MinValue);
        Interlocked.Exchange(ref _lastPhysicalPointerEventNs, long.MinValue);
        Interlocked.Exchange(ref _lastSyntheticInputNs, long.MinValue);
        Interlocked.Exchange(ref _lastPhysicalInputNs, long.MinValue);
    }

    private double ElapsedSeconds(long timestampNs)
    {
        if (timestampNs == long.MinValue)
        {
            return double.PositiveInfinity;
        }

        long deltaNs = Math.Max(0L, _clock.NowUptimeNs - timestampNs);
        return deltaNs / 1_000_000_000.0;
    }

    private static void UpdateMax(ref long location, long newValue)
    {
        while (true)
        {
            long current = Interlocked.Read(ref location);
            if (current != long.MinValue && newValue <= current)
            {
                return;
            }
            if (Interlocked.CompareExchange(ref location, newValue, current) == current)
            {
                return;
            }
        }
    }
}
