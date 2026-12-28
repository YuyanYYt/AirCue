using System.Text.Json.Serialization;

namespace AirCue.Core.Domain;

/// <summary>
/// Decision returned by <c>cpt_review</c> / <c>cpt_review_platform</c>.
/// </summary>
[JsonConverter(typeof(ReviewDecisionJsonConverter))]
public enum ReviewDecision
{
    /// <summary>Action is permitted without user confirmation.</summary>
    Allow,

    /// <summary>Action requires explicit user confirmation before dispatch.</summary>
    Confirm,

    /// <summary>Action is blocked and must not be dispatched.</summary>
    Block,
}

/// <summary>
/// Safety review payload sent to Rust <c>cpt_review_platform</c>.
/// Matches Rust <c>struct LocalReview</c> (<c>#[serde(deny_unknown_fields)]</c>) field-for-field.
/// The platform selector (<c>CPT_PLATFORM_WINDOWS</c> / <c>CPT_PLATFORM_MACOS</c>) is passed out-of-band
/// via the FFI <c>platform_id</c> argument, never embedded in this JSON object.
/// </summary>
public sealed record LocalReview
{
    /// <summary>Normalized action proposed for dispatch (hotkeys must already be translated).</summary>
    [JsonPropertyName("action")]
    public required Action Action { get; init; }

    /// <summary>Target app identifier (macOS bundle ID or Windows AUMID / normalized exe name).</summary>
    [JsonPropertyName("bundle")]
    public string Bundle { get; init; } = string.Empty;

    /// <summary>Normalized control role at the target (e.g. <c>AXTextField</c> / <c>AXSecureTextField</c>).</summary>
    [JsonPropertyName("role")]
    public string Role { get; init; } = string.Empty;

    /// <summary>Control label/name (never include password values).</summary>
    [JsonPropertyName("label")]
    public string Label { get; init; } = string.Empty;

    /// <summary>True when secure desktop, lock screen, or password field protection is active.</summary>
    [JsonPropertyName("secure")]
    public bool Secure { get; init; }

    /// <summary>True when strict confirmation mode is enabled.</summary>
    [JsonPropertyName("strict")]
    public bool Strict { get; init; }

    /// <summary>True when foreground window matches the expected target app.</summary>
    [JsonPropertyName("expected_app")]
    public bool ExpectedApp { get; init; }

    /// <summary>True when text payload was explicitly supplied by the user.</summary>
    [JsonPropertyName("explicit_text")]
    public bool ExplicitText { get; init; }

    /// <summary>True when targeting a terminal whose state has not been verified.</summary>
    [JsonPropertyName("unverified_terminal")]
    public bool UnverifiedTerminal { get; init; }
}

/// <summary>
/// Typed review verdict returned by <c>cpt_review</c> / <c>cpt_review_platform</c>.
/// </summary>
public sealed record ReviewResult
{
    /// <summary>Authorization decision (<c>allow</c>, <c>confirm</c>, or <c>block</c>).</summary>
    [JsonPropertyName("decision")]
    public required ReviewDecision Decision { get; init; }

    /// <summary>Human-readable reason string explaining the decision.</summary>
    [JsonPropertyName("reason")]
    public string Reason { get; init; } = string.Empty;

    /// <summary>Optional risk level reported by Rust core.</summary>
    [JsonPropertyName("risk")]
    public RiskLevel? Risk { get; init; }

    /// <summary>Resolved risk level, defaulting to <see cref="RiskLevel.Medium"/> when omitted.</summary>
    [JsonIgnore]
    public RiskLevel EffectiveRisk => Risk ?? RiskLevel.Medium;

    /// <summary>
    /// Present on <c>cpt_review_platform</c> 5-key responses; invariant is <c>hard_block == (decision == "block")</c>.
    /// </summary>
    [JsonPropertyName("hard_block")]
    public bool? HardBlock { get; init; }

    /// <summary>
    /// Machine-readable reason code emitted by <c>cpt_review_platform</c> (e.g. <c>invalid_platform</c>).
    /// </summary>
    [JsonPropertyName("reason_code")]
    public string? ReasonCode { get; init; }

    /// <summary>Effective hard-block flag enforcing fail-closed consistency with <see cref="Decision"/>.</summary>
    [JsonIgnore]
    public bool IsHardBlocked => HardBlock == true || Decision == ReviewDecision.Block;

    /// <summary>Creates a fail-closed blocked verdict.</summary>
    public static ReviewResult Blocked(string reason, RiskLevel risk = RiskLevel.High, string reasonCode = "ffi_fail_closed") =>
        new() { Decision = ReviewDecision.Block, Reason = reason, Risk = risk, HardBlock = true, ReasonCode = reasonCode };
}

/// <summary>
/// Typed response returned by <c>cpt_validate</c> / <c>cpt_validate_platform</c>.
/// </summary>
public sealed record CoreValidationResult
{
    /// <summary>Validated and normalized action, or <c>null</c> when rejected.</summary>
    [JsonPropertyName("action")]
    public Action? Action { get; init; }

    /// <summary>True when trailing-comma repair or legacy schema compatibility ran.</summary>
    [JsonPropertyName("repaired")]
    public bool Repaired { get; init; }

    /// <summary>Validation error description when <see cref="Action"/> is <c>null</c>.</summary>
    [JsonPropertyName("error")]
    public string? Error { get; init; }

    /// <summary>True when Rust rejected the payload as invalid.</summary>
    [JsonPropertyName("invalid")]
    public bool Invalid { get; init; }

    /// <summary>Optional machine-readable rejection reason code (e.g. <c>invalid_platform</c>).</summary>
    [JsonPropertyName("reason_code")]
    public string? ReasonCode { get; init; }

    /// <summary>True when validation produced a usable <see cref="Action"/>.</summary>
    [JsonIgnore]
    public bool IsValid => Action is not null && !Invalid;
}

/// <summary>
/// Typed response returned by <c>cpt_parse_dsl</c> / <c>cpt_parse_dsl_platform</c>.
/// </summary>
public sealed record CoreDslResult(
    IReadOnlyList<DecodedCommand> Commands,
    bool Repaired,
    string? Error,
    bool Invalid,
    string? ReasonCode = null)
{
    /// <summary>True when at least one valid command was decoded without error.</summary>
    public bool IsValid => !Invalid && Error is null && Commands.Count > 0;
}

/// <summary>
/// Outcome of startup FFI ABI self-verification.
/// </summary>
public sealed record CoreSelfTestResult(
    bool Passed,
    PlatformMode Platform,
    string? FailureReason = null);
