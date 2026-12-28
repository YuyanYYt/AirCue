using AirCue.App.Services;
using AirCue.Core.Domain;
using AirCue.Core.Protocols;

namespace AirCue.App.ViewModels;

/// <summary>
/// ViewModel for Surface #4: <c>RiskConfirmDialog</c> (<c>428 dip</c> centered Acrylic modal).
/// Enforces RFC safety rules: High-risk defaults focus to Cancel (Esc) and strictly requires
/// <c>Ctrl+Enter</c> to approve — plain <c>Enter</c> CANNOT approve high-risk operations.
/// </summary>
public sealed class RiskConfirmViewModel : ViewModelBase
{
    private RiskConfirmRequest? _request;
    private bool _hasDecision;
    private bool _approved;

    /// <summary>Active confirmation payload aligned with Rust <c>Core/</c> <see cref="ReviewResult"/>.</summary>
    public RiskConfirmRequest? Request
    {
        get => _request;
        set
        {
            if (SetProperty(ref _request, value))
            {
                _hasDecision = false;
                _approved = false;
                OnPropertyChanged(nameof(Risk));
                OnPropertyChanged(nameof(RiskBadgeText));
                OnPropertyChanged(nameof(HeaderTitle));
                OnPropertyChanged(nameof(TargetAppName));
                OnPropertyChanged(nameof(ActionDescription));
                OnPropertyChanged(nameof(ReviewReason));
                OnPropertyChanged(nameof(ReasonCode));
                OnPropertyChanged(nameof(IsHighRisk));
                OnPropertyChanged(nameof(IsHardBlocked));
                OnPropertyChanged(nameof(AllowPlainEnterApproval));
                OnPropertyChanged(nameof(ApproveButtonText));
                OnPropertyChanged(nameof(KeyboardHint));
                OnPropertyChanged(nameof(HasCrosshair));
                OnPropertyChanged(nameof(CrosshairNormX));
                OnPropertyChanged(nameof(CrosshairNormY));
            }
        }
    }

    /// <summary>Effective risk tier (<see cref="RiskLevel.Low"/> / <see cref="RiskLevel.Medium"/> / <see cref="RiskLevel.High"/>).</summary>
    public RiskLevel Risk => Request?.Risk ?? RiskLevel.Medium;

    /// <summary>Localized risk badge matching <see cref="RiskLevelExtensions.GetLabel"/>.</summary>
    public string RiskBadgeText => Risk.GetLabel();

    /// <summary>Modal title line.</summary>
    public string HeaderTitle => Request?.HeaderTitle ?? "操作确认";

    /// <summary>Target window/application name.</summary>
    public string TargetAppName => SecretRedactor.Redact(Request?.TargetAppName ?? "未知应用");

    /// <summary>Redacted summary of the proposed action.</summary>
    public string ActionDescription => SecretRedactor.Redact(Request?.Description ?? string.Empty);

    /// <summary>Human-readable reason reported by Rust core reviewer.</summary>
    public string ReviewReason => SecretRedactor.Redact(Request?.Review.Reason);

    /// <summary>Optional machine-readable reason code from <c>cpt_review_platform</c>.</summary>
    public string ReasonCode => Request?.Review.ReasonCode ?? string.Empty;

    /// <summary>True when Rust classified this action as <see cref="RiskLevel.High"/>.</summary>
    public bool IsHighRisk => Risk == RiskLevel.High;

    /// <summary>True when the review verdict is hard-blocked (fail-closed: approval is always refused).</summary>
    public bool IsHardBlocked => Request?.Review.IsHardBlocked == true;

    /// <summary>True only when Risk is Low or Medium. Strictly false for High risk.</summary>
    public bool AllowPlainEnterApproval => !IsHighRisk;

    /// <summary>Approve button label reflecting required keyboard gesture.</summary>
    public string ApproveButtonText => IsHighRisk ? "批准执行 (Ctrl+Enter)" : "批准执行 (Enter)";

    /// <summary>Inline safety guidance displayed below the action preview.</summary>
    public string KeyboardHint => IsHighRisk
        ? "高风险操作已默认聚焦「取消任务 (Esc)」，且禁止纯 Enter 放行。如需继续，请按 Ctrl+Enter。"
        : "按 Enter 批准执行，或按 Esc 取消。";

    /// <summary>True when a normalized target coordinate is available for the 16:10 crosshair preview.</summary>
    public bool HasCrosshair => Request?.CrosshairNormalizedPoint is not null;

    /// <summary>Normalized 0..1 horizontal crosshair position within the 16:10 preview box.</summary>
    public double CrosshairNormX => (Request?.CrosshairNormalizedPoint?.X ?? 500) / 1000.0;

    /// <summary>Normalized 0..1 vertical crosshair position within the 16:10 preview box.</summary>
    public double CrosshairNormY => (Request?.CrosshairNormalizedPoint?.Y ?? 500) / 1000.0;

    /// <summary>True once the user approved or canceled.</summary>
    public bool HasDecision => _hasDecision;

    /// <summary>True when approved by the user.</summary>
    public bool Approved => _approved;

    /// <summary>Raised when the dialog resolves with <c>true</c> (approved) or <c>false</c> (canceled).</summary>
    public event EventHandler<bool>? DecisionMade;

    /// <summary>
    /// Attempts to approve using a keyboard gesture. Hard-blocked requests are always refused,
    /// and plain Enter is strictly rejected for High risk.
    /// </summary>
    public bool TryApproveFromKey(bool ctrlDown)
    {
        if (Request is null || IsHardBlocked)
        {
            return false;
        }

        if (IsHighRisk && !ctrlDown)
        {
            return false;
        }

        Approve();
        return _approved;
    }

    /// <summary>Marks the request approved unless fail-closed rules forbid approval.</summary>
    public void Approve()
    {
        if (_hasDecision || Request is null || IsHardBlocked)
        {
            return;
        }

        _hasDecision = true;
        _approved = true;
        DecisionMade?.Invoke(this, true);
    }

    /// <summary>Marks the request canceled/denied.</summary>
    public void Cancel()
    {
        if (_hasDecision)
        {
            return;
        }

        _hasDecision = true;
        _approved = false;
        DecisionMade?.Invoke(this, false);
    }
}
