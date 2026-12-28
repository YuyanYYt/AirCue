namespace AirCue.Core.Domain;

/// <summary>
/// User-facing execution or validation error mirroring macOS <c>DiveError</c>.
/// </summary>
public sealed class DiveError : Exception
{
    /// <summary>Initializes a new <see cref="DiveError"/> with a localized message.</summary>
    public DiveError(string message) : base(message)
    {
    }

    /// <summary>Initializes a new <see cref="DiveError"/> with a localized message and cause.</summary>
    public DiveError(string message, Exception innerException) : base(message, innerException)
    {
    }
}

/// <summary>
/// Error raised when a model response cannot be parsed or fails structural validation,
/// mirroring macOS <c>ModelFormatError</c>.
/// </summary>
public sealed class ModelFormatError : Exception
{
    /// <summary>Initializes a new <see cref="ModelFormatError"/> with a diagnostic description.</summary>
    public ModelFormatError(string description) : base(description)
    {
    }

    /// <summary>Initializes a new <see cref="ModelFormatError"/> with a description and inner cause.</summary>
    public ModelFormatError(string description, Exception innerException) : base(description, innerException)
    {
    }

    /// <summary>Diagnostic error description.</summary>
    public string Description => Message;
}

/// <summary>
/// Reason why a dispatch was aborted because the target control changed.
/// </summary>
public enum TargetMovedKind
{
    /// <summary>The target changed before input dispatch began.</summary>
    BeforeDispatch,

    /// <summary>The hit-tested accessibility node changed at dispatch time.</summary>
    HitChanged,
}

/// <summary>
/// Exception thrown when an accessibility or visual target moves prior to input dispatch,
/// mirroring macOS <c>TargetMoved</c>.
/// </summary>
public sealed class TargetMovedException : Exception
{
    /// <summary>Classification of the target change.</summary>
    public TargetMovedKind Kind { get; }

    /// <summary>Non-PII structural diagnostic string (never contains control labels or URLs).</summary>
    public string Diagnostic { get; }

    /// <summary>Initializes a target-moved exception.</summary>
    public TargetMovedException(TargetMovedKind kind, string? diagnostic = null)
        : base("控件已改变，本次没有派发点击。")
    {
        Kind = kind;
        Diagnostic = kind == TargetMovedKind.HitChanged && !string.IsNullOrEmpty(diagnostic)
            ? diagnostic
            : "target";
    }

    /// <summary>Creates a <see cref="TargetMovedKind.BeforeDispatch"/> exception.</summary>
    public static TargetMovedException BeforeDispatch() => new(TargetMovedKind.BeforeDispatch);

    /// <summary>Creates a <see cref="TargetMovedKind.HitChanged"/> exception.</summary>
    public static TargetMovedException HitChanged(string details) => new(TargetMovedKind.HitChanged, details);
}
