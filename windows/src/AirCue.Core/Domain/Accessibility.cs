namespace AirCue.Core.Domain;

/// <summary>
/// Normalized cross-platform UI control role unifying macOS AX roles and Windows UIA ControlType IDs.
/// </summary>
public enum ControlRole
{
    /// <summary>Unknown or unmapped role.</summary>
    Unknown,
    /// <summary>Root application element.</summary>
    Application,
    /// <summary>Top-level window.</summary>
    Window,
    /// <summary>Title bar chrome.</summary>
    TitleBar,
    /// <summary>Dialog/modal window.</summary>
    Dialog,
    /// <summary>Pane/container.</summary>
    Pane,
    /// <summary>Generic grouping container.</summary>
    Group,
    /// <summary>Document/page surface.</summary>
    Document,
    /// <summary>Embedded web content root.</summary>
    WebArea,
    /// <summary>Push button.</summary>
    Button,
    /// <summary>Radio button.</summary>
    RadioButton,
    /// <summary>Check box.</summary>
    CheckBox,
    /// <summary>Toggle switch.</summary>
    Switch,
    /// <summary>Pop-up / dropdown button.</summary>
    PopUpButton,
    /// <summary>Split/menu button.</summary>
    MenuButton,
    /// <summary>Menu item.</summary>
    MenuItem,
    /// <summary>Menu bar item.</summary>
    MenuBarItem,
    /// <summary>Hyperlink.</summary>
    Link,
    /// <summary>Disclosure triangle / expander.</summary>
    DisclosureTriangle,
    /// <summary>Tab item.</summary>
    Tab,
    /// <summary>Tab container.</summary>
    TabGroup,
    /// <summary>Range slider.</summary>
    Slider,
    /// <summary>List container.</summary>
    List,
    /// <summary>Table/data grid container.</summary>
    Table,
    /// <summary>Row inside table/list/tree.</summary>
    Row,
    /// <summary>Cell inside table/data grid.</summary>
    Cell,
    /// <summary>Tree view container.</summary>
    Tree,
    /// <summary>Tree item node.</summary>
    TreeItem,
    /// <summary>Single-line editable text box.</summary>
    TextField,
    /// <summary>Multi-line editable text area.</summary>
    TextArea,
    /// <summary>Search input field.</summary>
    SearchField,
    /// <summary>Editable or selectable combo box.</summary>
    ComboBox,
    /// <summary>Date picker field.</summary>
    DateField,
    /// <summary>Time picker field.</summary>
    TimeField,
    /// <summary>Non-editable static text label.</summary>
    StaticText,
    /// <summary>Image/icon element.</summary>
    Image,
    /// <summary>Scrollable viewport container.</summary>
    ScrollArea,
    /// <summary>Toolbar strip.</summary>
    ToolBar,
    /// <summary>Status bar strip.</summary>
    StatusBar,
    /// <summary>Progress bar/indicator.</summary>
    ProgressIndicator,
    /// <summary>Protected password/PIN input field (never expose bounds, label, or value).</summary>
    SecureTextField,
}

/// <summary>Mapping and classification helpers for <see cref="ControlRole"/>.</summary>
public static class ControlRoleExtensions
{
    /// <summary>True for non-password editable text input roles.</summary>
    public static bool IsEditableInput(this ControlRole role) =>
        role is ControlRole.TextField or ControlRole.SearchField or ControlRole.ComboBox or ControlRole.TextArea;

    /// <summary>True for password/protected inputs.</summary>
    public static bool IsProtectedInput(this ControlRole role) => role == ControlRole.SecureTextField;

    /// <summary>True for opaque container/shell roles lacking direct field focus semantics.</summary>
    public static bool IsOpaqueShellRole(this ControlRole role) =>
        role is ControlRole.Unknown or ControlRole.Window or ControlRole.Group or ControlRole.Application or ControlRole.Pane;

    /// <summary>
    /// Converts a normalized <see cref="ControlRole"/> to the canonical role string understood
    /// by the shared Rust policy engine (<c>Core/src/lib.rs</c>).
    /// </summary>
    public static string ToCanonicalAxName(this ControlRole role) => role switch
    {
        ControlRole.Application => "AXApplication",
        ControlRole.Window or ControlRole.Dialog => "AXWindow",
        ControlRole.TitleBar => "AXGroup",
        ControlRole.Pane or ControlRole.Group => "AXGroup",
        ControlRole.Document or ControlRole.WebArea => "AXWebArea",
        ControlRole.Button => "AXButton",
        ControlRole.RadioButton => "AXRadioButton",
        ControlRole.CheckBox => "AXCheckBox",
        ControlRole.Switch => "AXSwitch",
        ControlRole.PopUpButton => "AXPopUpButton",
        ControlRole.MenuButton => "AXMenuButton",
        ControlRole.MenuItem => "AXMenuItem",
        ControlRole.MenuBarItem => "AXMenuBarItem",
        ControlRole.Link => "AXLink",
        ControlRole.DisclosureTriangle => "AXDisclosureTriangle",
        ControlRole.Tab => "AXTab",
        ControlRole.TabGroup => "AXTabGroup",
        ControlRole.Slider => "AXSlider",
        ControlRole.List => "AXList",
        ControlRole.Table => "AXTable",
        ControlRole.Row or ControlRole.TreeItem => "AXRow",
        ControlRole.Cell => "AXCell",
        ControlRole.Tree => "AXOutline",
        ControlRole.TextField => "AXTextField",
        ControlRole.TextArea => "AXTextArea",
        ControlRole.SearchField => "AXSearchField",
        ControlRole.ComboBox => "AXComboBox",
        ControlRole.DateField => "AXDateField",
        ControlRole.TimeField => "AXTimeField",
        ControlRole.StaticText => "AXStaticText",
        ControlRole.Image => "AXImage",
        ControlRole.ScrollArea => "AXScrollArea",
        ControlRole.ToolBar => "AXToolbar",
        ControlRole.StatusBar => "AXGroup",
        ControlRole.ProgressIndicator => "AXProgressIndicator",
        ControlRole.SecureTextField => "AXSecureTextField",
        _ => "AXUnknown",
    };

    /// <summary>
    /// Maps a Windows UI Automation <c>UIA_*ControlTypeId</c> integer (50000..50040) to <see cref="ControlRole"/>
    /// without referencing any Windows SDK assembly.
    /// </summary>
    public static ControlRole FromUiaControlTypeId(int controlTypeId, bool isPassword = false)
    {
        if (isPassword)
        {
            return ControlRole.SecureTextField;
        }

        return controlTypeId switch
        {
            50000 => ControlRole.Button,          // UIA_ButtonControlTypeId
            50001 => ControlRole.DateField,       // UIA_CalendarControlTypeId
            50002 => ControlRole.CheckBox,        // UIA_CheckBoxControlTypeId
            50003 => ControlRole.ComboBox,        // UIA_ComboBoxControlTypeId
            50004 => ControlRole.TextField,       // UIA_EditControlTypeId
            50005 => ControlRole.Link,            // UIA_HyperlinkControlTypeId
            50006 => ControlRole.Image,           // UIA_ImageControlTypeId
            50007 => ControlRole.Row,             // UIA_ListItemControlTypeId
            50008 => ControlRole.List,            // UIA_ListControlTypeId
            50009 => ControlRole.MenuBarItem,     // UIA_MenuControlTypeId
            50010 => ControlRole.MenuBarItem,     // UIA_MenuBarControlTypeId
            50011 => ControlRole.MenuItem,        // UIA_MenuItemControlTypeId
            50012 => ControlRole.ProgressIndicator,// UIA_ProgressBarControlTypeId
            50013 => ControlRole.RadioButton,     // UIA_RadioButtonControlTypeId
            50014 => ControlRole.ScrollArea,      // UIA_ScrollBarControlTypeId
            50015 => ControlRole.Slider,          // UIA_SliderControlTypeId
            50016 => ControlRole.Slider,          // UIA_SpinnerControlTypeId
            50017 => ControlRole.StatusBar,       // UIA_StatusBarControlTypeId
            50018 => ControlRole.TabGroup,        // UIA_TabControlTypeId
            50019 => ControlRole.Tab,             // UIA_TabItemControlTypeId
            50020 => ControlRole.StaticText,      // UIA_TextControlTypeId
            50021 => ControlRole.ToolBar,         // UIA_ToolBarControlTypeId
            50024 => ControlRole.Tree,            // UIA_TreeControlTypeId
            50025 => ControlRole.TreeItem,        // UIA_TreeItemControlTypeId
            50026 => ControlRole.Group,           // UIA_CustomControlTypeId
            50027 => ControlRole.Group,           // UIA_GroupControlTypeId
            50029 => ControlRole.Row,             // UIA_DataGridControlTypeId item fallback
            50030 => ControlRole.Document,        // UIA_DocumentControlTypeId
            50031 => ControlRole.MenuButton,      // UIA_SplitButtonControlTypeId
            50032 => ControlRole.Window,          // UIA_WindowControlTypeId
            50033 => ControlRole.Pane,            // UIA_PaneControlTypeId
            50034 => ControlRole.Row,             // UIA_HeaderControlTypeId
            50035 => ControlRole.Button,          // UIA_HeaderItemControlTypeId
            50036 => ControlRole.Table,           // UIA_TableControlTypeId
            50037 => ControlRole.TitleBar,        // UIA_TitleBarControlTypeId
            50040 => ControlRole.DisclosureTriangle,// UIA_SemanticZoomControlTypeId
            _ => ControlRole.Unknown,
        };
    }
}

/// <summary>
/// Snapshot-local accessibility node mirroring macOS <c>AXItem</c> in <c>Sources/Accessibility.swift</c>.
/// No live UIA/COM reference may ever be stored here or survive across awaits.
/// </summary>
public sealed record AccessibilityItem(
    int Id,
    ControlRole Role,
    string Label,
    ScreenRect Frame,
    bool CanPress,
    bool WindowControl = false,
    bool IsEnabled = true,
    bool IsPassword = false,
    string RawRole = "",
    string AutomationId = "",
    bool ValuePatternAvailable = false,
    bool TextPatternAvailable = false,
    long? RuntimeIdentityHash = null)
{
    /// <summary>True when this element accepts direct text entry.</summary>
    public bool IsEditableInput => !IsPassword && Role.IsEditableInput();

    /// <summary>True when this element represents a password or protected credential input.</summary>
    public bool IsProtectedInput => IsPassword || Role.IsProtectedInput();

    /// <summary>Effective canonical role string for Rust review checks.</summary>
    public string CanonicalRoleName => IsProtectedInput ? "AXSecureTextField" : Role.ToCanonicalAxName();

    /// <summary>
    /// Creates a minimal protected marker without leaking the real control's bounds, label, or COM identity.
    /// </summary>
    public static AccessibilityItem ProtectedInput(ScreenPoint point) =>
        new(
            Id: 0,
            Role: ControlRole.SecureTextField,
            Label: string.Empty,
            Frame: new ScreenRect(point.X, point.Y, 1, 1),
            CanPress: false,
            WindowControl: false,
            IsEnabled: true,
            IsPassword: true,
            RawRole: "AXSecureTextField");

    /// <summary>Mirrors <c>AXItem.corresponds(to:)</c> for freshly hit-tested elements in a validated window.</summary>
    public bool CorrespondsTo(AccessibilityItem other)
    {
        if (IsProtectedInput || other.IsProtectedInput
            || Role != other.Role
            || !Frame.CloseTo(other.Frame, 1.0)
            || CanPress != other.CanPress
            || WindowControl != other.WindowControl)
        {
            return false;
        }

        if (Equals(other) || (RuntimeIdentityHash.HasValue && RuntimeIdentityHash == other.RuntimeIdentityHash && Label == other.Label))
        {
            return true;
        }

        if (Role is ControlRole.TextField or ControlRole.SearchField or ControlRole.ComboBox)
        {
            return Label == other.Label || Label.Length == 0 || other.Label.Length == 0;
        }

        return Label.Length > 0 && Label == other.Label;
    }

    /// <summary>Mirrors <c>AXItem.containsChildHit(_:)</c>.</summary>
    public bool ContainsChildHit(AccessibilityItem other)
    {
        if (WindowControl || other.WindowControl)
        {
            return false;
        }

        bool validOuter = Role is ControlRole.Row or ControlRole.Cell or ControlRole.Button
            or ControlRole.Tab or ControlRole.RadioButton or ControlRole.Link or ControlRole.Group or ControlRole.TreeItem;
        bool validInner = other.Role is ControlRole.TextField or ControlRole.StaticText or ControlRole.Cell
            or ControlRole.Image or ControlRole.Group or ControlRole.Link or ControlRole.Button;
        if (!validOuter || !validInner || !Frame.InsetBy(-4, -4).Contains(other.Frame))
        {
            return false;
        }

        double outerArea = Math.Max(1.0, Frame.Width * Frame.Height);
        double innerArea = Math.Max(0.0, other.Frame.Width * other.Frame.Height);
        bool strictlySmallerChild = innerArea <= outerArea * 0.85;
        bool compatibleLabel = Label.Length == 0 || other.Label.Length == 0
            || string.Equals(Label, other.Label, StringComparison.Ordinal)
            || Label.Contains(other.Label, StringComparison.OrdinalIgnoreCase)
            || other.Label.Contains(Label, StringComparison.OrdinalIgnoreCase);
        return Role != other.Role || compatibleLabel || strictlySmallerChild;
    }

    /// <summary>Mirrors <c>AXItem.sameHit(_:_:)</c>.</summary>
    public static bool SameHit(AccessibilityItem? a, AccessibilityItem? b) =>
        (a is not null && b is not null)
            ? (a.CorrespondsTo(b) || a.ContainsChildHit(b) || b.ContainsChildHit(a))
            : (a is null && b is null);

    /// <summary>Mirrors <c>AXItem.linkAppearedOrDisappeared(_:_:at:)</c>.</summary>
    public static bool LinkAppearedOrDisappeared(AccessibilityItem? oldItem, AccessibilityItem? newItem, ScreenPoint point)
    {
        if ((oldItem is null) != (newItem is null))
        {
            var link = oldItem ?? newItem!;
            return link.Role == ControlRole.Link && !link.WindowControl && link.Frame.Contains(point);
        }

        if (oldItem is not null && newItem is not null
            && oldItem.Role == ControlRole.Link && newItem.Role == ControlRole.Link
            && !oldItem.WindowControl && !newItem.WindowControl
            && (oldItem.Label.Length == 0 || newItem.Label.Length == 0 || oldItem.Label == newItem.Label)
            && oldItem.Frame.Contains(point) && newItem.Frame.Contains(point))
        {
            return true;
        }

        return false;
    }

    /// <summary>Mirrors <c>AXItem.controlHydrated(_:_:at:)</c> after pixel-patch stability is verified.</summary>
    public static bool ControlHydrated(AccessibilityItem? oldItem, AccessibilityItem? newItem, ScreenPoint point)
    {
        if (oldItem?.IsProtectedInput == true || newItem?.IsProtectedInput == true)
        {
            return false;
        }

        if (LinkAppearedOrDisappeared(oldItem, newItem, point))
        {
            return true;
        }

        if ((oldItem is null) != (newItem is null))
        {
            var item = oldItem ?? newItem!;
            return !item.WindowControl && item.Frame.InsetBy(-6, -6).Contains(point);
        }

        if (oldItem is not null && newItem is not null
            && !oldItem.WindowControl && !newItem.WindowControl
            && oldItem.Frame.InsetBy(-6, -6).Contains(point)
            && newItem.Frame.InsetBy(-6, -6).Contains(point))
        {
            bool rotatingPlaceholder = oldItem.IsEditableInput && newItem.IsEditableInput && oldItem.Frame.CloseTo(newItem.Frame, 6);
            bool innerInputChild = (oldItem.IsEditableInput && newItem.Role is ControlRole.StaticText or ControlRole.Group or ControlRole.Image && oldItem.Frame.InsetBy(-4, -4).Contains(newItem.Frame))
                || (newItem.IsEditableInput && oldItem.Role is ControlRole.StaticText or ControlRole.Group or ControlRole.Image && newItem.Frame.InsetBy(-4, -4).Contains(oldItem.Frame));
            bool compatible = rotatingPlaceholder || innerInputChild
                || oldItem.Label.Length == 0 || newItem.Label.Length == 0
                || string.Equals(oldItem.Label, newItem.Label, StringComparison.Ordinal)
                || oldItem.Label.Contains(newItem.Label, StringComparison.OrdinalIgnoreCase)
                || newItem.Label.Contains(oldItem.Label, StringComparison.OrdinalIgnoreCase)
                || !oldItem.Frame.CloseTo(newItem.Frame, 6);
            return compatible;
        }

        return false;
    }

    /// <summary>Produces a non-PII diagnostic describing which structural property changed.</summary>
    public static string DescribeDiff(AccessibilityItem? a, AccessibilityItem? b)
    {
        if (a is null || b is null)
        {
            return $"{(a?.CanonicalRoleName ?? "none")}→{(b?.CanonicalRoleName ?? "none")}";
        }

        var changes = new List<string>(5);
        if (!a.Frame.CloseTo(b.Frame, 1.0)) changes.Add("rect");
        if (a.Label != b.Label) changes.Add("label");
        if (a.CanPress != b.CanPress) changes.Add("press");
        if (a.WindowControl != b.WindowControl) changes.Add("window");
        if (a.RuntimeIdentityHash != b.RuntimeIdentityHash) changes.Add("id");
        return $"{a.CanonicalRoleName}→{b.CanonicalRoleName} {string.Join(',', changes)}";
    }
}

/// <summary>
/// Local-only fingerprint of a non-editable label mirroring macOS <c>AXReadout</c>.
/// Stores only a digest and geometry, never raw text or password values.
/// </summary>
public sealed record AccessibilityReadout(
    ControlRole Role,
    ScreenRect Frame,
    int Digest,
    bool IsTimerLike)
{
    /// <summary>Creates a readout fingerprint from already-filtered label text.</summary>
    public static AccessibilityReadout FromText(ControlRole role, ScreenRect frame, string text) =>
        new(role, frame, StringComparer.Ordinal.GetHashCode(text), LooksLikeTimer(text));

    private static readonly string[] TimerAffixes = ["上午", "下午", "am", "pm"];

    /// <summary>Rejects live clocks and media playback timers while preserving numeric expressions.</summary>
    public static bool LooksLikeTimer(string raw)
    {
        string s = TextRedaction.Trimmed(raw).Replace('：', ':');
        if (s.Length == 0 || s.Length > 32)
        {
            return false;
        }

        foreach (string prefix in TimerAffixes)
        {
            if (s.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            {
                s = TextRedaction.Trimmed(s[prefix.Length..]);
                break;
            }
        }
        foreach (string suffix in TimerAffixes)
        {
            if (s.EndsWith(suffix, StringComparison.OrdinalIgnoreCase))
            {
                s = TextRedaction.Trimmed(s[..^suffix.Length]);
                break;
            }
        }

        if (s.Contains('/'))
        {
            string[] halves = s.Split('/');
            if (halves.Length == 2
                && IsSingleClockOrDuration(TextRedaction.Trimmed(halves[0]))
                && IsSingleClockOrDuration(TextRedaction.Trimmed(halves[1])))
            {
                return true;
            }
        }

        return IsSingleClockOrDuration(s);
    }

    private static bool IsSingleClockOrDuration(string raw)
    {
        string s = TextRedaction.Trimmed(raw);
        if (s.Length == 0)
        {
            return false;
        }
        if (s[0] is '-' or '−')
        {
            s = TextRedaction.Trimmed(s[1..]);
        }

        if (s.Contains(':'))
        {
            string[] parts = s.Split(':');
            if (parts.Length is not (2 or 3))
            {
                return false;
            }
            if (parts[0].Length is < 1 or > 2 || !IsAllAsciiDigits(parts[0]))
            {
                return false;
            }
            for (int i = 1; i < parts.Length - 1; i++)
            {
                if (parts[i].Length != 2 || !IsAllAsciiDigits(parts[i]))
                {
                    return false;
                }
            }
            string[] secParts = parts[^1].Split('.');
            if (secParts.Length is not (1 or 2) || secParts[0].Length != 2 || !IsAllAsciiDigits(secParts[0]))
            {
                return false;
            }
            if (secParts.Length == 2 && (secParts[1].Length is < 1 or > 3 || !IsAllAsciiDigits(secParts[1])))
            {
                return false;
            }
            return true;
        }

        string compact = new(s.Where(c => !char.IsWhiteSpace(c)).Select(char.ToLowerInvariant).ToArray());
        if (compact.EndsWith('s') || compact.EndsWith('秒'))
        {
            string body = compact[..^1];
            if (body.Length is >= 1 and <= 3 && IsAllAsciiDigits(body))
            {
                return true;
            }
            int mIdx = body.IndexOf('m');
            if (mIdx >= 0)
            {
                string mins = body[..mIdx];
                string secs = body[(mIdx + 1)..];
                if (mins.Length is >= 1 and <= 2 && secs.Length is >= 1 and <= 2
                    && IsAllAsciiDigits(mins) && IsAllAsciiDigits(secs))
                {
                    return true;
                }
            }
        }

        return false;
    }

    private static bool IsAllAsciiDigits(string value) =>
        value.Length > 0 && value.All(c => c is >= '0' and <= '9');
}

/// <summary>
/// Per-observation accessibility snapshot mirroring macOS <c>AXContext</c>.
/// </summary>
public sealed record AccessibilityContext(
    string WindowTitle,
    ScreenRect? WindowFrame,
    IReadOnlyList<AccessibilityItem> Items,
    ControlRole FocusedRole,
    bool Secure,
    ScreenRect? FocusedFrame,
    IReadOnlyList<ScreenRect>? ScrollAreas = null,
    bool? FocusedIsEmpty = null,
    bool? FocusedIsEditable = null,
    IReadOnlyList<ScreenRect>? TextRegions = null,
    IReadOnlyList<AccessibilityReadout>? Readouts = null,
    bool Readable = true,
    bool TraversalComplete = true,
    bool FocusQueryClean = true,
    bool HasNonShellNode = false,
    bool FocusedEditableAncestor = false,
    int WindowControlCount = 0,
    string FocusedRawRole = "")
{
    /// <summary>Effective canonical role string for the focused node.</summary>
    public string FocusedCanonicalRole =>
        !string.IsNullOrEmpty(FocusedRawRole) ? FocusedRawRole : FocusedRole.ToCanonicalAxName();

    /// <summary>Returns an empty unreadable context (fail-closed when <paramref name="secure"/> is true).</summary>
    public static AccessibilityContext Empty(bool secure = false) =>
        new(
            WindowTitle: string.Empty,
            WindowFrame: null,
            Items: [],
            FocusedRole: ControlRole.Unknown,
            Secure: secure,
            FocusedFrame: null,
            ScrollAreas: [],
            TextRegions: [],
            Readouts: [],
            Readable: false,
            TraversalComplete: false,
            FocusQueryClean: false);
}
