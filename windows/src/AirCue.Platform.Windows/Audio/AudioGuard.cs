using AirCue.Core.Interfaces;
using AirCue.Platform.Windows.Input;

namespace AirCue.Platform.Windows.Audio;

/// <summary>
/// Evaluates microphone intake suppression based on lock/secure-desktop state and the 1.25-second
/// physical typing holdoff gate, and dispatches synchronous audio purge hooks (e.g. from
/// <c>VoiceOnsetTimeline.reset()</c> or lock-screen transitions).
/// </summary>
public sealed class AudioGuard
{
    private readonly PhysicalTypingGate _typingGate;
    private readonly Func<bool> _isSecureOrLocked;
    private readonly global::System.Action? _onPurge;
    private readonly Lock _stateLock = new();
    private AudioIntakeSuppressionReason _lastReason = AudioIntakeSuppressionReason.None;

    /// <summary>Raised whenever suppression transitions to a new <see cref="AudioIntakeSuppressionReason"/>.</summary>
    public event Action<AudioIntakeSuppressionReason>? SuppressionChanged;

    /// <summary>Initializes a new audio intake guard.</summary>
    /// <param name="typingGate">Shared physical typing gate (1.25s default holdoff).</param>
    /// <param name="isSecureOrLocked">Fail-closed predicate returning <c>true</c> when locked or on a secure desktop.</param>
    /// <param name="onPurge">Optional synchronous audio buffer purge callback.</param>
    public AudioGuard(
        PhysicalTypingGate typingGate,
        Func<bool>? isSecureOrLocked = null,
        global::System.Action? onPurge = null)
    {
        ArgumentNullException.ThrowIfNull(typingGate);
        _typingGate = typingGate;
        _isSecureOrLocked = isSecureOrLocked ?? (static () => false);
        _onPurge = onPurge;
    }

    /// <summary>Most recently observed suppression reason.</summary>
    public AudioIntakeSuppressionReason CurrentReason
    {
        get
        {
            lock (_stateLock)
            {
                return _lastReason;
            }
        }
    }

    /// <summary>
    /// Evaluates whether microphone audio should be suppressed right now.
    /// Lock screen / secure desktop always suppresses intake; active speech bypasses
    /// physical-typing holdoff so urgent barge-in remains responsive.
    /// </summary>
    public AudioIntakeSuppressionReason EvaluateSuppression(bool speechActive)
    {
        AudioIntakeSuppressionReason next;
        if (_isSecureOrLocked())
        {
            next = AudioIntakeSuppressionReason.ScreenLocked;
        }
        else if (!speechActive && _typingGate.IsTypingBlocked())
        {
            next = AudioIntakeSuppressionReason.PhysicalTyping;
        }
        else
        {
            next = AudioIntakeSuppressionReason.None;
        }

        bool changed = false;
        lock (_stateLock)
        {
            if (next != _lastReason)
            {
                _lastReason = next;
                changed = true;
            }
        }

        if (changed)
        {
            if (next == AudioIntakeSuppressionReason.ScreenLocked)
            {
                _onPurge?.Invoke();
            }
            SuppressionChanged?.Invoke(next);
        }

        return next;
    }

    /// <summary>Forces an immediate synchronous purge of downstream buffered audio.</summary>
    public void TriggerPurge()
    {
        _onPurge?.Invoke();
    }
}
