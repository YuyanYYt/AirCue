using AirCue.Core.Domain;
using AirCue.Core.Protocols;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.App.Services;

/// <summary>High-level UI status reflected across tray icon, Quick Panel, and Voice Capsule.</summary>
public enum AssistantUiState
{
    /// <summary>Idle and ready for input.</summary>
    Idle,
    /// <summary>Actively listening to microphone audio.</summary>
    Listening,
    /// <summary>Waiting for planner/model response.</summary>
    Thinking,
    /// <summary>Executing verified desktop or shell actions.</summary>
    Acting,
    /// <summary>Paused pending confirmation or user clarification.</summary>
    Paused,
    /// <summary>Waiting on an <see cref="ActionKind.Ask"/> reply.</summary>
    Question,
    /// <summary>Annotate-only Guide Mode active.</summary>
    GuideOnly,
    /// <summary>Error or fail-closed security block encountered.</summary>
    Error,
}

/// <summary>Localization and badge helpers for <see cref="AssistantUiState"/>.</summary>
public static class AssistantUiStateExtensions
{
    /// <summary>Compact Chinese status badge text.</summary>
    public static string GetBadgeText(this AssistantUiState state) => state switch
    {
        AssistantUiState.Idle => "就绪",
        AssistantUiState.Listening => "聆听中",
        AssistantUiState.Thinking => "思考中",
        AssistantUiState.Acting => "执行中",
        AssistantUiState.Paused => "已暂停",
        AssistantUiState.Question => "待回复",
        AssistantUiState.GuideOnly => "只标不点",
        AssistantUiState.Error => "已拦截",
        _ => "就绪",
    };
}

/// <summary>Manual coordinate-space override tucked inside Settings → Advanced.</summary>
public enum CoordinateOverrideMode
{
    /// <summary>Automatic zero-config probing (recommended default).</summary>
    Auto,
    /// <summary>Force normalized 0..1000 space.</summary>
    Norm1000,
    /// <summary>Force native image pixel space.</summary>
    ImagePixels,
}

/// <summary>
/// <c>v0.6.3</c> zero-config coordinate-space probe summary shown as a clean capsule
/// (with detailed error comparison surfaced only in the hover tooltip).
/// </summary>
public sealed record CalibrationBadgeInfo(
    CoordinateSpace EffectiveSpace,
    ScreenSize? CalibratedImageSize,
    double? NormErrorPx,
    double? PixelErrorPx,
    int StageUsed,
    DateTimeOffset? CalibratedAt,
    bool IsProbing = false,
    bool IsManualOverride = false,
    bool IsFallback = false)
{
    /// <summary>Default uncalibrated state before first probe completes.</summary>
    public static CalibrationBadgeInfo Pending => new(
        CoordinateSpace.Norm1000,
        null,
        null,
        null,
        0,
        null,
        IsProbing: false,
        IsManualOverride: false,
        IsFallback: true);

    /// <summary>Clean single-line capsule text without exposing confusing dropdown choices.</summary>
    public string DisplayLabel
    {
        get
        {
            if (IsProbing)
            {
                return "正在自动校准…";
            }

            string spaceText = EffectiveSpace == CoordinateSpace.ImagePixels
                ? (CalibratedImageSize is { IsValid: true } sz
                    ? $"原图像素 {(int)Math.Round(sz.Width)}×{(int)Math.Round(sz.Height)}"
                    : "原图像素")
                : "0..1000";

            if (IsManualOverride)
            {
                return $"手动（{spaceText}）";
            }

            return IsFallback ? $"自动（默认 {spaceText}）" : $"自动（{spaceText}）";
        }
    }

    /// <summary>Hover tooltip summarizing measured A/B Euclidean error stats.</summary>
    public string TooltipSummary
    {
        get
        {
            if (IsProbing)
            {
                return "正在执行 2 阶段并行 A/B 合成桌面图（1288×728）探测，常规任务 0ms 额外延迟。";
            }

            string normPart = NormErrorPx.HasValue ? $"{NormErrorPx.Value:F1} px" : "未测";
            string pxPart = PixelErrorPx.HasValue ? $"{PixelErrorPx.Value:F1} px" : "未测";
            string stagePart = StageUsed > 0 ? $"阶段 {StageUsed}" : "默认回退";
            string timePart = CalibratedAt.HasValue ? CalibratedAt.Value.LocalDateTime.ToString("yyyy-MM-dd HH:mm") : "尚未完成";
            return $"v0.6.3 坐标自动校准（{stagePart}）\n"
                 + $"• 0..1000 平均误差：{normPart}\n"
                 + $"• 原图像素平均误差：{pxPart}\n"
                 + $"• 校准时间：{timePart}\n"
                 + "如需手动覆盖，请前往「高级设置」。";
        }
    }
}

/// <summary>Horizontal snap edge for the bottom-center <see cref="Views.VoiceCapsuleWindow"/>.</summary>
public enum CapsuleSnapEdge
{
    /// <summary>Centered 12 dip above the taskbar (default).</summary>
    BottomCenter,
    /// <summary>Snapped near bottom-left edge.</summary>
    BottomLeft,
    /// <summary>Snapped near bottom-right edge.</summary>
    BottomRight,
}

/// <summary>
/// Confirmation request handed to <see cref="Views.RiskConfirmDialog"/>.
/// Strictly aligned with Rust <c>cpt_review_platform</c> verdicts (<see cref="ReviewResult"/>).
/// </summary>
public sealed record RiskConfirmRequest(
    CoreAction Action,
    ReviewResult Review,
    string TargetAppName,
    string Description,
    UnitPoint? CrosshairNormalizedPoint = null,
    byte[]? TargetPreviewRgba = null,
    int TargetPreviewWidth = 0,
    int TargetPreviewHeight = 0)
{
    /// <summary>Effective risk tier reported by Rust core.</summary>
    public RiskLevel Risk => Review.EffectiveRisk;

    /// <summary>Plain Enter is strictly forbidden for high-risk confirmations.</summary>
    public bool AllowPlainEnterApproval => Risk != RiskLevel.High;

    /// <summary>Localized title for the modal header.</summary>
    public string HeaderTitle => Risk switch
    {
        RiskLevel.Low => "低风险操作确认",
        RiskLevel.Medium => "中风险操作确认",
        RiskLevel.High => "高风险操作 · 需手动复核",
        _ => "操作确认",
    };

    /// <summary>Creates a request previewing a target action safely redacted for display.</summary>
    public static RiskConfirmRequest FromReview(
        CoreAction action,
        ReviewResult review,
        string targetAppName,
        CoordinateSpace coordinateSpace = CoordinateSpace.Norm1000,
        ScreenSize? imageSize = null)
    {
        string safeDesc = SecretRedactor.Redact(action.Describe(coordinateSpace, imageSize));
        string safeApp = TextRedaction.Compact(SecretRedactor.Redact(targetAppName), 48);
        return new RiskConfirmRequest(
            action,
            review,
            safeApp,
            safeDesc,
            action.Point);
    }
}

/// <summary>Status classification for each item on the 5-check Windows Doctor card.</summary>
public enum DoctorCheckStatus
{
    /// <summary>Check has not completed yet.</summary>
    Pending,
    /// <summary>Check passed cleanly.</summary>
    Pass,
    /// <summary>Check succeeded with an advisory warning or system boundary note.</summary>
    Warning,
    /// <summary>Check failed and requires user action.</summary>
    Fail,
}

/// <summary>Single diagnostic row in the 5-check Windows Doctor card.</summary>
public sealed record DoctorCheckItem(
    string Id,
    string Title,
    DoctorCheckStatus Status,
    string Summary,
    string Detail,
    string? ActionLabel = null);

/// <summary>Editable hotkey binding row in Settings → Hotkeys &amp; Doctor.</summary>
public sealed record HotkeyConfigEntry(
    string Id,
    string Title,
    string Gesture,
    bool IsGlobal,
    string? ConflictWarning = null);

/// <summary>
/// 120Hz virtual AI cursor state consumed by <see cref="AirCue.Platform.Windows.Overlay.Direct2DOverlayHost"/>.
/// </summary>
public readonly record struct OverlayCursorFrame(
    ScreenPoint PositionPx,
    bool Visible,
    bool IsPressed,
    double RippleProgress,
    string Label);
