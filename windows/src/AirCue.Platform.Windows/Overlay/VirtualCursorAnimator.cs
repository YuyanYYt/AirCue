using AirCue.Core.Domain;

namespace AirCue.Platform.Windows.Overlay;

/// <summary>Snapshot of a single expanding click-ripple animation.</summary>
public readonly record struct ClickRippleSnapshot(
    ScreenPoint Center,
    float RadiusDip,
    float Alpha);

/// <summary>Thread-safe snapshot of the animated virtual <c>AI</c> cursor.</summary>
public readonly record struct VirtualCursorState(
    ScreenPoint Position,
    float Opacity,
    bool IsVisible,
    bool IsPressed,
    string BadgeText);

/// <summary>
/// Smoothly animates the AirCue rounded dark-with-white-halo <c>AI</c> virtual cursor
/// and expanding click ripples. Reports <see cref="HasActiveAnimation"/> accurately so
/// the overlay host can sleep at 0% CPU when idle.
/// </summary>
public sealed class VirtualCursorAnimator
{
    private const int MaxActiveRipples = 6;
    private const double RippleDurationSeconds = 0.45;
    private const double SettleEpsilonPx = 0.35;
    private const float OpacityEpsilon = 0.01f;
    private const float RippleStartRadiusDip = 8f;
    private const float RippleEndRadiusDip = 44f;

    private readonly object _lock = new();
    private readonly List<ActiveRipple> _ripples = new(MaxActiveRipples);

    private ScreenPoint _currentPos = ScreenPoint.Zero;
    private ScreenPoint _targetPos = ScreenPoint.Zero;
    private float _currentOpacity;
    private float _targetOpacity;
    private bool _isPressed;
    private double _lastStepSeconds;
    private double _pressUntilSeconds;
    private string _badgeText = "AI";
    private bool _hasInitialPosition;

    /// <summary>Moves the virtual cursor smoothly toward <paramref name="targetGlobal"/>.</summary>
    public void MoveTo(ScreenPoint targetGlobal, double nowSeconds, bool makeVisible = true, bool instant = false)
    {
        if (!targetGlobal.IsFinite)
        {
            return;
        }

        lock (_lock)
        {
            _targetPos = targetGlobal;
            if (!_hasInitialPosition || instant)
            {
                _currentPos = targetGlobal;
                _hasInitialPosition = true;
            }

            if (makeVisible)
            {
                _targetOpacity = 1f;
            }

            if (_lastStepSeconds <= 0)
            {
                _lastStepSeconds = nowSeconds;
            }
        }
    }

    /// <summary>Sets target visibility of the virtual cursor (fades smoothly).</summary>
    public void SetVisible(bool visible, double nowSeconds)
    {
        lock (_lock)
        {
            _targetOpacity = visible ? 1f : 0f;
            if (_lastStepSeconds <= 0)
            {
                _lastStepSeconds = nowSeconds;
            }
        }
    }

    /// <summary>Updates the short label rendered inside the cursor pill (default <c>"AI"</c>).</summary>
    public void SetBadgeText(string badgeText)
    {
        lock (_lock)
        {
            _badgeText = string.IsNullOrWhiteSpace(badgeText) ? "AI" : badgeText.Trim();
        }
    }

    /// <summary>Triggers an expanding click ripple at <paramref name="pointGlobal"/> and brief press bounce.</summary>
    public void TriggerClickRipple(ScreenPoint pointGlobal, double nowSeconds)
    {
        if (!pointGlobal.IsFinite)
        {
            return;
        }

        lock (_lock)
        {
            if (!_hasInitialPosition)
            {
                _currentPos = pointGlobal;
                _hasInitialPosition = true;
            }
            _targetPos = pointGlobal;
            _targetOpacity = 1f;
            _isPressed = true;
            _pressUntilSeconds = nowSeconds + 0.16;

            if (_ripples.Count >= MaxActiveRipples)
            {
                _ripples.RemoveAt(0);
            }
            _ripples.Add(new ActiveRipple(pointGlobal, nowSeconds));

            if (_lastStepSeconds <= 0)
            {
                _lastStepSeconds = nowSeconds;
            }
        }
    }

    /// <summary>Clears active ripples and hides the cursor immediately.</summary>
    public void Reset()
    {
        lock (_lock)
        {
            _ripples.Clear();
            _currentOpacity = 0f;
            _targetOpacity = 0f;
            _isPressed = false;
            _pressUntilSeconds = 0;
        }
    }

    /// <summary>True when the virtual cursor currently has non-trivial opacity (read-only, non-mutating).</summary>
    public bool IsVisible
    {
        get
        {
            lock (_lock)
            {
                return _currentOpacity > 0.01f;
            }
        }
    }

    /// <summary>Returns <c>true</c> if position easing, opacity fading, press bounce, or ripples are active.</summary>
    public bool HasActiveAnimation(double nowSeconds)
    {
        lock (_lock)
        {
            PruneRipplesLocked(nowSeconds);
            if (_ripples.Count > 0 || _isPressed)
            {
                return true;
            }

            if (Math.Abs(_targetOpacity - _currentOpacity) > OpacityEpsilon)
            {
                return true;
            }

            return _currentPos.DistanceTo(_targetPos) > SettleEpsilonPx;
        }
    }

    /// <summary>
    /// Advances animations to <paramref name="nowSeconds"/>, writes active ripples into
    /// <paramref name="rippleBuffer"/> (zero allocations), and returns the current cursor snapshot.
    /// </summary>
    public VirtualCursorState Advance(
        double nowSeconds,
        Span<ClickRippleSnapshot> rippleBuffer,
        out int rippleCount,
        out bool stillAnimating)
    {
        lock (_lock)
        {
            double dt = _lastStepSeconds > 0 ? Math.Clamp(nowSeconds - _lastStepSeconds, 0.0, 0.1) : 1.0 / 60.0;
            _lastStepSeconds = nowSeconds;

            // Critically damped feel for responsive yet smooth cursor gliding.
            double posAlpha = 1.0 - Math.Exp(-18.0 * dt);
            double dx = _targetPos.X - _currentPos.X;
            double dy = _targetPos.Y - _currentPos.Y;
            if (Math.Sqrt(dx * dx + dy * dy) <= SettleEpsilonPx)
            {
                _currentPos = _targetPos;
            }
            else
            {
                _currentPos = new ScreenPoint(_currentPos.X + dx * posAlpha, _currentPos.Y + dy * posAlpha);
            }

            float opacityAlpha = (float)(1.0 - Math.Exp(-12.0 * dt));
            float diffOpacity = _targetOpacity - _currentOpacity;
            if (Math.Abs(diffOpacity) <= OpacityEpsilon)
            {
                _currentOpacity = _targetOpacity;
            }
            else
            {
                _currentOpacity += diffOpacity * opacityAlpha;
            }

            if (_isPressed && nowSeconds >= _pressUntilSeconds)
            {
                _isPressed = false;
            }

            PruneRipplesLocked(nowSeconds);
            rippleCount = Math.Min(_ripples.Count, rippleBuffer.Length);
            for (int i = 0; i < rippleCount; i++)
            {
                var r = _ripples[i];
                double t = Math.Clamp((nowSeconds - r.StartSeconds) / RippleDurationSeconds, 0.0, 1.0);
                double eased = 1.0 - Math.Pow(1.0 - t, 3.0);
                float radius = (float)(RippleStartRadiusDip + (RippleEndRadiusDip - RippleStartRadiusDip) * eased);
                float alpha = (float)((1.0 - t) * 0.85);
                rippleBuffer[i] = new ClickRippleSnapshot(r.Center, radius, alpha);
            }

            stillAnimating = _ripples.Count > 0
                             || _isPressed
                             || Math.Abs(_targetOpacity - _currentOpacity) > OpacityEpsilon
                             || _currentPos.DistanceTo(_targetPos) > SettleEpsilonPx;

            return new VirtualCursorState(
                Position: _currentPos,
                Opacity: _currentOpacity,
                IsVisible: _currentOpacity > 0.01f,
                IsPressed: _isPressed,
                BadgeText: _badgeText);
        }
    }

    private void PruneRipplesLocked(double nowSeconds)
    {
        for (int i = _ripples.Count - 1; i >= 0; i--)
        {
            if (nowSeconds - _ripples[i].StartSeconds >= RippleDurationSeconds)
            {
                _ripples.RemoveAt(i);
            }
        }
    }

    private readonly record struct ActiveRipple(ScreenPoint Center, double StartSeconds);
}
