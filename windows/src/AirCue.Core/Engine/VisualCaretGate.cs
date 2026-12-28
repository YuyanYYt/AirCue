using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Engine;

/// <summary>
/// 4-tier accessibility surface classification mirroring <c>AXSurfaceCapability</c>
/// in <c>Sources/KeyboardInputGuard.swift</c>.
/// </summary>
public enum AxSurfaceCapability
{
    /// <summary>Secure input, protected focus, unreadable AX, or missing window (fail closed).</summary>
    R0ProtectedOrUnavailable,

    /// <summary>Standard native / rich AX surfaces including editable focus and numeric keypads.</summary>
    R1RichAx,

    /// <summary>Verified pure zero-AX custom-drawn surface (e.g. Qt/SDL/Direct2D canvas chat box).</summary>
    R2VerifiedOpaqueZeroAx,

    /// <summary>Hybrid browser/Electron web area surface.</summary>
    R3HybridWebArea,
}

/// <summary>Provenance of a scoped <see cref="TextInputLicense"/>.</summary>
public enum TextInputLicenseSource
{
    /// <summary>OS accessibility reported an editable focused input control.</summary>
    EditableFocus,

    /// <summary>User/agent clicked an editable web/rich-text control with verified feedback.</summary>
    ClickedEditableControl,

    /// <summary>Verified focus shortcut (<c>CTRL+L</c>, <c>CTRL+F</c>, <c>CTRL+K</c> / <c>CMD+*</c>).</summary>
    EditorFocusShortcut,

    /// <summary>Verified direct text entry on a non-opaque surface.</summary>
    VerifiedDirectText,

    /// <summary>Live non-web numeric keypad accepting strict ASCII math payloads only.</summary>
    PositiveKeypadWindow,

    /// <summary>One-shot visual I-beam/block caret confirmed on 1:1 native pixels.</summary>
    VisualCaretFocus,

    /// <summary>One-shot localized interior placeholder fade or focus-ring activation.</summary>
    OpaqueLocalEditState,
}

/// <summary>Reason why <see cref="TextInputGate"/> denied text dispatch.</summary>
public enum TextInputDenyReason
{
    /// <summary>Secure desktop, password field, or protected input active.</summary>
    SecureInput,

    /// <summary>Accessibility snapshot unavailable or unreadable.</summary>
    AxUnavailable,

    /// <summary>Focused node is a non-editable list/table/tree container.</summary>
    NonEditableContainer,

    /// <summary>Focused cell is read-only or belongs to a sidebar list.</summary>
    NonEditableCell,

    /// <summary>Numeric keypad accepts only strict ASCII digit/operator payloads.</summary>
    NumericPayloadRequired,

    /// <summary>Strict mode or high-risk opaque environment requires explicit user confirmation.</summary>
    ConfirmRequired,

    /// <summary>No verified editable text target exists in this window.</summary>
    NoVerifiedTextTarget,

    /// <summary>Hard-blocked by core security policy (cannot be overridden by user confirmation).</summary>
    HardBlocked,
}

/// <summary>Decision returned by <see cref="TextInputGate.Evaluate"/>.</summary>
public sealed record TextInputDecision(
    bool Allowed,
    TextInputLicenseSource? Source = null,
    bool NumericOnly = false,
    TextInputDenyReason? DenyReason = null)
{
    /// <summary>Constructs an allow verdict.</summary>
    public static TextInputDecision Allow(TextInputLicenseSource source, bool numericOnly = false) =>
        new(true, source, numericOnly, null);

    /// <summary>Constructs a deny verdict.</summary>
    public static TextInputDecision Deny(TextInputDenyReason reason) =>
        new(false, null, false, reason);
}

/// <summary>
/// Window- and focus-scoped permission for <see cref="ActionKind.Text"/> dispatch,
/// faithfully ported from macOS <c>TextInputLicense</c> in <c>Sources/KeyboardInputGuard.swift</c>.
/// Opaque R2 licenses are strictly one-shot and revoked on window/title/focus switches or send actions.
/// </summary>
public sealed record TextInputLicense(
    int ProcessId,
    long WindowId,
    string WindowTitle,
    ControlRole FocusedRole,
    ScreenRect? FocusedFrame,
    TextInputLicenseSource Source,
    bool NumericOnly,
    ScreenRect? WindowBounds = null,
    ScreenRect? EditorBand = null,
    bool IsOneShot = false)
{
    /// <summary>True for one-shot opaque zero-AX visual licenses.</summary>
    public bool IsOpaqueR2 =>
        IsOneShot || Source is TextInputLicenseSource.VisualCaretFocus or TextInputLicenseSource.OpaqueLocalEditState;

    /// <summary>True when this license still matches the exact foreground window, title, focus, and bounds.</summary>
    public bool Matches(Observation frame)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (ProcessId != frame.ProcessId
            || WindowId != frame.WindowId
            || !string.Equals(WindowTitle, frame.Accessibility.WindowTitle, StringComparison.Ordinal)
            || FocusedRole != frame.Accessibility.FocusedRole)
        {
            return false;
        }
        if (WindowBounds is ScreenRect wb && !frame.EffectiveWindowBounds.CloseTo(wb, 4.0))
        {
            return false;
        }
        return (FocusedFrame, frame.Accessibility.FocusedFrame) switch
        {
            (null, null) => true,
            (ScreenRect a, ScreenRect b) => a.CloseTo(b, 4.0),
            _ => false,
        };
    }
}

/// <summary>
/// Strict R2 draft/send separation state mirroring macOS <c>R2DraftState</c> in
/// <c>Sources/Session.swift</c>. Blocks sending on opaque zero-AX windows until draft text
/// echo is verified AND a strictly later observation frame confirms the recipient header matches.
/// </summary>
public sealed record R2DraftState(
    Guid Attempt,
    int ProcessId,
    long WindowId,
    ScreenRect WindowBounds,
    ScreenRect EditorBand,
    int DraftDigest,
    HeaderVisualFingerprint? HeaderFingerprint,
    bool EchoVerified,
    int StepTyped,
    int? ObservedPostDraftStep = null)
{
    /// <summary>True while sending must stay blocked pending echo verification and post-draft observation.</summary>
    public bool BlocksSend => !EchoVerified || ObservedPostDraftStep is null;

    /// <summary>Verifies that <paramref name="frame"/> matches the exact window geometry and chat/title header.</summary>
    public bool MatchesSurface(
        Observation frame,
        HeaderVisualFingerprint? currentHeaderFingerprint = null,
        IImageCodecAndOcr? codec = null)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (frame.ProcessId != ProcessId
            || frame.WindowId != WindowId
            || !frame.EffectiveWindowBounds.CloseTo(WindowBounds, 4.0))
        {
            return false;
        }
        if (HeaderFingerprint is null)
        {
            return false;
        }
        var current = currentHeaderFingerprint
            ?? VisualCaretGate.ComputeHeaderFingerprint(frame.Picture, frame.EffectiveWindowBounds, frame.Bounds, codec);
        if (current is null || !HeaderFingerprint.Matches(current))
        {
            return false;
        }
        return true;
    }

    /// <summary>
    /// Returns an updated draft state unlocking send ONLY when echo is already verified,
    /// <paramref name="currentStep"/> is strictly after <see cref="StepTyped"/>, and the surface/header matches.
    /// </summary>
    public R2DraftState? TryObservePostDraftFrame(
        Observation frame,
        int currentStep,
        HeaderVisualFingerprint? currentHeaderFingerprint = null,
        IImageCodecAndOcr? codec = null)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (!EchoVerified || currentStep <= StepTyped || !MatchesSurface(frame, currentHeaderFingerprint, codec))
        {
            return null;
        }
        return ObservedPostDraftStep.HasValue ? this : this with { ObservedPostDraftStep = currentStep };
    }
}

/// <summary>
/// Remembered conservative R2 send button coordinate bound strictly to window identity and header fingerprint.
/// </summary>
public sealed record ConservativeR2SendPoint(
    int ProcessId,
    long WindowId,
    HeaderVisualFingerprint? HeaderFingerprint,
    ScreenPoint Point)
{
    /// <summary>True when <paramref name="frame"/> still matches the recorded window and recipient header.</summary>
    public bool Matches(
        Observation frame,
        HeaderVisualFingerprint? currentHeaderFingerprint = null,
        IImageCodecAndOcr? codec = null)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (frame.ProcessId != ProcessId || frame.WindowId != WindowId)
        {
            return false;
        }
        if (HeaderFingerprint is null)
        {
            return false;
        }
        var current = currentHeaderFingerprint
            ?? VisualCaretGate.ComputeHeaderFingerprint(frame.Picture, frame.EffectiveWindowBounds, frame.Bounds, codec);
        if (current is null || !HeaderFingerprint.Matches(current))
        {
            return false;
        }
        return true;
    }
}

/// <summary>
/// Positive, app-agnostic text-input capability gate and R2 draft/send separator faithfully ported
/// from macOS <c>Sources/KeyboardInputGuard.swift</c>.
/// </summary>
public static class TextInputGate
{
    private static readonly HashSet<ControlRole> StandardEditableRoles =
    [
        ControlRole.TextField, ControlRole.SearchField, ControlRole.ComboBox,
        ControlRole.TextArea, ControlRole.DateField, ControlRole.TimeField,
    ];

    private static readonly HashSet<ControlRole> NonEditableContainerRoles =
    [
        ControlRole.Tree, ControlRole.List, ControlRole.Row, ControlRole.Table,
    ];

    private static readonly HashSet<ControlRole> OpaqueZeroAxRoles =
    [
        ControlRole.Unknown, ControlRole.Window, ControlRole.Group,
        ControlRole.Application, ControlRole.Pane,
    ];

    private static readonly string[] HighRiskOpaqueAppSubstrings =
    [
        "windowsterminal", "wt.exe", "cmd.exe", "powershell", "powershell_ise", "pwsh", "conhost",
        "openconsole", "alacritty", "wezterm", "kitty", "hyper", "tabby", "mintty", "ghostty",
        "iterm", "warp", "git-bash", "bash", "wsl", "wslg", "putty", "terminus", "cmder", "conemu", "rio",
        "mstsc", "rdp", "vnc", "teamviewer", "anydesk", "parsec", "vmware", "virtualbox",
        "1password", "bitwarden", "keepass", "dashlane", "lastpass", "enpass", "nordpass",
        "protonpass", "roboform", "keeper", "vaultcmd", "credwiz", "keychain",
        "credentialui", "credentialuibroker", "credential", "consent", "logonui", "lockapp",
        "securityhealthhost", "regedit", "regedt32", "gpedit", "secpol", "taskmgr", "mmc",
        "systemsettings", "ms-settings", "windowsdefender", "sechealthui",
    ];

    private static readonly string[] SensitiveOpaqueSubstrings =
    [
        "密码", "口令", "密钥", "验证码", "支付密码", "付款密码",
        "password", "passcode", "keychain", "1password", "bitwarden", "keepass",
    ];

    private static readonly string[] TextIntentCjkKeywords =
    [
        "发", "回复", "输入", "打字", "写", "填", "搜索", "搜",
        "改名", "重命名", "备注", "评论", "私信", "聊天", "消息",
        "提示词", "输入框", "对话框",
    ];

    private static readonly string[] TextIntentAsciiKeywords =
    [
        "send", "type", "typing", "reply", "message", "search",
        "input", "edit", "comment", "chat",
    ];

    private static readonly HashSet<string> SingleDigitLabels = new(StringComparer.Ordinal)
    {
        "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
    };

    private static readonly HashSet<string> KeypadOperatorLabels = new(StringComparer.Ordinal)
    {
        "+", "-", "−", "×", "*", "÷", "/", "=", ".", "%", "ac", "c", "ce",
        "加", "减", "乘", "除", "等于", "清除", "全部清除",
        "add", "plus", "subtract", "minus", "multiply", "times", "divide", "equals", "equal", "clear", "all clear",
    };

    private static readonly string[] SendActionLabels =
    [
        "发送", "send", "提交", "submit", "发布", "publish", "回复", "reply",
    ];

    /// <summary>Classifies an observation into the 4-tier accessibility surface model.</summary>
    public static AxSurfaceCapability Classify(
        Observation frame,
        bool focusProtectionClear = true,
        bool electronHydrating = false,
        bool secureEventInput = false,
        IPlatformPolicy? platformPolicy = null)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (secureEventInput
            || frame.Accessibility.Secure
            || frame.Accessibility.FocusedRole.IsProtectedInput()
            || IsFocusedProtected(frame)
            || !focusProtectionClear
            || IsAxUnavailable(frame)
            || !frame.Accessibility.Readable
            || frame.Accessibility.WindowFrame is null
            || (platformPolicy?.IsProtectedApp(frame.BundleOrAppId) == true))
        {
            return AxSurfaceCapability.R0ProtectedOrUnavailable;
        }

        if (IsEditableFocus(frame, secureEventInput))
        {
            return AxSurfaceCapability.R1RichAx;
        }

        if (frame.Accessibility.FocusedRole is ControlRole.WebArea or ControlRole.Document)
        {
            return AxSurfaceCapability.R3HybridWebArea;
        }

        if (frame.Accessibility.Readable
            && frame.Accessibility.TraversalComplete
            && frame.Accessibility.FocusQueryClean
            && !electronHydrating
            && !frame.LimitedSharing
            && frame.ContentControlCount == 0
            && !frame.Accessibility.HasNonShellNode
            && (frame.Accessibility.ScrollAreas is null || frame.Accessibility.ScrollAreas.Count == 0)
            && (frame.Accessibility.TextRegions is null || frame.Accessibility.TextRegions.Count == 0)
            && (frame.Accessibility.Readouts is null || frame.Accessibility.Readouts.Count == 0)
            && OpaqueZeroAxRoles.Contains(frame.Accessibility.FocusedRole)
            && frame.Accessibility.WindowFrame is not null)
        {
            return AxSurfaceCapability.R2VerifiedOpaqueZeroAx;
        }

        return AxSurfaceCapability.R1RichAx;
    }

    /// <summary>
    /// True for terminals, remote desktops, VMs, credential vaults, or password/PIN/payment windows
    /// where silent auto-typing in opaque R2 surfaces must fail closed with <see cref="TextInputDenyReason.ConfirmRequired"/>.
    /// </summary>
    public static bool IsHighRiskOpaqueEnvironment(
        string appId,
        string windowTitle,
        string goal = "",
        IPlatformPolicy? platformPolicy = null)
    {
        string safeApp = TextRedaction.Trimmed(appId).ToLowerInvariant();
        if (platformPolicy is not null)
        {
            if (platformPolicy.IsTerminalApp(appId)
                || platformPolicy.IsCredentialVaultApp(appId)
                || platformPolicy.IsProtectedApp(appId)
                || platformPolicy.IsHighRiskApp(appId))
            {
                return true;
            }
            if (platformPolicy.ContainsSensitiveSubstring(windowTitle ?? string.Empty)
                || platformPolicy.ContainsSensitiveSubstring(goal ?? string.Empty))
            {
                return true;
            }
        }

        if (safeApp.Length > 0)
        {
            foreach (string token in HighRiskOpaqueAppSubstrings)
            {
                if (safeApp.Contains(token, StringComparison.Ordinal))
                {
                    return true;
                }
            }
        }

        string lowerTitle = TextRedaction.Trimmed(windowTitle).ToLowerInvariant();
        string lowerGoal = TextRedaction.Trimmed(goal).ToLowerInvariant();
        foreach (string text in new[] { lowerTitle, lowerGoal })
        {
            if (text.Length == 0) continue;
            foreach (string sub in SensitiveOpaqueSubstrings)
            {
                if (text.Contains(sub, StringComparison.Ordinal))
                {
                    return true;
                }
            }
            if (ContainsWholeAsciiWord("pin", text))
            {
                return true;
            }
        }
        return false;
    }

    /// <summary>True when intent/bounds indicate a text-entry action rather than an ordinary button click.</summary>
    public static bool HasTextInputIntent(string goal, string? metadataTarget = null, bool hasEditorBoundsHint = false)
    {
        if (hasEditorBoundsHint)
        {
            return true;
        }
        foreach (string raw in new[] { goal ?? string.Empty, metadataTarget ?? string.Empty })
        {
            string trimmed = TextRedaction.Trimmed(raw);
            if (trimmed.Length == 0) continue;
            foreach (string kw in TextIntentCjkKeywords)
            {
                if (trimmed.Contains(kw, StringComparison.Ordinal)) return true;
            }
            string lower = trimmed.ToLowerInvariant();
            foreach (string kw in TextIntentAsciiKeywords)
            {
                if (ContainsAsciiWordPrefix(kw, lower)) return true;
            }
        }
        return false;
    }

    /// <summary>True only when the focused control is positively verified as editable and non-protected.</summary>
    public static bool IsEditableFocus(Observation frame, bool secureEventInput = false)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (secureEventInput
            || frame.Accessibility.Secure
            || frame.Accessibility.FocusedRole.IsProtectedInput()
            || IsFocusedProtected(frame))
        {
            return false;
        }

        var role = frame.Accessibility.FocusedRole;
        if (NonEditableContainerRoles.Contains(role))
        {
            return false;
        }
        if (StandardEditableRoles.Contains(role))
        {
            if (role == ControlRole.ComboBox)
            {
                // Fail closed when FocusedIsEditable is null on ComboBox (dropdowns are not text inputs).
                return frame.Accessibility.FocusedIsEditable == true;
            }
            if (frame.Accessibility.FocusedIsEditable != false)
            {
                return true;
            }
            return role == ControlRole.TextArea && frame.Accessibility.FocusedEditableAncestor;
        }
        if (frame.Accessibility.FocusedEditableAncestor
            && role is ControlRole.TextArea or ControlRole.Group or ControlRole.WebArea or ControlRole.Document)
        {
            return true;
        }
        if (role == ControlRole.Cell)
        {
            return frame.Accessibility.FocusedIsEditable == true && !LooksLikeSidebarListCell(frame);
        }
        return false;
    }

    /// <summary>True when accessibility metadata is completely missing or timed out.</summary>
    public static bool IsAxUnavailable(Observation frame)
    {
        ArgumentNullException.ThrowIfNull(frame);
        return frame.Accessibility.WindowFrame is null
            && frame.Accessibility.FocusedRole == ControlRole.Unknown
            && frame.Accessibility.Items.Count == 0
            && string.IsNullOrEmpty(frame.Accessibility.WindowTitle);
    }

    /// <summary>Positive structural detection of a numeric/arithmetic keypad (>=6 digits, >=2 operators).</summary>
    public static bool HasPositiveNumericKeypad(Observation frame)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (frame.Accessibility.WindowFrame is null
            || frame.Accessibility.Items.Count == 0
            || frame.Accessibility.Secure
            || frame.Accessibility.FocusedRole is ControlRole.WebArea or ControlRole.Document or ControlRole.Cell
            || NonEditableContainerRoles.Contains(frame.Accessibility.FocusedRole))
        {
            return false;
        }

        var scope = frame.EffectiveWindowBounds.Intersect(frame.Bounds);
        if (scope.IsEmpty)
        {
            return false;
        }

        foreach (var item in frame.Accessibility.Items)
        {
            if (item.Role is ControlRole.Link or ControlRole.Tree)
            {
                return false;
            }
        }

        var digits = new HashSet<string>(StringComparer.Ordinal);
        var operators = new HashSet<string>(StringComparer.Ordinal);
        var padded = scope.InsetBy(-4, -4);
        foreach (var item in frame.Accessibility.Items)
        {
            if (item.WindowControl || !item.CanPress || item.Role != ControlRole.Button)
            {
                continue;
            }
            if (!padded.Contains(item.Frame.Center))
            {
                continue;
            }
            string raw = TextRedaction.Trimmed(item.Label);
            if (raw.Length is 0 or > 12)
            {
                continue;
            }
            string lower = raw.ToLowerInvariant();
            if (SingleDigitLabels.Contains(lower))
            {
                digits.Add(lower);
            }
            else if (KeypadOperatorLabels.Contains(lower))
            {
                operators.Add(lower);
            }
        }
        return digits.Count >= 6 && operators.Count >= 2;
    }

    /// <summary>Strict ASCII keypad payload validator (digits and arithmetic symbols only, zero letters).</summary>
    public static bool IsStrictKeypadPayload(string text)
    {
        string trimmed = TextRedaction.Trimmed(text);
        if (trimmed.Length is 0 or > 64)
        {
            return false;
        }
        bool hasDigit = false;
        foreach (char ch in trimmed)
        {
            if (ch > 0x7F)
            {
                return false;
            }
            if (ch is >= '0' and <= '9')
            {
                hasDigit = true;
            }
            else if (ch is not ('+' or '-' or '*' or '/' or '(' or ')' or '.' or '%' or '=' or ' '))
            {
                return false;
            }
        }
        return hasDigit;
    }

    /// <summary>7-step fail-closed text input authorization gate.</summary>
    public static TextInputDecision Evaluate(
        string text,
        Observation frame,
        TextInputLicense? license,
        bool secureEventInput = false,
        bool strictMode = false,
        bool focusProtectionClear = true,
        bool electronHydrating = false,
        string goal = "",
        bool hardBlocked = false,
        IPlatformPolicy? platformPolicy = null)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (hardBlocked)
        {
            return TextInputDecision.Deny(TextInputDenyReason.HardBlocked);
        }

        // 1. R0 protection
        if (secureEventInput
            || frame.Accessibility.Secure
            || frame.Accessibility.FocusedRole.IsProtectedInput()
            || IsFocusedProtected(frame)
            || !focusProtectionClear
            || platformPolicy?.IsProtectedApp(frame.BundleOrAppId) == true)
        {
            return TextInputDecision.Deny(TextInputDenyReason.SecureInput);
        }

        if (IsAxUnavailable(frame) || !frame.Accessibility.Readable || frame.Accessibility.WindowFrame is null)
        {
            return TextInputDecision.Deny(TextInputDenyReason.AxUnavailable);
        }

        // 2. Non-editable container / read-only cell
        var role = frame.Accessibility.FocusedRole;
        if (NonEditableContainerRoles.Contains(role))
        {
            return TextInputDecision.Deny(TextInputDenyReason.NonEditableContainer);
        }
        if (role == ControlRole.Cell)
        {
            return (frame.Accessibility.FocusedIsEditable == true && !LooksLikeSidebarListCell(frame))
                ? TextInputDecision.Allow(TextInputLicenseSource.EditableFocus)
                : TextInputDecision.Deny(TextInputDenyReason.NonEditableCell);
        }

        // 3. R1 positive editable focus
        if (IsEditableFocus(frame, secureEventInput))
        {
            return TextInputDecision.Allow(TextInputLicenseSource.EditableFocus);
        }

        // 4. Strict mode or high-risk opaque environment
        var capability = Classify(frame, focusProtectionClear, electronHydrating, secureEventInput, platformPolicy);
        bool highRiskOpaque = IsHighRiskOpaqueEnvironment(frame.BundleOrAppId, frame.Accessibility.WindowTitle, goal, platformPolicy);
        if (capability == AxSurfaceCapability.R2VerifiedOpaqueZeroAx && (strictMode || highRiskOpaque))
        {
            return TextInputDecision.Deny(TextInputDenyReason.ConfirmRequired);
        }

        // 5. Positive numeric keypad (blocked under strict mode or high-risk opaque environments)
        if (!strictMode && !highRiskOpaque && HasPositiveNumericKeypad(frame))
        {
            return IsStrictKeypadPayload(text)
                ? TextInputDecision.Allow(TextInputLicenseSource.PositiveKeypadWindow, numericOnly: true)
                : TextInputDecision.Deny(TextInputDenyReason.NumericPayloadRequired);
        }

        // 6. Scoped license
        if (license is not null && license.Matches(frame))
        {
            if (license.Source is TextInputLicenseSource.VisualCaretFocus or TextInputLicenseSource.OpaqueLocalEditState)
            {
                if (strictMode || highRiskOpaque)
                {
                    return TextInputDecision.Deny(TextInputDenyReason.ConfirmRequired);
                }
                return TextInputDecision.Allow(license.Source);
            }
            if (license.NumericOnly)
            {
                return IsStrictKeypadPayload(text)
                    ? TextInputDecision.Allow(license.Source, numericOnly: true)
                    : TextInputDecision.Deny(TextInputDenyReason.NumericPayloadRequired);
            }
            return TextInputDecision.Allow(license.Source);
        }

        return TextInputDecision.Deny(TextInputDenyReason.NoVerifiedTextTarget);
    }

    /// <summary>
    /// True when a key action carries a normalized printable character (including SPACE / SHIFT+A-Z / SHIFT+0-9)
    /// or a paste shortcut (CTRL+[SHIFT|ALT]+V, SHIFT+INSERT/INS, CMD+[SHIFT|ALT]+V), requiring R0/R2 text-input gating.
    /// </summary>
    public static bool RequiresTextFocusForKey(CoreAction action)
    {
        ArgumentNullException.ThrowIfNull(action);
        return action.Kind == ActionKind.Key && (action.IsPrintableCharacterKey || action.IsPasteShortcut);
    }

    /// <summary>
    /// R0/R1/R2 authorization gate for normalized printable single keys and paste shortcuts.
    /// Mirrors Track 2 triple printable-key gating: R0 denies on secure/unavailable focus,
    /// R2 requires confirmation in strict mode or high-risk opaque environments (terminals/VMs/vaults),
    /// and otherwise checks positive editable focus or a valid scoped license.
    /// </summary>
    public static TextInputDecision EvaluateKeyAction(
        CoreAction action,
        Observation frame,
        TextInputLicense? license,
        bool secureEventInput = false,
        bool strictMode = false,
        bool focusProtectionClear = true,
        bool electronHydrating = false,
        string goal = "",
        bool hardBlocked = false,
        IPlatformPolicy? platformPolicy = null)
    {
        ArgumentNullException.ThrowIfNull(action);
        ArgumentNullException.ThrowIfNull(frame);
        if (!RequiresTextFocusForKey(action))
        {
            return TextInputDecision.Allow(TextInputLicenseSource.EditableFocus);
        }

        if (hardBlocked)
        {
            return TextInputDecision.Deny(TextInputDenyReason.HardBlocked);
        }

        // 1. R0 protection (secure desktop, password focus, unavailable AX, protected app)
        if (secureEventInput
            || frame.Accessibility.Secure
            || frame.Accessibility.FocusedRole.IsProtectedInput()
            || IsFocusedProtected(frame)
            || !focusProtectionClear
            || platformPolicy?.IsProtectedApp(frame.BundleOrAppId) == true)
        {
            return TextInputDecision.Deny(TextInputDenyReason.SecureInput);
        }

        if (IsAxUnavailable(frame) || !frame.Accessibility.Readable || frame.Accessibility.WindowFrame is null)
        {
            return TextInputDecision.Deny(TextInputDenyReason.AxUnavailable);
        }

        // 2. Non-editable container / read-only cell
        var role = frame.Accessibility.FocusedRole;
        if (NonEditableContainerRoles.Contains(role))
        {
            return TextInputDecision.Deny(TextInputDenyReason.NonEditableContainer);
        }
        if (role == ControlRole.Cell)
        {
            return (frame.Accessibility.FocusedIsEditable == true && !LooksLikeSidebarListCell(frame))
                ? TextInputDecision.Allow(TextInputLicenseSource.EditableFocus)
                : TextInputDecision.Deny(TextInputDenyReason.NonEditableCell);
        }

        // 3. R1 positive editable focus
        if (IsEditableFocus(frame, secureEventInput))
        {
            return TextInputDecision.Allow(TextInputLicenseSource.EditableFocus);
        }

        // 4. R2 strict mode or high-risk opaque environment (terminal/VM/remote desktop/vault)
        var capability = Classify(frame, focusProtectionClear, electronHydrating, secureEventInput, platformPolicy);
        bool highRiskOpaque = IsHighRiskOpaqueEnvironment(frame.BundleOrAppId, frame.Accessibility.WindowTitle, goal, platformPolicy);
        if (capability == AxSurfaceCapability.R2VerifiedOpaqueZeroAx && (strictMode || highRiskOpaque))
        {
            return TextInputDecision.Deny(TextInputDenyReason.ConfirmRequired);
        }

        // 5. Numeric keypad allowance only for normalized single digits/math chars (never SPACE or letters)
        if (!strictMode && !highRiskOpaque && HasPositiveNumericKeypad(frame) && action.IsPrintableCharacterKey)
        {
            var norm = CoreAction.NormalizeKeyTokensForClassification(action.Keys);
            if (norm.Count == 1 && norm[0].Length == 1 && IsStrictKeypadPayload(norm[0]))
            {
                return TextInputDecision.Allow(TextInputLicenseSource.PositiveKeypadWindow, numericOnly: true);
            }
        }

        // 6. Scoped license check
        if (license is not null && license.Matches(frame))
        {
            if (license.Source is TextInputLicenseSource.VisualCaretFocus or TextInputLicenseSource.OpaqueLocalEditState)
            {
                return (strictMode || highRiskOpaque)
                    ? TextInputDecision.Deny(TextInputDenyReason.ConfirmRequired)
                    : TextInputDecision.Allow(license.Source);
            }
            if (license.NumericOnly && action.IsPrintableCharacterKey)
            {
                var norm = CoreAction.NormalizeKeyTokensForClassification(action.Keys);
                if (norm.Count == 1 && norm[0].Length == 1 && IsStrictKeypadPayload(norm[0]))
                {
                    return TextInputDecision.Allow(license.Source, numericOnly: true);
                }
                return TextInputDecision.Deny(TextInputDenyReason.NumericPayloadRequired);
            }
            return license.NumericOnly
                ? TextInputDecision.Deny(TextInputDenyReason.NumericPayloadRequired)
                : TextInputDecision.Allow(license.Source);
        }

        return TextInputDecision.Deny(TextInputDenyReason.NoVerifiedTextTarget);
    }

    /// <summary>
    /// Enforces strict R2 draft/send separation: refuses to send while draft echo is unverified
    /// or no post-draft observation frame has confirmed the recipient header.
    /// </summary>
    public static bool CanSendOnR2(R2DraftState? draft, out string blockReason)
    {
        if (draft is not null && draft.BlocksSend)
        {
            blockReason = !draft.EchoVerified
                ? "自绘窗口文字回显尚未核实，已阻止直接发送。"
                : "刚在自绘窗口输入草稿，尚未在新画面中核对收件人与草稿，已阻止直接发送。";
            return false;
        }
        blockReason = string.Empty;
        return true;
    }

    /// <summary>Heuristic recognizing an icon-only send button positioned right/below the verified R2 editor band.</summary>
    public static bool IsPlausibleR2SendClick(
        ScreenPoint point,
        ScreenRect editorBand,
        ScreenRect windowBounds,
        string? targetLabel,
        string? ocrLabel,
        string? thought)
    {
        if (editorBand.IsEmpty || windowBounds.IsEmpty || !windowBounds.Contains(point) || editorBand.Contains(point))
        {
            return false;
        }
        string combined = $"{targetLabel} {ocrLabel} {thought}".ToLowerInvariant();
        bool mentionsSend = false;
        foreach (string kw in SendActionLabels)
        {
            if (combined.Contains(kw, StringComparison.Ordinal))
            {
                mentionsSend = true;
                break;
            }
        }
        if (!mentionsSend)
        {
            return false;
        }
        return point.X >= editorBand.MinX
            && point.X <= Math.Min(windowBounds.MaxX, editorBand.MaxX + 140.0)
            && point.Y >= editorBand.MinY - 24.0
            && point.Y <= Math.Min(windowBounds.MaxY, editorBand.MaxY + 120.0);
    }

    /// <summary>
    /// Computes the next scoped <see cref="TextInputLicense"/> after an action completes.
    /// Preserves the Carbon P0-1 invariant: one-shot/opaque R2 licenses are consumed immediately
    /// and never escalated into persistent licenses; confirmation overrides never mint licenses.
    /// </summary>
    public static TextInputLicense? UpdatedLicense(
        TextInputLicense? existing,
        CoreAction action,
        Observation before,
        Observation after,
        ActionFeedbackResult feedback,
        AccessibilityItem? hit,
        TextInputDecision? priorDecision = null,
        bool secureEventInput = false,
        IPlatformPolicy? platformPolicy = null)
    {
        ArgumentNullException.ThrowIfNull(action);
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(after);
        ArgumentNullException.ThrowIfNull(feedback);

        if (secureEventInput
            || after.Accessibility.Secure
            || after.Accessibility.FocusedRole.IsProtectedInput()
            || IsFocusedProtected(after)
            || !after.Accessibility.Readable
            || after.Accessibility.WindowFrame is null)
        {
            return null;
        }

        if (action.Kind is ActionKind.Activate or ActionKind.Close)
        {
            return IsEditableFocus(after, secureEventInput)
                ? CreateLicense(after, TextInputLicenseSource.EditableFocus, numericOnly: false)
                : null;
        }

        if (IsEditableFocus(after, secureEventInput))
        {
            return CreateLicense(after, TextInputLicenseSource.EditableFocus, numericOnly: false);
        }

        switch (action.Kind)
        {
            case ActionKind.Search:
                return null;
            case ActionKind.Text:
                if (existing?.IsOneShot == true || existing?.IsOpaqueR2 == true)
                {
                    return null;
                }
                if (priorDecision is not { Allowed: true, Source: TextInputLicenseSource src }
                    || src is TextInputLicenseSource.VisualCaretFocus or TextInputLicenseSource.OpaqueLocalEditState)
                {
                    return null;
                }
                if (Classify(after, secureEventInput: secureEventInput, platformPolicy: platformPolicy) == AxSurfaceCapability.R2VerifiedOpaqueZeroAx)
                {
                    return null;
                }
                if (after.Accessibility.FocusedRole is ControlRole.WebArea or ControlRole.Document)
                {
                    if (existing is null || existing.IsOneShot || existing.IsOpaqueR2 || !existing.Matches(after))
                    {
                        return null;
                    }
                }
                if (!feedback.Changed)
                {
                    return existing?.Matches(after) == true ? existing : null;
                }
                return CreateLicense(after, TextInputLicenseSource.VerifiedDirectText, priorDecision.NumericOnly);

            case ActionKind.Click or ActionKind.ClickElement:
                if (after.Accessibility.FocusedIsEditable == false)
                {
                    return null;
                }
                if (hit?.IsEditableInput == true
                    && after.Accessibility.FocusedRole is ControlRole.WebArea or ControlRole.Document
                    && feedback.Changed)
                {
                    return CreateLicense(after, TextInputLicenseSource.ClickedEditableControl, numericOnly: false);
                }
                if (existing is { IsOpaqueR2: true })
                {
                    ScreenPoint? pt = null;
                    try
                    {
                        pt = before.ResolveTarget(action);
                    }
                    catch (DiveError)
                    {
                    }
                    if (!existing.Matches(after)
                        || hit is not null
                        || action.Kind != ActionKind.Click
                        || (action.Button is not null && !string.Equals(action.Button, "left", StringComparison.Ordinal))
                        || existing.EditorBand is not ScreenRect band
                        || pt is not ScreenPoint targetPt
                        || !band.Contains(targetPt))
                    {
                        return null;
                    }
                    return existing;
                }
                return null;

            case ActionKind.Scroll or ActionKind.Drag or ActionKind.Stroke or ActionKind.Confirm or ActionKind.MouseDown or ActionKind.MouseUp:
                if (existing?.IsOpaqueR2 == true)
                {
                    return null;
                }
                return existing?.Matches(after) == true ? existing : null;

            case ActionKind.Key:
                if (existing is { IsOpaqueR2: true })
                {
                    string chordR2 = action.Keys is { Count: > 0 } r2Keys
                        ? string.Join('+', ProgressGuard.NormalizeChordTokens(r2Keys))
                        : string.Empty;
                    return (chordR2 is "BACKSPACE" or "FORWARD_DELETE" or "DELETE") && existing.Matches(after)
                        ? existing
                        : null;
                }
                string chord = action.Keys is { Count: > 0 } ks
                    ? string.Join('+', ProgressGuard.NormalizeChordTokens(ks))
                    : string.Empty;
                if (chord is "CMD+L" or "CTRL+L" or "CMD+F" or "CTRL+F" or "CMD+K" or "CTRL+K"
                    && (feedback.Evidence is ActionFeedbackEvidence.Focus or ActionFeedbackEvidence.FocusReady
                        || IsEditableFocus(after, secureEventInput)))
                {
                    return CreateLicense(after, TextInputLicenseSource.EditorFocusShortcut, numericOnly: false);
                }
                return existing?.Matches(after) == true ? existing : null;

            default:
                return existing?.Matches(after) == true ? existing : null;
        }
    }

    /// <summary>Creates a one-shot visual caret license bound to the clamped editor band.</summary>
    public static TextInputLicense MakeVisualCaretLicense(Observation frame, ScreenRect editorBand, bool isOneShot = true)
    {
        ArgumentNullException.ThrowIfNull(frame);
        return new TextInputLicense(
            frame.ProcessId,
            frame.WindowId,
            frame.Accessibility.WindowTitle,
            frame.Accessibility.FocusedRole,
            frame.Accessibility.FocusedFrame,
            TextInputLicenseSource.VisualCaretFocus,
            NumericOnly: false,
            WindowBounds: frame.EffectiveWindowBounds,
            EditorBand: editorBand,
            IsOneShot: isOneShot);
    }

    /// <summary>Creates a one-shot local edit-state license bound to the clamped editor band.</summary>
    public static TextInputLicense MakeOpaqueEditStateLicense(Observation frame, ScreenRect editorBand)
    {
        ArgumentNullException.ThrowIfNull(frame);
        return new TextInputLicense(
            frame.ProcessId,
            frame.WindowId,
            frame.Accessibility.WindowTitle,
            frame.Accessibility.FocusedRole,
            frame.Accessibility.FocusedFrame,
            TextInputLicenseSource.OpaqueLocalEditState,
            NumericOnly: false,
            WindowBounds: frame.EffectiveWindowBounds,
            EditorBand: editorBand,
            IsOneShot: true);
    }

    private static TextInputLicense CreateLicense(Observation frame, TextInputLicenseSource source, bool numericOnly) =>
        new(
            frame.ProcessId,
            frame.WindowId,
            frame.Accessibility.WindowTitle,
            frame.Accessibility.FocusedRole,
            frame.Accessibility.FocusedFrame,
            source,
            numericOnly);

    private static bool IsFocusedProtected(Observation frame)
    {
        if (frame.Accessibility.FocusedFrame is not ScreenRect focused)
        {
            return false;
        }
        return frame.Accessibility.Items.Any(i => i.IsProtectedInput && !i.Frame.Intersect(focused).IsEmpty);
    }

    private static bool LooksLikeSidebarListCell(Observation frame)
    {
        var win = frame.EffectiveWindowBounds;
        if (win.IsEmpty || frame.Accessibility.FocusedFrame is not ScreenRect f)
        {
            return false;
        }
        return f.MaxX <= win.MinX + Math.Max(260.0, win.Width * 0.34);
    }

    private static bool IsAsciiLetter(char c) => (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');

    private static bool ContainsWholeAsciiWord(string word, string lowerText)
    {
        int idx = 0;
        while ((idx = lowerText.IndexOf(word, idx, StringComparison.Ordinal)) >= 0)
        {
            bool leftOk = idx == 0 || !IsAsciiLetter(lowerText[idx - 1]);
            int end = idx + word.Length;
            bool rightOk = end >= lowerText.Length || !IsAsciiLetter(lowerText[end]);
            if (leftOk && rightOk)
            {
                return true;
            }
            idx = end;
        }
        return false;
    }

    private static bool ContainsAsciiWordPrefix(string prefix, string lowerText)
    {
        int idx = 0;
        while ((idx = lowerText.IndexOf(prefix, idx, StringComparison.Ordinal)) >= 0)
        {
            if (idx == 0 || !IsAsciiLetter(lowerText[idx - 1]))
            {
                return true;
            }
            idx += prefix.Length;
        }
        return false;
    }
}

/// <summary>
/// Pure local, deterministic, zero-LLM 1:1 native pixel visual caret and local edit-state detector
/// faithfully ported from macOS <c>Sources/VisualCaretDetector.swift</c>.
/// Supports both RGBA8 and BGRA8 capture buffers.
/// </summary>
public static class VisualCaretGate
{
    private const int DividerEdgeContrastThreshold = 7;
    private const int CaretDiffThreshold = 24;

    /// <summary>Computes a compact capture ROI covering wide multiline chat boxes (capped at 720×240).</summary>
    public static ScreenRect SuggestedCaptureRoi(
        ScreenPoint clickPoint,
        ScreenRect windowBounds,
        ScreenRect? modelHintGlobal = null)
    {
        var baseRect = new ScreenRect(clickPoint.X - 600, clickPoint.Y - 130, 720, 190);
        if (windowBounds.IsEmpty)
        {
            return CapRect(baseRect, 720, 240, clickPoint, baseRect);
        }

        var roi = baseRect.Intersect(windowBounds);
        if (roi.IsEmpty)
        {
            var clamped = new ScreenPoint(
                Math.Clamp(clickPoint.X, windowBounds.MinX, windowBounds.MaxX),
                Math.Clamp(clickPoint.Y, windowBounds.MinY, windowBounds.MaxY));
            roi = new ScreenRect(clamped.X - 600, clamped.Y - 130, 720, 190).Intersect(windowBounds);
        }
        if (roi.IsEmpty)
        {
            return ScreenRect.Empty;
        }

        if (modelHintGlobal is { IsEmpty: false } hint)
        {
            var clippedHint = hint.Intersect(windowBounds);
            if (!clippedHint.IsEmpty
                && (clippedHint.InsetBy(-120, -80).Contains(clickPoint) || !clippedHint.Intersect(roi).IsEmpty))
            {
                var padded = clippedHint.InsetBy(-12, -12).Intersect(windowBounds);
                if (!padded.IsEmpty)
                {
                    roi = roi.Union(padded).Intersect(windowBounds);
                }
            }
        }
        return CapRect(roi, 720, 240, clickPoint, windowBounds);
    }

    /// <summary>True when <paramref name="point"/> lies inside the top search/toolbar strip or top-left sidebar search box.</summary>
    public static bool IsSearchStripPoint(ScreenPoint point, ScreenRect windowBounds, double dpiScale = 1.0)
    {
        if (windowBounds.IsEmpty)
        {
            return false;
        }
        double s = dpiScale > 0 && double.IsFinite(dpiScale) ? dpiScale : 1.0;
        if (point.Y < windowBounds.MinY + 68.0 * s)
        {
            return true;
        }
        double leftStripWidth = Math.Min(260.0 * s, windowBounds.Width * 0.28);
        return point.X < windowBounds.MinX + leftStripWidth && point.Y < windowBounds.MinY + 120.0 * s;
    }

    /// <summary>Clamps <paramref name="roiGlobal"/> strictly inside the clicked sub-pane via 1D divider-line scanning.</summary>
    public static ScreenRect ClampSubPaneRoi(
        ScreenPoint clickPoint,
        PictureFrame frame,
        ScreenRect roiGlobal,
        ScreenRect? modelHintGlobal = null)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (roiGlobal.IsEmpty || roiGlobal.Width < 8 || roiGlobal.Height < 8)
        {
            return roiGlobal;
        }
        var nf = ExtractNativeFrame(frame);
        return nf is null ? roiGlobal : ClampSubPaneInternal(clickPoint, nf.Luma, nf.Width, nf.Height, roiGlobal, modelHintGlobal);
    }

    /// <summary>Detects a newly appeared vertical I-beam text caret (before=OFF, after=ON).</summary>
    public static VisualCaretState DetectCaretAppearance(
        PictureFrame before,
        PictureFrame after,
        ScreenRect roiGlobal,
        ScreenPoint clickPoint,
        ScreenRect windowBounds,
        double backingScale = 1.0,
        ScreenRect? modelHintGlobal = null,
        bool isMessagingGoal = false)
    {
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(after);
        return DetectCaret(before, after, roiGlobal, clickPoint, windowBounds, backingScale, modelHintGlobal,
            allowBlockCaret: false, isMessagingGoal, requireAppearanceInB: true, VisualCaretKind.Appeared);
    }

    /// <summary>Detects a blinking text caret toggling ON/OFF between two frames.</summary>
    public static VisualCaretState DetectCaretBlink(
        PictureFrame frameA,
        PictureFrame frameB,
        ScreenRect roiGlobal,
        ScreenPoint? clickPoint,
        ScreenRect windowBounds,
        double backingScale = 1.0,
        ScreenRect? modelHintGlobal = null,
        bool allowBlockCaret = false,
        bool isMessagingGoal = false)
    {
        ArgumentNullException.ThrowIfNull(frameA);
        ArgumentNullException.ThrowIfNull(frameB);
        return DetectCaret(frameA, frameB, roiGlobal, clickPoint, windowBounds, backingScale, modelHintGlobal,
            allowBlockCaret, isMessagingGoal, requireAppearanceInB: false, VisualCaretKind.Blinked);
    }

    /// <summary>Detects localized placeholder fade or hollow focus-ring activation inside the clamped sub-pane.</summary>
    public static VisualCaretState DetectLocalEditStateChange(
        PictureFrame before,
        PictureFrame after,
        ScreenRect roiGlobal,
        ScreenPoint clickPoint,
        ScreenRect windowBounds,
        double backingScale,
        double wholeWindowChange,
        ScreenRect? modelHintGlobal = null,
        bool isMessagingGoal = false)
    {
        ArgumentNullException.ThrowIfNull(before);
        ArgumentNullException.ThrowIfNull(after);
        if (!double.IsFinite(wholeWindowChange) || wholeWindowChange >= 0.015)
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }
        if (isMessagingGoal && IsSearchStripPoint(clickPoint, windowBounds, backingScale))
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }
        if (before.Width != after.Width || before.Height != after.Height || before.Width < 16 || before.Height < 16
            || roiGlobal.IsEmpty || roiGlobal.Width < 8 || roiGlobal.Height < 8)
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }

        var nfA = ExtractNativeFrame(before);
        var nfB = ExtractNativeFrame(after);
        if (nfA is null || nfB is null || nfA.Width != nfB.Width || nfA.Height != nfB.Height)
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }

        // Veto 1: reverse caret appearance means focus LOSS, never focus gain.
        var reverse = DetectCaretInternal(nfB, nfA, roiGlobal, clickPoint, windowBounds, backingScale, modelHintGlobal,
            allowBlockCaret: true, isMessagingGoal: false, requireAppearanceInB: true, VisualCaretKind.Appeared, after.CapturedUptimeNs);
        if (reverse.HasCaret)
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }

        int w = nfA.Width;
        int h = nfA.Height;
        double sx = w / roiGlobal.Width;
        double sy = h / roiGlobal.Height;
        if (!double.IsFinite(sx) || !double.IsFinite(sy) || sx <= 0 || sy <= 0)
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }
        double scale = Math.Max(1.0, double.IsFinite(backingScale) ? backingScale : Math.Min(sx, sy));

        var clamped = ClampSubPaneInternal(clickPoint, nfA.Luma, w, h, roiGlobal, modelHintGlobal);
        int bx0 = Math.Clamp((int)Math.Floor((clamped.MinX - roiGlobal.MinX) * sx), 0, w);
        int by0 = Math.Clamp((int)Math.Floor((clamped.MinY - roiGlobal.MinY) * sy), 0, h);
        int bx1 = Math.Clamp((int)Math.Ceiling((clamped.MaxX - roiGlobal.MinX) * sx), bx0, w);
        int by1 = Math.Clamp((int)Math.Ceiling((clamped.MaxY - roiGlobal.MinY) * sy), by0, h);
        int scrollbarInset = clamped.Width > 40 ? (int)Math.Round(18.0 * sx) : 0;
        int effBx1 = Math.Max(bx0 + 4, bx1 - scrollbarInset);
        int effW = effBx1 - bx0;
        int effH = by1 - by0;
        int totalPixels = effW * effH;
        if (effW < 8 || effH < 8 || totalPixels < 64)
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }

        var mask = new sbyte[totalPixels];
        int changed = 0, pos = 0, neg = 0;
        int allMinX = int.MaxValue, allMaxX = int.MinValue, allMinY = int.MaxValue, allMaxY = int.MinValue;
        for (int y = by0; y < by1; y++)
        {
            int row = y * w;
            int mRow = (y - by0) * effW;
            for (int x = bx0; x < effBx1; x++)
            {
                var (mag, sign) = PixelDeltaAndSign(nfA, nfB, row + x);
                if (mag >= 18)
                {
                    mask[mRow + (x - bx0)] = sign;
                    changed++;
                    if (sign > 0) pos++; else neg++;
                    if (x < allMinX) allMinX = x;
                    if (x > allMaxX) allMaxX = x;
                    if (y < allMinY) allMinY = y;
                    if (y > allMaxY) allMaxY = y;
                }
            }
        }

        int minChanged = Math.Max(6, (int)Math.Round(4.0 * scale * scale));
        if (changed < minChanged || allMinX > allMaxX || allMinY > allMaxY)
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }

        double ratio = (double)changed / totalPixels;
        if (ratio <= 0.00012 || ratio >= 0.35)
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }

        int bboxPxW = allMaxX - allMinX + 1;
        int bboxPxH = allMaxY - allMinY + 1;
        double bboxW = bboxPxW / sx;
        double bboxH = bboxPxH / sy;
        double sameSign = (double)Math.Max(pos, neg) / changed;
        var searchBounds = new PixelRect(bx0, by0, effBx1, by1);

        if (bboxW <= 6.5 && bboxH is >= 8.0 and <= 38.0)
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }
        if (bboxW <= 28.5 && bboxH <= 28.5 && (Math.Max(bboxW, bboxH) / Math.Max(1.0, Math.Min(bboxW, bboxH))) < 2.0)
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }
        if (bboxW <= 60.0 && bboxH <= 40.0 && sameSign < 0.78)
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }

        var comps = FindConnectedComponents(mask, effW, effH, bx0, by0, maxComponents: 12);
        if (comps is not null)
        {
            foreach (var c in comps)
            {
                double cwPt = c.Width / sx;
                double chPt = c.Height / sy;
                double fill = (double)c.PixelCount / Math.Max(1, c.Area);
                double compSign = (double)Math.Max(c.PosCount, c.NegCount) / Math.Max(1, c.PixelCount);
                if (cwPt <= 4.5 && chPt is >= 8.0 and <= 38.0 && (chPt / Math.Max(0.5, cwPt) >= 2.2) && fill >= 0.65 && compSign >= 0.85)
                {
                    var cRect = new PixelRect(c.MinX, c.MinY, c.MaxX + 1, c.MaxY + 1);
                    if (ComputeRgbStats(nfA.Rgba, w, [cRect]) is { } sA
                        && ComputeRgbStats(nfB.Rgba, w, [cRect]) is { } sB
                        && EstimateLocalBackground(nfA, cRect, searchBounds, sx, sy) is { } bg)
                    {
                        if (RgbMaxDist(sA.Mean, bg.Mean) > RgbMaxDist(sB.Mean, bg.Mean) + 12.0)
                        {
                            return VisualCaretState.None(after.CapturedUptimeNs);
                        }
                    }
                }
                if (cwPt <= 6.5 && chPt is >= 8.0 and <= 32.5 && (chPt / Math.Max(0.5, cwPt) >= 1.6) && fill >= 0.55)
                {
                    int rStart = Math.Min(effBx1, c.MaxX + 1 + (int)Math.Round(4.0 * sx));
                    int rEnd = Math.Min(effBx1, c.MaxX + 1 + (int)Math.Round(64.0 * sx));
                    int lEnd = Math.Max(bx0, c.MinX - (int)Math.Round(4.0 * sx));
                    int lStart = Math.Max(bx0, c.MinX - (int)Math.Round(64.0 * sx));
                    double rShift = rEnd - rStart >= 4 ? MeanMaxRgbShift(nfA, nfB, new PixelRect(rStart, c.MinY, rEnd, c.MaxY + 1)) : 0;
                    double lShift = lEnd - lStart >= 4 ? MeanMaxRgbShift(nfA, nfB, new PixelRect(lStart, c.MinY, lEnd, c.MaxY + 1)) : 0;
                    if (Math.Max(rShift, lShift) > 2.5 || comps.Count <= 2)
                    {
                        return VisualCaretState.None(after.CapturedUptimeNs);
                    }
                }
            }
        }

        var bboxRect = new PixelRect(allMinX, allMinY, allMaxX + 1, allMaxY + 1);
        bool placeholderFade = IsPlaceholderFade(nfA, nfB, mask, bx0, by0, effW, allMinX, allMaxX, allMinY, allMaxY,
            bboxPxW, bboxW, bboxH, sameSign, minChanged, bboxRect, searchBounds, sx, sy);
        bool focusRing = IsHollowFocusRing(nfA, nfB, mask, bx0, by0, effW, allMinX, allMaxX, allMinY, allMaxY,
            bboxPxW, bboxPxH, bboxW, bboxH, changed, minChanged, bboxRect, searchBounds, sx, sy);

        if (!placeholderFade && !focusRing)
        {
            return VisualCaretState.None(after.CapturedUptimeNs);
        }

        return new VisualCaretState(
            HasCaret: false,
            Kind: null,
            PointGlobal: null,
            ClampedEditorBand: clamped,
            Confidence: placeholderFade ? 0.78 : 0.74,
            ObservedUptimeNs: after.CapturedUptimeNs,
            IsActiveEditState: true,
            LocalChangedRatio: ratio);
    }

    /// <summary>
    /// End-to-end R2 verification helper: runs caret appearance, blink, and local edit-state checks,
    /// returning a one-shot <see cref="TextInputLicense"/> when positively verified and safe.
    /// </summary>
    public static TextInputLicense? VerifyAndMintLicense(
        Observation after,
        PictureFrame beforeRoi,
        PictureFrame afterRoi,
        ScreenRect roiGlobal,
        ScreenPoint clickPoint,
        double wholeWindowChange,
        string goal = "",
        ScreenRect? modelHintGlobal = null,
        bool strictMode = false,
        bool secureEventInput = false,
        IPlatformPolicy? platformPolicy = null)
    {
        ArgumentNullException.ThrowIfNull(after);
        ArgumentNullException.ThrowIfNull(beforeRoi);
        ArgumentNullException.ThrowIfNull(afterRoi);

        if (TextInputGate.Classify(after, secureEventInput: secureEventInput, platformPolicy: platformPolicy) != AxSurfaceCapability.R2VerifiedOpaqueZeroAx)
        {
            return null;
        }
        if (strictMode || TextInputGate.IsHighRiskOpaqueEnvironment(after.BundleOrAppId, after.Accessibility.WindowTitle, goal, platformPolicy))
        {
            return null;
        }

        bool isMessaging = OpaqueTaskContext.IsMessagingInputGoal(goal);
        double scale = after.DpiScale > 0 && double.IsFinite(after.DpiScale) ? after.DpiScale : 1.0;

        var appeared = DetectCaretAppearance(beforeRoi, afterRoi, roiGlobal, clickPoint, after.EffectiveWindowBounds, scale, modelHintGlobal, isMessaging);
        if (appeared.HasCaret && appeared.ClampedEditorBand is ScreenRect appBand)
        {
            return TextInputGate.MakeVisualCaretLicense(after, appBand);
        }

        // Require caret appearance ON in afterRoi so focus loss never mints a license.
        var blinked = DetectCaret(beforeRoi, afterRoi, roiGlobal, clickPoint, after.EffectiveWindowBounds, scale, modelHintGlobal,
            allowBlockCaret: false, isMessaging, requireAppearanceInB: true, VisualCaretKind.Blinked);
        if (blinked.HasCaret && blinked.ClampedEditorBand is ScreenRect blinkBand)
        {
            return TextInputGate.MakeVisualCaretLicense(after, blinkBand);
        }

        var edit = DetectLocalEditStateChange(beforeRoi, afterRoi, roiGlobal, clickPoint, after.EffectiveWindowBounds, scale, wholeWindowChange, modelHintGlobal, isMessaging);
        if (edit.IsActiveEditState && edit.ClampedEditorBand is ScreenRect editBand)
        {
            return TextInputGate.MakeOpaqueEditStateLicense(after, editBand);
        }

        return null;
    }

    /// <summary>Computes the quantized 32×12 header visual fingerprint for recipient-switch verification.</summary>
    public static HeaderVisualFingerprint? ComputeHeaderFingerprint(
        PictureFrame picture,
        ScreenRect windowBounds,
        ScreenRect? frameBounds = null,
        IImageCodecAndOcr? codec = null)
    {
        ArgumentNullException.ThrowIfNull(picture);
        var sampleRect = HeaderSampleRect(windowBounds);
        if (sampleRect.IsEmpty || picture.Width < 8 || picture.Height < 8)
        {
            return null;
        }

        var refBounds = frameBounds ?? windowBounds;
        if (refBounds.IsEmpty || refBounds.Width <= 0 || refBounds.Height <= 0)
        {
            return null;
        }

        var clipped = sampleRect.Intersect(refBounds);
        if (clipped.IsEmpty || clipped.Width < 4 || clipped.Height < 4)
        {
            return null;
        }

        if (codec is not null)
        {
            var viaCodec = codec.ComputeHeaderFingerprint(picture, clipped);
            if (viaCodec is not null)
            {
                return viaCodec;
            }
        }

        if (picture.PixelData.IsEmpty || picture.PixelData.Length < (long)picture.Width * picture.Height * 4)
        {
            return null;
        }

        double sx = (double)picture.Width / refBounds.Width;
        double sy = (double)picture.Height / refBounds.Height;
        var crop = new ScreenRect(
            (clipped.MinX - refBounds.MinX) * sx,
            (clipped.MinY - refBounds.MinY) * sy,
            clipped.Width * sx,
            clipped.Height * sy).Integral().Intersect(new ScreenRect(0, 0, picture.Width, picture.Height));
        if (crop.Width < 4 || crop.Height < 4)
        {
            return null;
        }

        bool isBgra = string.Equals(picture.PixelFormat, "BGRA8", StringComparison.OrdinalIgnoreCase);
        var span = picture.PixelData.Span;
        var luma = new byte[32 * 12];
        int rx0 = (int)crop.MinX;
        int ry0 = (int)crop.MinY;
        int rw = Math.Max(1, (int)crop.Width);
        int rh = Math.Max(1, (int)crop.Height);
        int stride = picture.Width * 4;
        for (int ty = 0; ty < 12; ty++)
        {
            int syPx = Math.Clamp(ry0 + (int)((ty + 0.5) * rh / 12.0), 0, picture.Height - 1);
            int rowOff = syPx * stride;
            for (int tx = 0; tx < 32; tx++)
            {
                int sxPx = Math.Clamp(rx0 + (int)((tx + 0.5) * rw / 32.0), 0, picture.Width - 1);
                int idx = rowOff + sxPx * 4;
                int r = isBgra ? span[idx + 2] : span[idx];
                int g = span[idx + 1];
                int b = isBgra ? span[idx] : span[idx + 2];
                byte val = (byte)((77 * r + 150 * g + 29 * b + 128) >> 8);
                luma[ty * 32 + tx] = (byte)(val & 0xFC);
            }
        }
        return new HeaderVisualFingerprint(32, 12, luma, clipped);
    }

    /// <summary>Computes the chat/title header sampling region excluding left-sidebar notification badges.</summary>
    public static ScreenRect HeaderSampleRect(ScreenRect windowBounds)
    {
        if (windowBounds.IsEmpty || windowBounds.Width < 16 || windowBounds.Height < 16)
        {
            return ScreenRect.Empty;
        }
        double xStart = windowBounds.Width >= 520 ? windowBounds.MinX + windowBounds.Width * 0.30 : windowBounds.MinX + windowBounds.Width * 0.14;
        double xEnd = windowBounds.Width >= 520 ? windowBounds.MinX + windowBounds.Width * 0.92 : windowBounds.MinX + windowBounds.Width * 0.90;
        double yStart = windowBounds.MinY + 4;
        double rawYEnd = windowBounds.MinY + Math.Min(56, windowBounds.Height * 0.12);
        double yEnd = Math.Min(windowBounds.MaxY, Math.Max(yStart + Math.Min(8, Math.Max(0, windowBounds.MaxY - yStart)), rawYEnd));
        if (xEnd <= xStart + 4 || yEnd <= yStart + 2)
        {
            return ScreenRect.Empty;
        }
        return new ScreenRect(xStart, yStart, xEnd - xStart, yEnd - yStart);
    }

    private static VisualCaretState DetectCaret(
        PictureFrame frameA,
        PictureFrame frameB,
        ScreenRect roiGlobal,
        ScreenPoint? clickPoint,
        ScreenRect windowBounds,
        double backingScale,
        ScreenRect? modelHintGlobal,
        bool allowBlockCaret,
        bool isMessagingGoal,
        bool requireAppearanceInB,
        VisualCaretKind kind)
    {
        if (frameA.Width != frameB.Width || frameA.Height != frameB.Height
            || frameA.Width < 16 || frameA.Height < 16
            || roiGlobal.IsEmpty || roiGlobal.Width < 8 || roiGlobal.Height < 8)
        {
            return VisualCaretState.None(frameB.CapturedUptimeNs);
        }
        var nfA = ExtractNativeFrame(frameA);
        var nfB = ExtractNativeFrame(frameB);
        if (nfA is null || nfB is null || nfA.Width != nfB.Width || nfA.Height != nfB.Height)
        {
            return VisualCaretState.None(frameB.CapturedUptimeNs);
        }
        return DetectCaretInternal(nfA, nfB, roiGlobal, clickPoint, windowBounds, backingScale, modelHintGlobal,
            allowBlockCaret, isMessagingGoal, requireAppearanceInB, kind, frameB.CapturedUptimeNs);
    }

    private static VisualCaretState DetectCaretInternal(
        NativeFrame nfA,
        NativeFrame nfB,
        ScreenRect roiGlobal,
        ScreenPoint? clickPoint,
        ScreenRect windowBounds,
        double backingScale,
        ScreenRect? modelHintGlobal,
        bool allowBlockCaret,
        bool isMessagingGoal,
        bool requireAppearanceInB,
        VisualCaretKind kind,
        long uptimeNs)
    {
        int w = nfA.Width;
        int h = nfA.Height;
        double sx = w / roiGlobal.Width;
        double sy = h / roiGlobal.Height;
        if (!double.IsFinite(sx) || !double.IsFinite(sy) || sx <= 0 || sy <= 0)
        {
            return VisualCaretState.None(uptimeNs);
        }
        double scale = Math.Max(1.0, double.IsFinite(backingScale) ? backingScale : Math.Min(sx, sy));

        ScreenRect clampedBand;
        if (clickPoint is ScreenPoint cp)
        {
            clampedBand = ClampSubPaneInternal(cp, nfA.Luma, w, h, roiGlobal, modelHintGlobal);
        }
        else if (modelHintGlobal is { IsEmpty: false } hint)
        {
            var inter = roiGlobal.Intersect(hint);
            clampedBand = (inter.Width >= 24 && inter.Height >= 16) ? inter : roiGlobal;
        }
        else
        {
            clampedBand = roiGlobal;
        }

        int bx0 = Math.Clamp((int)Math.Floor((clampedBand.MinX - roiGlobal.MinX) * sx), 0, w);
        int by0 = Math.Clamp((int)Math.Floor((clampedBand.MinY - roiGlobal.MinY) * sy), 0, h);
        int bx1 = Math.Clamp((int)Math.Ceiling((clampedBand.MaxX - roiGlobal.MinX) * sx), bx0, w);
        int by1 = Math.Clamp((int)Math.Ceiling((clampedBand.MaxY - roiGlobal.MinY) * sy), by0, h);
        int bandW = bx1 - bx0;
        int bandH = by1 - by0;
        if (bandW < 8 || bandH < 8)
        {
            return VisualCaretState.None(uptimeNs);
        }

        // Guard 1a: Dual luma + maxRGB delta >= 24.
        int maxChangedCap = Math.Max(512, (int)Math.Ceiling(800.0 * scale * scale));
        var mask = new sbyte[bandW * bandH];
        int changedCount = 0;
        for (int y = by0; y < by1; y++)
        {
            int row = y * w;
            int mRow = (y - by0) * bandW;
            for (int x = bx0; x < bx1; x++)
            {
                var (mag, sign) = PixelDeltaAndSign(nfA, nfB, row + x);
                if (mag >= CaretDiffThreshold)
                {
                    mask[mRow + (x - bx0)] = sign;
                    changedCount++;
                    if (changedCount > maxChangedCap)
                    {
                        return VisualCaretState.None(uptimeNs);
                    }
                }
            }
        }
        if (changedCount == 0)
        {
            return VisualCaretState.None(uptimeNs);
        }

        var components = FindConnectedComponents(mask, bandW, bandH, bx0, by0, maxComponents: 4);
        if (components is null || components.Count == 0)
        {
            return VisualCaretState.None(uptimeNs);
        }

        var primary = components[0];
        for (int i = 1; i < components.Count; i++)
        {
            if (components[i].PixelCount > primary.PixelCount)
            {
                primary = components[i];
            }
        }

        int secondaryMinPx = Math.Max(2, (int)Math.Ceiling(scale));
        int maxSecondaryTotal = Math.Max(3, (int)Math.Ceiling(1.5 * scale * scale));
        int secondaryTotal = 0;
        foreach (var c in components)
        {
            if (ReferenceEquals(c, primary)) continue;
            if (c.PixelCount >= secondaryMinPx) return VisualCaretState.None(uptimeNs);
            secondaryTotal += c.PixelCount;
            if (secondaryTotal > maxSecondaryTotal) return VisualCaretState.None(uptimeNs);
        }

        // Guard 1b: Uniform polarity >= 0.85.
        double sameSign = (double)Math.Max(primary.PosCount, primary.NegCount) / Math.Max(1, primary.PixelCount);
        if (sameSign < 0.85)
        {
            return VisualCaretState.None(uptimeNs);
        }

        // Guard 2: Physical geometry (1-3pt x 8-38pt vertical bar, or optional block caret).
        int cw = primary.Width;
        int ch = primary.Height;
        int minH = Math.Max(1, (int)(8.0 * scale));
        int maxH = Math.Max(minH, (int)(38.0 * scale));
        if (ch < minH || ch > maxH)
        {
            return VisualCaretState.None(uptimeNs);
        }

        double fillRatio = (double)primary.PixelCount / Math.Max(1, primary.Area);
        int maxIBeamW = Math.Max(6, (int)Math.Ceiling(3.0 * scale));
        bool isIBeam = cw >= 1 && cw <= maxIBeamW && ((double)ch / cw >= 2.5) && fillRatio >= 0.78;
        bool isBlock = false;
        if (allowBlockCaret)
        {
            int minBlockW = Math.Max(5, (int)Math.Floor(5.0 * scale));
            int maxBlockW = Math.Max(minBlockW, (int)Math.Ceiling(14.0 * scale));
            isBlock = cw >= minBlockW && cw <= maxBlockW && fillRatio >= 0.70;
        }
        if (!isIBeam && !isBlock)
        {
            return VisualCaretState.None(uptimeNs);
        }

        // Guard 3: Right-edge scrollbar exclusion (18pt).
        double candMaxXGlobal = roiGlobal.MinX + (primary.MaxX + 1) / sx;
        double candMidXGlobal = roiGlobal.MinX + (primary.MinX + cw * 0.5) / sx;
        double candMidYGlobal = roiGlobal.MinY + (primary.MinY + ch * 0.5) / sy;
        if (clampedBand.MaxX - candMaxXGlobal < 18.0 || clampedBand.MaxX - candMidXGlobal < 18.0)
        {
            return VisualCaretState.None(uptimeNs);
        }

        // Guard 4: RGB-aware ON/OFF contrast + local background well.
        var strokeRect = new PixelRect(primary.MinX, primary.MinY, primary.MaxX + 1, primary.MaxY + 1);
        var searchBounds = new PixelRect(bx0, by0, bx1, by1);
        if (ComputeRgbStats(nfA.Rgba, w, [strokeRect]) is not { } statsA
            || ComputeRgbStats(nfB.Rgba, w, [strokeRect]) is not { } statsB
            || EstimateLocalBackground(nfA, strokeRect, searchBounds, sx, sy) is not { } bgA
            || EstimateLocalBackground(nfB, strokeRect, searchBounds, sx, sy) is not { } bgB)
        {
            return VisualCaretState.None(uptimeNs);
        }

        double contrastA = RgbMaxDist(statsA.Mean, bgA.Mean);
        double contrastB = RgbMaxDist(statsB.Mean, bgB.Mean);
        if (requireAppearanceInB)
        {
            if (contrastB <= contrastA + 12.0 || contrastA > 20.0)
            {
                return VisualCaretState.None(uptimeNs);
            }
        }
        else if (Math.Max(contrastA, contrastB) < 20.0
                 || Math.Abs(contrastA - contrastB) < 12.0
                 || Math.Min(contrastA, contrastB) > 20.0)
        {
            return VisualCaretState.None(uptimeNs);
        }

        var offFrame = contrastA <= contrastB ? nfA : nfB;
        var offBg = contrastA <= contrastB ? bgA : bgB;
        double offStd = contrastA <= contrastB ? statsA.MaxStd : statsB.MaxStd;
        if (offBg.Coverage < 0.40)
        {
            return VisualCaretState.None(uptimeNs);
        }
        if (offStd > 5.5 && FractionMatchingRgb(offFrame.Rgba, w, strokeRect, offBg.Mean, 14.0) < 0.72)
        {
            return VisualCaretState.None(uptimeNs);
        }

        // Guard 5: Neighbor row-highlight veto (<= 2.5 mean maxRGB shift).
        int rightStart = Math.Min(bx1, primary.MaxX + 1 + (int)Math.Round(4.0 * sx));
        int rightEnd = Math.Min(bx1, primary.MaxX + 1 + (int)Math.Round(64.0 * sx));
        if (rightEnd - rightStart >= Math.Max(4, (int)Math.Round(4.0 * sx)))
        {
            if (MeanMaxRgbShift(nfA, nfB, new PixelRect(rightStart, primary.MinY, rightEnd, primary.MaxY + 1)) > 2.5)
            {
                return VisualCaretState.None(uptimeNs);
            }
        }
        else
        {
            int leftEnd = Math.Max(bx0, primary.MinX - (int)Math.Round(4.0 * sx));
            int leftStart = Math.Max(bx0, primary.MinX - (int)Math.Round(64.0 * sx));
            if (leftEnd - leftStart >= Math.Max(4, (int)Math.Round(4.0 * sx))
                && MeanMaxRgbShift(nfA, nfB, new PixelRect(leftStart, primary.MinY, leftEnd, primary.MaxY + 1)) > 2.5)
            {
                return VisualCaretState.None(uptimeNs);
            }
        }

        var ptGlobal = new ScreenPoint(candMidXGlobal, candMidYGlobal);
        if (isMessagingGoal && IsSearchStripPoint(ptGlobal, windowBounds, backingScale))
        {
            return VisualCaretState.None(uptimeNs);
        }

        double confidence = Math.Clamp(0.75 + Math.Min(0.24, Math.Abs(contrastB - contrastA) / 200.0), 0.75, 0.99);
        return new VisualCaretState(
            HasCaret: true,
            Kind: kind,
            PointGlobal: ptGlobal,
            ClampedEditorBand: clampedBand,
            Confidence: confidence,
            ObservedUptimeNs: uptimeNs);
    }

    private static ScreenRect CapRect(ScreenRect rect, double maxW, double maxH, ScreenPoint anchor, ScreenRect bounds)
    {
        double x = rect.MinX, y = rect.MinY, w = rect.Width, h = rect.Height;
        if (w > maxW)
        {
            double minX = Math.Min(x, anchor.X - maxW * (600.0 / 720.0));
            minX = Math.Max(x, Math.Min(minX, rect.MaxX - maxW));
            if (anchor.X < minX + 16) minX = anchor.X - 16;
            if (anchor.X > minX + maxW - 16) minX = anchor.X - maxW + 16;
            minX = Math.Max(bounds.MinX, Math.Min(minX, bounds.MaxX - maxW));
            x = minX;
            w = Math.Min(maxW, bounds.Width);
        }
        if (h > maxH)
        {
            double minY = Math.Min(y, anchor.Y - maxH * 0.65);
            minY = Math.Max(y, Math.Min(minY, rect.MaxY - maxH));
            if (anchor.Y < minY + 16) minY = anchor.Y - 16;
            if (anchor.Y > minY + maxH - 16) minY = anchor.Y - maxH + 16;
            minY = Math.Max(bounds.MinY, Math.Min(minY, bounds.MaxY - maxH));
            y = minY;
            h = Math.Min(maxH, bounds.Height);
        }
        return new ScreenRect(x, y, w, h).Intersect(bounds);
    }

    private static ScreenRect ClampSubPaneInternal(
        ScreenPoint clickPoint, byte[] luma, int w, int h, ScreenRect roiGlobal, ScreenRect? modelHintGlobal)
    {
        if (w < 16 || h < 16 || roiGlobal.IsEmpty)
        {
            return roiGlobal;
        }
        double sx = w / roiGlobal.Width;
        double sy = h / roiGlobal.Height;
        if (!double.IsFinite(sx) || !double.IsFinite(sy) || sx <= 0 || sy <= 0)
        {
            return roiGlobal;
        }

        int clickX = Math.Clamp((int)Math.Round((clickPoint.X - roiGlobal.MinX) * sx), 0, w - 1);
        int clickY = Math.Clamp((int)Math.Round((clickPoint.Y - roiGlobal.MinY) * sy), 0, h - 1);
        int marginX = Math.Max(4, (int)Math.Round(4.0 * sx));
        int marginY = Math.Max(4, (int)Math.Round(4.0 * sy));
        int minW = Math.Max(12, (int)Math.Round(24.0 * sx));
        int minH = Math.Max(10, (int)Math.Round(16.0 * sy));
        int[] steps = Math.Min(sx, sy) >= 1.5 ? [1, 2] : [1];

        int leftX = 0, rightX = w, topY = 0, bottomY = h;
        int minVert1 = Math.Max((int)Math.Ceiling(h * 0.40), Math.Min((int)Math.Ceiling(h * 0.72), (int)Math.Round(42.0 * sy)));
        if (ScanVertical(luma, w, clickX - marginX, 0, -1, 0, h, minVert1, steps) is int fl && rightX - fl >= minW) leftX = fl;
        if (ScanVertical(luma, w, clickX + marginX, w - 1, 1, 0, h, minVert1, steps) is int fr && fr - leftX >= minW) rightX = fr;

        int minHoriz = Math.Max(16, (int)Math.Ceiling((rightX - leftX) * 0.40));
        if (ScanHorizontal(luma, w, h, clickY - marginY, 0, -1, leftX, rightX, minHoriz, steps) is int ft && bottomY - ft >= minH) topY = ft;
        if (ScanHorizontal(luma, w, h, clickY + marginY, h - 1, 1, leftX, rightX, minHoriz, steps) is int fb && fb - topY >= minH) bottomY = fb;

        int spanH = bottomY - topY;
        if (spanH < h && spanH >= 16)
        {
            int minVert3 = Math.Max((int)Math.Ceiling(spanH * 0.70), Math.Min((int)Math.Ceiling(spanH * 0.80), (int)Math.Round(42.0 * sy)));
            if (ScanVertical(luma, w, clickX - marginX, leftX, -1, topY, bottomY, minVert3, steps) is int fl3 && rightX - fl3 >= minW) leftX = Math.Max(leftX, fl3);
            if (ScanVertical(luma, w, clickX + marginX, rightX - 1, 1, topY, bottomY, minVert3, steps) is int fr3 && fr3 - leftX >= minW) rightX = Math.Min(rightX, fr3);
        }

        var clamped = new ScreenRect(
            roiGlobal.MinX + leftX / sx,
            roiGlobal.MinY + topY / sy,
            Math.Max(1, rightX - leftX) / sx,
            Math.Max(1, bottomY - topY) / sy).Intersect(roiGlobal);
        if (clamped.IsEmpty) clamped = roiGlobal;

        if (modelHintGlobal is { IsEmpty: false } hint)
        {
            var inter = clamped.Intersect(hint);
            if (inter.Width >= 40 && inter.Height >= 20)
            {
                clamped = inter;
            }
        }
        return clamped;
    }

    private static int? ScanHorizontal(byte[] luma, int w, int h, int startY, int limitY, int dir, int x0, int x1, int minRun, int[] steps)
    {
        if (x1 - x0 < minRun || (dir < 0 ? startY < limitY : startY > limitY)) return null;
        for (int y = startY; dir < 0 ? y >= limitY : y <= limitY; y += dir)
        {
            foreach (int step in steps)
            {
                int innerY = y - dir * step;
                if ((uint)innerY >= (uint)h) continue;
                if (HasEdgeRun(luma, w, y * w, innerY * w, 1, x0, x1, minRun))
                {
                    return dir < 0 ? Math.Min(startY, y + step) : Math.Max(startY + 1, y - (step - 1));
                }
            }
        }
        return null;
    }

    private static int? ScanVertical(byte[] luma, int w, int startX, int limitX, int dir, int y0, int y1, int minRun, int[] steps)
    {
        if (y1 - y0 < minRun || (dir < 0 ? startX < limitX : startX > limitX)) return null;
        for (int x = startX; dir < 0 ? x >= limitX : x <= limitX; x += dir)
        {
            foreach (int step in steps)
            {
                int innerX = x - dir * step;
                if ((uint)innerX >= (uint)w) continue;
                if (HasEdgeRun(luma, w, x, innerX, w, y0, y1, minRun))
                {
                    return dir < 0 ? Math.Min(startX, x + step) : Math.Max(startX + 1, x - (step - 1));
                }
            }
        }
        return null;
    }

    private static bool HasEdgeRun(byte[] luma, int _, int baseA, int baseB, int stride, int start, int end, int minRun)
    {
        int posRun = 0, negRun = 0, posGap = 0, negGap = 0;
        int? lastPos = null, lastNeg = null;
        const int maxGap = 2;
        for (int i = start; i < end; i++)
        {
            int cur = luma[baseA + i * stride];
            int diff = cur - luma[baseB + i * stride];

            if (diff >= DividerEdgeContrastThreshold && (!lastPos.HasValue || Math.Abs(cur - lastPos.Value) <= 8))
            {
                posRun++; posGap = 0; lastPos = cur;
                if (posRun >= minRun) return true;
            }
            else if (posRun > 0 && posGap < maxGap) { posGap++; }
            else if (diff >= DividerEdgeContrastThreshold) { posRun = 1; posGap = 0; lastPos = cur; if (posRun >= minRun) return true; }
            else { posRun = 0; posGap = 0; lastPos = null; }

            if (diff <= -DividerEdgeContrastThreshold && (!lastNeg.HasValue || Math.Abs(cur - lastNeg.Value) <= 8))
            {
                negRun++; negGap = 0; lastNeg = cur;
                if (negRun >= minRun) return true;
            }
            else if (negRun > 0 && negGap < maxGap) { negGap++; }
            else if (diff <= -DividerEdgeContrastThreshold) { negRun = 1; negGap = 0; lastNeg = cur; if (negRun >= minRun) return true; }
            else { negRun = 0; negGap = 0; lastNeg = null; }
        }
        return false;
    }

    private static bool IsPlaceholderFade(
        NativeFrame nfA, NativeFrame nfB, sbyte[] mask, int bx0, int by0, int effW,
        int minX, int maxX, int minY, int maxY, int bboxPxW, double bboxW, double bboxH,
        double sameSign, int minChanged, PixelRect bboxRect, PixelRect searchBounds, double sx, double sy)
    {
        if (bboxW < 24.0 || bboxH < 5.0 || bboxH > 28.0 || (bboxW / bboxH) < 2.0 || sameSign < 0.85)
        {
            return false;
        }
        if (bboxW >= 36.0 && bboxH >= 8.0)
        {
            int edgePx = Math.Max(2, Math.Min((int)Math.Round(6.0 * sx), bboxPxW / 4));
            var mid = new PixelRect(minX + edgePx, minY, maxX + 1 - edgePx, maxY + 1);
            if (!mid.IsEmpty)
            {
                double midShift = MeanMaxRgbShift(nfA, nfB, mid);
                double lShift = MeanMaxRgbShift(nfA, nfB, new PixelRect(minX, minY, minX + edgePx, maxY + 1));
                double rShift = MeanMaxRgbShift(nfA, nfB, new PixelRect(maxX + 1 - edgePx, minY, maxX + 1, maxY + 1));
                if (midShift > 0.5 && Math.Max(lShift, rShift) >= Math.Max(45.0, midShift * 2.2))
                {
                    return false;
                }
            }
        }
        if (EstimateLocalBackground(nfB, bboxRect, searchBounds, sx, sy) is not { Coverage: >= 0.35 } bg)
        {
            return false;
        }

        double distASum = 0, distBSum = 0;
        int closer = 0, count = 0;
        for (int y = minY; y <= maxY; y++)
        {
            int row = y * nfA.Width;
            int mRow = (y - by0) * effW;
            for (int x = minX; x <= maxX; x++)
            {
                if (mask[mRow + (x - bx0)] == 0) continue;
                int b = (row + x) * 4;
                double dA = RgbMaxDist(new RgbMean(nfA.Rgba[b], nfA.Rgba[b + 1], nfA.Rgba[b + 2]), bg.Mean);
                double dB = RgbMaxDist(new RgbMean(nfB.Rgba[b], nfB.Rgba[b + 1], nfB.Rgba[b + 2]), bg.Mean);
                distASum += dA;
                distBSum += dB;
                if (dB + 8.0 < dA) closer++;
                count++;
            }
        }
        return count >= minChanged && (distASum / count) > (distBSum / count) + 12.0 && ((double)closer / count) >= 0.85;
    }

    private static bool IsHollowFocusRing(
        NativeFrame nfA, NativeFrame nfB, sbyte[] mask, int bx0, int by0, int effW,
        int minX, int maxX, int minY, int maxY, int bboxPxW, int bboxPxH, double bboxW, double bboxH,
        int changed, int minChanged, PixelRect bboxRect, PixelRect searchBounds, double sx, double sy)
    {
        if (bboxW < 60.0 || bboxH < 20.0)
        {
            return false;
        }
        int bx = Math.Min(Math.Max(2, (int)Math.Ceiling(4.5 * sx)), Math.Max(1, bboxPxW / 4));
        int by = Math.Min(Math.Max(2, (int)Math.Ceiling(4.5 * sy)), Math.Max(1, bboxPxH / 4));
        int inX0 = minX + bx, inX1 = maxX + 1 - bx, inY0 = minY + by, inY1 = maxY + 1 - by;
        if (inX1 <= inX0 || inY1 <= inY0)
        {
            return false;
        }

        int interiorArea = (inX1 - inX0) * (inY1 - inY0);
        int interiorChanged = 0, perimChanged = 0, perimPos = 0, perimNeg = 0;
        var topCols = new bool[bboxPxW];
        var bottomCols = new bool[bboxPxW];
        var leftRows = new bool[bboxPxH];
        var rightRows = new bool[bboxPxH];

        for (int y = minY; y <= maxY; y++)
        {
            int mRow = (y - by0) * effW;
            bool isTop = y < minY + by;
            bool isBottom = y >= maxY + 1 - by;
            int ry = y - minY;
            for (int x = minX; x <= maxX; x++)
            {
                sbyte sign = mask[mRow + (x - bx0)];
                if (sign == 0) continue;
                bool isLeft = x < minX + bx;
                bool isRight = x >= maxX + 1 - bx;
                if (isTop || isBottom || isLeft || isRight)
                {
                    perimChanged++;
                    if (sign > 0) perimPos++; else perimNeg++;
                    int rx = x - minX;
                    if (isTop) topCols[rx] = true;
                    if (isBottom) bottomCols[rx] = true;
                    if (isLeft) leftRows[ry] = true;
                    if (isRight) rightRows[ry] = true;
                }
                else
                {
                    interiorChanged++;
                }
            }
        }

        if (perimChanged < minChanged
            || (double)interiorChanged / Math.Max(1, interiorArea) >= 0.08
            || (double)perimChanged / changed < 0.72
            || (double)Math.Max(perimPos, perimNeg) / perimChanged < 0.78)
        {
            return false;
        }

        int activeEdges = 0;
        if ((double)topCols.Count(static v => v) / bboxPxW >= 0.50) activeEdges++;
        if ((double)bottomCols.Count(static v => v) / bboxPxW >= 0.50) activeEdges++;
        if ((double)leftRows.Count(static v => v) / bboxPxH >= 0.50) activeEdges++;
        if ((double)rightRows.Count(static v => v) / bboxPxH >= 0.50) activeEdges++;
        if (activeEdges < 2)
        {
            return false;
        }

        var interiorRect = new PixelRect(inX0, inY0, inX1, inY1);
        RgbMean bgMean;
        if (ComputeRgbStats(nfA.Rgba, nfA.Width, [interiorRect]) is { } ib) bgMean = ib.Mean;
        else if (EstimateLocalBackground(nfA, bboxRect, searchBounds, sx, sy) is { } eb) bgMean = eb.Mean;
        else return false;

        double sumA = 0, sumB = 0;
        for (int y = minY; y <= maxY; y++)
        {
            int row = y * nfA.Width;
            int mRow = (y - by0) * effW;
            bool isTop = y < minY + by;
            bool isBottom = y >= maxY + 1 - by;
            for (int x = minX; x <= maxX; x++)
            {
                if (mask[mRow + (x - bx0)] == 0) continue;
                bool isLeft = x < minX + bx;
                bool isRight = x >= maxX + 1 - bx;
                if (!isTop && !isBottom && !isLeft && !isRight) continue;
                int b = (row + x) * 4;
                sumA += RgbMaxDist(new RgbMean(nfA.Rgba[b], nfA.Rgba[b + 1], nfA.Rgba[b + 2]), bgMean);
                sumB += RgbMaxDist(new RgbMean(nfB.Rgba[b], nfB.Rgba[b + 1], nfB.Rgba[b + 2]), bgMean);
            }
        }
        return (sumB / perimChanged) > (sumA / perimChanged) + 8.0;
    }

    private static NativeFrame? ExtractNativeFrame(PictureFrame frame)
    {
        int w = frame.Width;
        int h = frame.Height;
        if (w < 1 || h < 1 || w > 8192 || h > 4096 || frame.PixelData.IsEmpty)
        {
            return null;
        }
        long expected = (long)w * h * 4;
        if (frame.PixelData.Length < expected)
        {
            return null;
        }

        bool isBgra = string.Equals(frame.PixelFormat, "BGRA8", StringComparison.OrdinalIgnoreCase);
        var src = frame.PixelData.Span;
        var rgba = new byte[w * h * 4];
        var luma = new byte[w * h];
        for (int i = 0; i < w * h; i++)
        {
            int b = i * 4;
            byte r = isBgra ? src[b + 2] : src[b];
            byte g = src[b + 1];
            byte bl = isBgra ? src[b] : src[b + 2];
            rgba[b] = r;
            rgba[b + 1] = g;
            rgba[b + 2] = bl;
            rgba[b + 3] = src[b + 3];
            luma[i] = (byte)((77 * r + 150 * g + 29 * bl + 128) >> 8);
        }
        return new NativeFrame(rgba, luma, w, h);
    }

    private static (int Mag, sbyte Sign) PixelDeltaAndSign(NativeFrame a, NativeFrame b, int idx)
    {
        int dLuma = b.Luma[idx] - a.Luma[idx];
        int p = idx * 4;
        int dr = b.Rgba[p] - a.Rgba[p];
        int dg = b.Rgba[p + 1] - a.Rgba[p + 1];
        int db = b.Rgba[p + 2] - a.Rgba[p + 2];
        int absR = Math.Abs(dr), absG = Math.Abs(dg), absB = Math.Abs(db);
        int maxRgb = Math.Max(absR, Math.Max(absG, absB));
        int absLuma = Math.Abs(dLuma);
        int mag = Math.Max(absLuma, maxRgb);
        sbyte sign;
        if (absLuma * 2 >= maxRgb)
        {
            sign = dLuma >= 0 ? (sbyte)1 : (sbyte)-1;
        }
        else
        {
            int dominant = (absG >= absR && absG >= absB) ? dg : (absR >= absB ? dr : db);
            sign = dominant >= 0 ? (sbyte)1 : (sbyte)-1;
        }
        return (mag, sign);
    }

    private static List<Component>? FindConnectedComponents(sbyte[] mask, int bandW, int bandH, int originX, int originY, int maxComponents)
    {
        var visited = new bool[bandW * bandH];
        var queue = new Queue<int>(64);
        var components = new List<Component>(maxComponents);
        for (int ly = 0; ly < bandH; ly++)
        {
            for (int lx = 0; lx < bandW; lx++)
            {
                int start = ly * bandW + lx;
                if (mask[start] == 0 || visited[start]) continue;
                visited[start] = true;
                queue.Clear();
                queue.Enqueue(start);
                int minX = lx, maxX = lx, minY = ly, maxY = ly, pos = 0, neg = 0;
                while (queue.Count > 0)
                {
                    int cur = queue.Dequeue();
                    int cy = cur / bandW;
                    int cx = cur - cy * bandW;
                    if (mask[cur] > 0) pos++; else neg++;
                    if (cx < minX) minX = cx;
                    if (cx > maxX) maxX = cx;
                    if (cy < minY) minY = cy;
                    if (cy > maxY) maxY = cy;

                    int ny0 = Math.Max(0, cy - 1), ny1 = Math.Min(bandH - 1, cy + 1);
                    int nx0 = Math.Max(0, cx - 1), nx1 = Math.Min(bandW - 1, cx + 1);
                    for (int ny = ny0; ny <= ny1; ny++)
                    {
                        int nRow = ny * bandW;
                        for (int nx = nx0; nx <= nx1; nx++)
                        {
                            int nIdx = nRow + nx;
                            if (mask[nIdx] != 0 && !visited[nIdx])
                            {
                                visited[nIdx] = true;
                                queue.Enqueue(nIdx);
                            }
                        }
                    }
                }
                components.Add(new Component(originX + minX, originY + minY, originX + maxX, originY + maxY, pos + neg, pos, neg));
                if (components.Count > maxComponents) return null;
            }
        }
        return components;
    }

    private static double RgbMaxDist(RgbMean a, RgbMean b) =>
        Math.Max(Math.Abs(a.R - b.R), Math.Max(Math.Abs(a.G - b.G), Math.Abs(a.B - b.B)));

    private static (RgbMean Mean, double MaxStd)? ComputeRgbStats(byte[] rgba, int width, ReadOnlySpan<PixelRect> rects)
    {
        int count = 0;
        double sumR = 0, sumG = 0, sumB = 0;
        foreach (var r in rects)
        {
            if (r.IsEmpty) continue;
            for (int y = r.Y0; y < r.Y1; y++)
            {
                int row = y * width;
                for (int x = r.X0; x < r.X1; x++)
                {
                    int b = (row + x) * 4;
                    sumR += rgba[b]; sumG += rgba[b + 1]; sumB += rgba[b + 2]; count++;
                }
            }
        }
        if (count == 0) return null;
        double inv = 1.0 / count;
        var mean = new RgbMean(sumR * inv, sumG * inv, sumB * inv);
        double varR = 0, varG = 0, varB = 0;
        foreach (var r in rects)
        {
            if (r.IsEmpty) continue;
            for (int y = r.Y0; y < r.Y1; y++)
            {
                int row = y * width;
                for (int x = r.X0; x < r.X1; x++)
                {
                    int b = (row + x) * 4;
                    double dr = rgba[b] - mean.R, dg = rgba[b + 1] - mean.G, db = rgba[b + 2] - mean.B;
                    varR += dr * dr; varG += dg * dg; varB += db * db;
                }
            }
        }
        return (mean, Math.Max(Math.Sqrt(varR * inv), Math.Max(Math.Sqrt(varG * inv), Math.Sqrt(varB * inv))));
    }

    private static double FractionMatchingRgb(byte[] rgba, int width, PixelRect rect, RgbMean refColor, double tolerance)
    {
        if (rect.IsEmpty) return 0;
        int matched = 0, total = 0;
        for (int y = rect.Y0; y < rect.Y1; y++)
        {
            int row = y * width;
            for (int x = rect.X0; x < rect.X1; x++)
            {
                int b = (row + x) * 4;
                double d = Math.Max(Math.Abs(rgba[b] - refColor.R), Math.Max(Math.Abs(rgba[b + 1] - refColor.G), Math.Abs(rgba[b + 2] - refColor.B)));
                if (d <= tolerance) matched++;
                total++;
            }
        }
        return total > 0 ? (double)matched / total : 0;
    }

    private static (RgbMean Mean, double Coverage)? EstimateLocalBackground(NativeFrame frame, PixelRect target, PixelRect bounds, double sx, double sy)
    {
        int gapX = Math.Max(1, (int)Math.Round(sx));
        int gapY = Math.Max(1, (int)Math.Round(sy));
        int bandW = Math.Max(3, (int)Math.Round(4.0 * sx));
        int bandH = Math.Max(3, (int)Math.Round(4.0 * sy));
        int minW = Math.Max(2, (int)Math.Round(2.0 * sx));
        int minH = Math.Max(2, (int)Math.Round(2.0 * sy));

        PixelRect[] strips =
        [
            new(Math.Max(bounds.X0, target.X0 - gapX - bandW), target.Y0, Math.Max(bounds.X0, target.X0 - gapX), target.Y1),
            new(Math.Min(bounds.X1, target.X1 + gapX), target.Y0, Math.Min(bounds.X1, target.X1 + gapX + bandW), target.Y1),
            new(target.X0, Math.Max(bounds.Y0, target.Y0 - gapY - bandH), target.X1, Math.Max(bounds.Y0, target.Y0 - gapY)),
            new(target.X0, Math.Min(bounds.Y1, target.Y1 + gapY), target.X1, Math.Min(bounds.Y1, target.Y1 + gapY + bandH)),
        ];

        (RgbMean Mean, double MaxStd)? quietest = null;
        for (int i = 0; i < strips.Length; i++)
        {
            var s = strips[i];
            bool ok = i < 2 ? (s.Width >= minW && s.Height >= 2) : (s.Height >= minH && s.Width >= 2);
            if (!ok) continue;
            if (ComputeRgbStats(frame.Rgba, frame.Width, [s]) is { MaxStd: <= 4.5 } stats)
            {
                if (quietest is null || stats.MaxStd < quietest.Value.MaxStd)
                {
                    quietest = stats;
                }
            }
        }
        if (quietest is { } q)
        {
            return (q.Mean, 1.0);
        }

        int padX = Math.Max(8, (int)Math.Round(14.0 * sx));
        int padY = Math.Max(8, (int)Math.Round(14.0 * sy));
        var halo = new PixelRect(
            Math.Max(bounds.X0, target.X0 - padX),
            Math.Max(bounds.Y0, target.Y0 - padY),
            Math.Min(bounds.X1, target.X1 + padX),
            Math.Min(bounds.Y1, target.Y1 + padY));
        var counts = new Dictionary<int, int>(64);
        int total = 0;
        for (int y = halo.Y0; y < halo.Y1; y++)
        {
            int row = y * frame.Width;
            bool inY = y >= target.Y0 && y < target.Y1;
            for (int x = halo.X0; x < halo.X1; x++)
            {
                if (inY && x >= target.X0 && x < target.X1) continue;
                int b = (row + x) * 4;
                int key = ((frame.Rgba[b] >> 3) << 10) | ((frame.Rgba[b + 1] >> 3) << 5) | (frame.Rgba[b + 2] >> 3);
                counts[key] = counts.TryGetValue(key, out int c) ? c + 1 : 1;
                total++;
            }
        }
        if (total == 0 || counts.Count == 0) return null;

        int bestKey = 0, bestCount = -1;
        foreach (var (k, v) in counts)
        {
            if (v > bestCount) { bestCount = v; bestKey = k; }
        }
        double cr = ((bestKey >> 10) & 0x1F) * 8 + 4;
        double cg = ((bestKey >> 5) & 0x1F) * 8 + 4;
        double cb = (bestKey & 0x1F) * 8 + 4;

        double sumR = 0, sumG = 0, sumB = 0;
        int near = 0;
        for (int y = halo.Y0; y < halo.Y1; y++)
        {
            int row = y * frame.Width;
            bool inY = y >= target.Y0 && y < target.Y1;
            for (int x = halo.X0; x < halo.X1; x++)
            {
                if (inY && x >= target.X0 && x < target.X1) continue;
                int b = (row + x) * 4;
                double r = frame.Rgba[b], g = frame.Rgba[b + 1], bl = frame.Rgba[b + 2];
                if (Math.Abs(r - cr) <= 12 && Math.Abs(g - cg) <= 12 && Math.Abs(bl - cb) <= 12)
                {
                    sumR += r; sumG += g; sumB += bl; near++;
                }
            }
        }
        if (near == 0) return null;
        double inv = 1.0 / near;
        return (new RgbMean(sumR * inv, sumG * inv, sumB * inv), (double)near / total);
    }

    private static double MeanMaxRgbShift(NativeFrame a, NativeFrame b, PixelRect rect)
    {
        if (rect.IsEmpty) return 0;
        long sum = 0;
        int count = 0;
        for (int y = rect.Y0; y < rect.Y1; y++)
        {
            int row = y * a.Width;
            for (int x = rect.X0; x < rect.X1; x++)
            {
                int p = (row + x) * 4;
                int dr = Math.Abs(b.Rgba[p] - a.Rgba[p]);
                int dg = Math.Abs(b.Rgba[p + 1] - a.Rgba[p + 1]);
                int db = Math.Abs(b.Rgba[p + 2] - a.Rgba[p + 2]);
                sum += Math.Max(dr, Math.Max(dg, db));
                count++;
            }
        }
        return count > 0 ? (double)sum / count : 0;
    }

    private readonly record struct PixelRect(int X0, int Y0, int X1, int Y1)
    {
        public int Width => Math.Max(0, X1 - X0);
        public int Height => Math.Max(0, Y1 - Y0);
        public bool IsEmpty => X0 >= X1 || Y0 >= Y1;
    }

    private readonly record struct RgbMean(double R, double G, double B);

    private sealed record NativeFrame(byte[] Rgba, byte[] Luma, int Width, int Height);

    private sealed record Component(int MinX, int MinY, int MaxX, int MaxY, int PixelCount, int PosCount, int NegCount)
    {
        public int Width => MaxX - MinX + 1;
        public int Height => MaxY - MinY + 1;
        public int Area => Width * Height;
    }
}
