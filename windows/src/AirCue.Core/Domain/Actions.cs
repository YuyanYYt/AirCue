using System.Text.Json.Serialization;

namespace AirCue.Core.Domain;

/// <summary>
/// Canonical action kinds mirroring macOS <c>Kind</c> in <c>Sources/Domain.swift</c>
/// and Rust <c>Action</c> tags in <c>Core/src/lib.rs</c>.
/// </summary>
[JsonConverter(typeof(ActionKindJsonConverter))]
public enum ActionKind
{
    /// <summary>Pointer click at normalized coordinates.</summary>
    Click,

    /// <summary>Click an accessibility element by snapshot-local ID.</summary>
    ClickElement,

    /// <summary>Move pointer (absolute or relative).</summary>
    Move,

    /// <summary>Press and hold pointer button to confirm a hold gesture.</summary>
    Confirm,

    /// <summary>Release held mouse buttons/modifiers.</summary>
    Release,

    /// <summary>Press mouse button down without releasing.</summary>
    MouseDown,

    /// <summary>Release mouse button.</summary>
    MouseUp,

    /// <summary>Drag pointer from <see cref="Action.From"/> to <see cref="Action.To"/>.</summary>
    Drag,

    /// <summary>Scroll viewport at coordinates.</summary>
    Scroll,

    /// <summary>Inspect a screen position without mutating state.</summary>
    Inspect,

    /// <summary>Press a keyboard key or shortcut chord.</summary>
    Key,

    /// <summary>Enter Unicode text into the focused input.</summary>
    Text,

    /// <summary>Scoped search or URL navigation.</summary>
    Search,

    /// <summary>Activate (bring to foreground) an application.</summary>
    Activate,

    /// <summary>Close tab, window, or application.</summary>
    Close,

    /// <summary>Wait for a duration in milliseconds.</summary>
    Wait,

    /// <summary>Complete task with summary and optional evidence.</summary>
    Done,

    /// <summary>Ask the user a clarifying or approval question.</summary>
    Ask,

    /// <summary>Draw an overlay annotation.</summary>
    Annotate,

    /// <summary>Clear all overlay annotations.</summary>
    ClearAnnotations,

    /// <summary>Execute a local shell command through <c>IShellExecutor</c>.</summary>
    Shell,

    /// <summary>Multi-point pointer stroke/path drag.</summary>
    Stroke,

    /// <summary>Continuously follow a moving visual target (optionally holding pointer button).</summary>
    Follow,
}

/// <summary>
/// System menu semantics mirroring macOS <c>MenuIntent</c> in <c>Sources/Shortcuts.swift</c>.
/// </summary>
public enum MenuIntent
{
    /// <summary>Quit application.</summary>
    Quit,
    /// <summary>Close foreground window.</summary>
    CloseWindow,
    /// <summary>Close active tab.</summary>
    CloseTab,
    /// <summary>Open find.</summary>
    Find,
    /// <summary>Open find bar.</summary>
    OpenFind,
    /// <summary>Find next occurrence.</summary>
    FindNext,
    /// <summary>Find previous occurrence.</summary>
    FindPrevious,
    /// <summary>Split media clip.</summary>
    SplitClip,
    /// <summary>Undo.</summary>
    Undo,
    /// <summary>Redo.</summary>
    Redo,
    /// <summary>Copy selection.</summary>
    Copy,
    /// <summary>Cut selection.</summary>
    Cut,
    /// <summary>Paste clipboard.</summary>
    Paste,
    /// <summary>Select all.</summary>
    SelectAll,
    /// <summary>Save active document.</summary>
    Save,
    /// <summary>Refresh current view.</summary>
    Refresh,
    /// <summary>Open a new tab.</summary>
    NewTab,
    /// <summary>Reopen last closed tab.</summary>
    ReopenTab,
    /// <summary>Open a new window.</summary>
    NewWindow,
    /// <summary>Focus browser address bar.</summary>
    AddressBar,
    /// <summary>Open preferences/settings.</summary>
    Preferences,
    /// <summary>Minimize foreground window.</summary>
    Minimize,
    /// <summary>Hide application.</summary>
    Hide,
    /// <summary>Navigate back.</summary>
    Back,
    /// <summary>Navigate forward.</summary>
    Forward,
    /// <summary>Zoom view in.</summary>
    ZoomIn,
    /// <summary>Zoom view out.</summary>
    ZoomOut,
    /// <summary>Reset zoom to actual size.</summary>
    ActualSize,
}

/// <summary>Helper extensions for <see cref="MenuIntent"/>.</summary>
public static class MenuIntentExtensions
{
    /// <summary>True for non-destructive editing/navigation intents.</summary>
    public static bool IsEditing(this MenuIntent intent) =>
        intent is not (MenuIntent.Quit or MenuIntent.CloseWindow or MenuIntent.CloseTab or MenuIntent.Find);

    /// <summary>Localized Chinese description matching macOS <c>MenuIntent.description</c>.</summary>
    public static string GetDescription(this MenuIntent intent) => intent switch
    {
        MenuIntent.Quit => "退出应用",
        MenuIntent.CloseWindow => "关闭窗口",
        MenuIntent.CloseTab => "关闭标签页",
        MenuIntent.Find => "查找",
        MenuIntent.OpenFind => "打开查找",
        MenuIntent.FindNext => "查找下一个",
        MenuIntent.FindPrevious => "查找上一个",
        MenuIntent.SplitClip => "分割片段",
        MenuIntent.Undo => "撤销",
        MenuIntent.Redo => "重做",
        MenuIntent.Copy => "复制",
        MenuIntent.Cut => "剪切",
        MenuIntent.Paste => "粘贴",
        MenuIntent.SelectAll => "全选",
        MenuIntent.Save => "保存",
        MenuIntent.Refresh => "刷新",
        MenuIntent.NewTab => "新建标签页",
        MenuIntent.ReopenTab => "恢复关闭的标签页",
        MenuIntent.NewWindow => "新建窗口",
        MenuIntent.AddressBar => "聚焦地址栏",
        MenuIntent.Preferences => "打开偏好设置",
        MenuIntent.Minimize => "最小化窗口",
        MenuIntent.Hide => "隐藏应用",
        MenuIntent.Back => "返回上一页",
        MenuIntent.Forward => "前进下一页",
        MenuIntent.ZoomIn => "放大视图",
        MenuIntent.ZoomOut => "缩小视图",
        MenuIntent.ActualSize => "实际大小",
        _ => intent.ToString(),
    };

    /// <summary>
    /// Standard fallback shortcut chord for <paramref name="platform"/>.
    /// Destructive or app-specific intents return <c>null</c>.
    /// </summary>
    public static IReadOnlyList<string>? GetStandardFallback(this MenuIntent intent, PlatformMode platform)
    {
        bool win = platform == PlatformMode.Windows;
        string mod = win ? "CTRL" : "CMD";
        return intent switch
        {
            MenuIntent.OpenFind => new[] { mod, "F" },
            MenuIntent.FindNext => win ? new[] { "F3" } : new[] { "CMD", "G" },
            MenuIntent.FindPrevious => win ? new[] { "SHIFT", "F3" } : new[] { "CMD", "SHIFT", "G" },
            MenuIntent.Undo => new[] { mod, "Z" },
            MenuIntent.Redo => win ? new[] { "CTRL", "Y" } : new[] { "CMD", "SHIFT", "Z" },
            MenuIntent.Copy => new[] { mod, "C" },
            MenuIntent.SelectAll => new[] { mod, "A" },
            MenuIntent.Save => new[] { mod, "S" },
            MenuIntent.Refresh => new[] { mod, "R" },
            MenuIntent.NewTab => new[] { mod, "T" },
            MenuIntent.ReopenTab => new[] { mod, "SHIFT", "T" },
            MenuIntent.NewWindow => new[] { mod, "N" },
            MenuIntent.AddressBar => new[] { mod, "L" },
            MenuIntent.Preferences => new[] { mod, "," },
            MenuIntent.Minimize => win ? null : new[] { "CMD", "M" },
            MenuIntent.Hide => win ? null : new[] { "CMD", "H" },
            MenuIntent.Back => win ? new[] { "ALT", "LEFT" } : new[] { "CMD", "[" },
            MenuIntent.Forward => win ? new[] { "ALT", "RIGHT" } : new[] { "CMD", "]" },
            MenuIntent.ZoomIn => new[] { mod, "=" },
            MenuIntent.ZoomOut => new[] { mod, "-" },
            MenuIntent.ActualSize => new[] { mod, "0" },
            _ => null,
        };
    }
}

/// <summary>Target scope for <see cref="ActionKind.Close"/> actions.</summary>
[JsonConverter(typeof(CloseTargetJsonConverter))]
public enum CloseTarget
{
    /// <summary>Close the active tab.</summary>
    Tab,
    /// <summary>Close the active window.</summary>
    Window,
    /// <summary>Quit the target application.</summary>
    App,
}

/// <summary>Helper extensions for <see cref="CloseTarget"/>.</summary>
public static class CloseTargetExtensions
{
    /// <summary>Maps close target to its canonical <see cref="MenuIntent"/>.</summary>
    public static MenuIntent ToMenuIntent(this CloseTarget target) => target switch
    {
        CloseTarget.Tab => MenuIntent.CloseTab,
        CloseTarget.Window => MenuIntent.CloseWindow,
        CloseTarget.App => MenuIntent.Quit,
        _ => MenuIntent.CloseWindow,
    };

    /// <summary>Localized description matching macOS <c>CloseTarget.title</c>.</summary>
    public static string GetTitle(this CloseTarget target) => target.ToMenuIntent().GetDescription();
}

/// <summary>Action risk classification returned by the Rust core safety reviewer.</summary>
[JsonConverter(typeof(RiskLevelJsonConverter))]
public enum RiskLevel
{
    /// <summary>Low-risk reversible operation.</summary>
    Low,
    /// <summary>Medium-risk operation that may modify state or require context checks.</summary>
    Medium,
    /// <summary>High-risk or destructive operation requiring explicit confirmation or blocking.</summary>
    High,
}

/// <summary>Helper extensions for <see cref="RiskLevel"/>.</summary>
public static class RiskLevelExtensions
{
    /// <summary>Localized risk badge matching macOS <c>RiskLevel.label</c>.</summary>
    public static string GetLabel(this RiskLevel level) => level switch
    {
        RiskLevel.Low => "低风险",
        RiskLevel.Medium => "中风险",
        RiskLevel.High => "高风险",
        _ => "中风险",
    };
}

/// <summary>Search scope for <see cref="ActionKind.Search"/> actions.</summary>
[JsonConverter(typeof(ModelSearchScopeJsonConverter))]
public enum ModelSearchScope
{
    /// <summary>Web-wide browser search.</summary>
    Web,
    /// <summary>Direct navigation to a validated HTTP(S) host/URL.</summary>
    Navigate,
    /// <summary>In-site search on the current web page.</summary>
    Page,
    /// <summary>Search inside a native desktop application.</summary>
    App,
}

/// <summary>Helper extensions for <see cref="ModelSearchScope"/>.</summary>
public static class ModelSearchScopeExtensions
{
    /// <summary>Localized scope title matching macOS <c>ModelSearchScope.title</c>.</summary>
    public static string GetTitle(this ModelSearchScope scope) => scope switch
    {
        ModelSearchScope.Web => "全网搜索",
        ModelSearchScope.Navigate => "访问网站",
        ModelSearchScope.Page => "站内搜索",
        ModelSearchScope.App => "应用内搜索",
        _ => "应用内搜索",
    };
}

/// <summary>Completion status reported by <see cref="ActionKind.Done"/> actions.</summary>
[JsonConverter(typeof(CompletionClaimJsonConverter))]
public enum CompletionClaim
{
    /// <summary>Verified against post-action state.</summary>
    Verified,
    /// <summary>Intermediate progress achieved.</summary>
    Progress,
    /// <summary>Task requires replanning.</summary>
    Replan,
    /// <summary>Outcome could not be independently verified.</summary>
    Unverified,
    /// <summary>Ambient/untargeted audio ignored.</summary>
    AmbientIgnored,
}

/// <summary>Overlay annotation shape mirroring macOS <c>AnnotationShape</c>.</summary>
[JsonConverter(typeof(AnnotationShapeJsonConverter))]
public enum AnnotationShape
{
    /// <summary>Rectangular highlight box.</summary>
    Box,
    /// <summary>Circular/elliptical highlight.</summary>
    Circle,
    /// <summary>Directional arrow indicator.</summary>
    Arrow,
}

/// <summary>
/// Renderable overlay annotation item mirroring macOS <c>AnnotationItem</c>.
/// </summary>
public sealed record AnnotationItem(
    Guid Id,
    ScreenRect Rect,
    AnnotationShape Shape = AnnotationShape.Box,
    string Label = "",
    DateTimeOffset CreatedAt = default)
{
    /// <summary>Creates an annotation item with a newly generated ID and current UTC timestamp.</summary>
    public static AnnotationItem Create(ScreenRect rect, AnnotationShape shape = AnnotationShape.Box, string label = "") =>
        new(Guid.NewGuid(), rect, shape, label, DateTimeOffset.UtcNow);
}

/// <summary>Background canvas drawing sub-commands mirroring macOS <c>BackgroundCommand</c>.</summary>
public abstract record BackgroundCommand
{
    /// <summary>Enable background overlay with the given color.</summary>
    public sealed record On(string Color) : BackgroundCommand;
    /// <summary>Disable background overlay.</summary>
    public sealed record Off() : BackgroundCommand;
    /// <summary>Move background brush cursor.</summary>
    public sealed record Move(UnitPoint Point) : BackgroundCommand;
    /// <summary>Begin background brush stroke.</summary>
    public sealed record Down() : BackgroundCommand;
    /// <summary>End background brush stroke.</summary>
    public sealed record Up() : BackgroundCommand;
}

/// <summary>Selection sub-commands mirroring macOS <c>SelectionCommand</c>.</summary>
public abstract record SelectionCommand
{
    /// <summary>Copy selection.</summary>
    public sealed record Copy() : SelectionCommand;
    /// <summary>Cut selection.</summary>
    public sealed record Cut() : SelectionCommand;
    /// <summary>Paste selection at an optional point.</summary>
    public sealed record Paste(UnitPoint? Point) : SelectionCommand;
}

/// <summary>
/// Parsed vector drawing primitives returned by <c>cpt_parse_dsl</c> / <c>cpt_parse_dsl_platform</c>,
/// mirroring macOS <c>DrawingPrimitive</c>.
/// </summary>
public abstract record DrawingPrimitive
{
    /// <summary>Line segment primitive.</summary>
    public sealed record Line(UnitPoint From, UnitPoint To, string Color, double Size, double? Speed) : DrawingPrimitive;
    /// <summary>Multi-segment polyline primitive.</summary>
    public sealed record Polyline(IReadOnlyList<UnitPoint> Points, string Color, double Size, double? Speed) : DrawingPrimitive;
    /// <summary>Rectangle primitive in normalized 0..1000 space.</summary>
    public sealed record Rectangle(ScreenRect Rect, string Color, double Size, double? Speed) : DrawingPrimitive;
    /// <summary>Circle primitive in normalized 0..1000 space.</summary>
    public sealed record Circle(UnitPoint Center, double Radius, string Color, double Size, double? Speed) : DrawingPrimitive;
    /// <summary>Arc primitive in normalized 0..1000 space.</summary>
    public sealed record Arc(UnitPoint Center, double Radius, double StartAngle, double EndAngle, string Color, double Size, double? Speed) : DrawingPrimitive;
    /// <summary>Arrow primitive.</summary>
    public sealed record Arrow(UnitPoint From, UnitPoint To, string Color, double Size, double? Speed) : DrawingPrimitive;
    /// <summary>Anchored text label primitive.</summary>
    public sealed record Text1(UnitPoint Point, string Text, string Color, double Size) : DrawingPrimitive;
    /// <summary>Background canvas state command.</summary>
    public sealed record Background(BackgroundCommand Command) : DrawingPrimitive;
    /// <summary>Erase annotation near <paramref name="Point"/>.</summary>
    public sealed record Erase(UnitPoint Point) : DrawingPrimitive;
    /// <summary>Selection edit command.</summary>
    public sealed record Selection(SelectionCommand Command) : DrawingPrimitive;
    /// <summary>Clear all drawings.</summary>
    public sealed record Clear() : DrawingPrimitive;

    /// <summary>Converts overlay-compatible primitives into an <see cref="AnnotationItem"/> inside <paramref name="bounds"/>.</summary>
    public AnnotationItem? ToAnnotationItem(ScreenRect bounds)
    {
        if (bounds.Width < 1 || bounds.Height < 1)
        {
            return null;
        }

        return this switch
        {
            Rectangle r => AnnotationItem.Create(
                new ScreenRect(
                    bounds.MinX + bounds.Width * r.Rect.MinX / 1000.0,
                    bounds.MinY + bounds.Height * r.Rect.MinY / 1000.0,
                    Math.Max(18, bounds.Width * r.Rect.Width / 1000.0),
                    Math.Max(18, bounds.Height * r.Rect.Height / 1000.0)),
                AnnotationShape.Box),
            Circle c => CreateCircleItem(c, bounds),
            Arrow a => CreatePointItem(a.To, bounds, AnnotationShape.Arrow, string.Empty),
            Text1 t => CreatePointItem(t.Point, bounds, AnnotationShape.Box, TextRedaction.Redact(t.Text)),
            _ => null,
        };

        static AnnotationItem CreateCircleItem(Circle c, ScreenRect b)
        {
            var center = c.Center.ToGlobal(b);
            double rPx = Math.Max(9, Math.Min(b.Width, b.Height) * c.Radius / 1000.0);
            return AnnotationItem.Create(new ScreenRect(center.X - rPx, center.Y - rPx, rPx * 2, rPx * 2), AnnotationShape.Circle);
        }

        static AnnotationItem CreatePointItem(UnitPoint p, ScreenRect b, AnnotationShape shape, string label)
        {
            var pt = p.ToGlobal(b);
            return AnnotationItem.Create(new ScreenRect(pt.X - 36, pt.Y - 36, 72, 72), shape, label);
        }
    }
}

/// <summary>
/// Discriminated union of commands emitted by <c>cpt_parse_dsl_platform</c>, mirroring macOS <c>DecodedCommand</c>.
/// </summary>
public abstract record DecodedCommand
{
    /// <summary>Executable desktop or shell action.</summary>
    public sealed record ActionCommand(Action Action) : DecodedCommand;
    /// <summary>Overlay drawing primitive.</summary>
    public sealed record DrawingCommand(DrawingPrimitive Primitive) : DecodedCommand;
    /// <summary>Spoken narration segment.</summary>
    public sealed record SpeechCommand(string Text) : DecodedCommand;
}

/// <summary>
/// Single model-proposed operation mirroring macOS <c>Action</c> in <c>Sources/Domain.swift</c>
/// and Rust <c>Action</c> in <c>Core/src/lib.rs</c>. All wire property names match Rust snake_case exactly
/// and omit nulls when serialized because Rust enforces <c>deny_unknown_fields</c> and non-null defaults.
/// </summary>
public sealed record Action
{
    /// <summary>Action discriminator.</summary>
    [JsonPropertyName("kind")]
    public required ActionKind Kind { get; init; }

    /// <summary>Normalized X coordinate (0..1000).</summary>
    [JsonPropertyName("x")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ushort? X { get; init; }

    /// <summary>Normalized Y coordinate (0..1000).</summary>
    [JsonPropertyName("y")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ushort? Y { get; init; }

    /// <summary>Normalized annotation width (0..1000).</summary>
    [JsonPropertyName("w")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ushort? W { get; init; }

    /// <summary>Normalized annotation height (0..1000).</summary>
    [JsonPropertyName("h")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ushort? H { get; init; }

    /// <summary>Annotation shape string (<c>box</c>, <c>circle</c>, <c>arrow</c>).</summary>
    [JsonPropertyName("shape")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Shape { get; init; }

    /// <summary>Annotation label text.</summary>
    [JsonPropertyName("label")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Label { get; init; }

    /// <summary>Snapshot-local accessibility element ID (1..256).</summary>
    [JsonPropertyName("id")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? Id { get; init; }

    /// <summary>Click repetition count (1..3).</summary>
    [JsonPropertyName("count")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? Count { get; init; }

    /// <summary>Pointer button (<c>left</c>, <c>right</c>, or <c>middle</c>).</summary>
    [JsonPropertyName("button")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Button { get; init; }

    /// <summary>Drag origin point in 0..1000 space.</summary>
    [JsonPropertyName("from")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public UnitPoint? From { get; init; }

    /// <summary>Drag destination point in 0..1000 space.</summary>
    [JsonPropertyName("to")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public UnitPoint? To { get; init; }

    /// <summary>Drag or stroke duration in milliseconds.</summary>
    [JsonPropertyName("duration_ms")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? DurationMs { get; init; }

    /// <summary>Horizontal scroll delta or relative move delta.</summary>
    [JsonPropertyName("dx")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? Dx { get; init; }

    /// <summary>Vertical scroll delta or relative move delta.</summary>
    [JsonPropertyName("dy")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? Dy { get; init; }

    /// <summary>Keyboard key sequence or chord tokens.</summary>
    [JsonPropertyName("keys")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<string>? Keys { get; init; }

    /// <summary>Optional key-hold duration in milliseconds for <see cref="ActionKind.Key"/> (25..2500).</summary>
    [JsonPropertyName("hold_ms")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? HoldMs { get; init; }

    /// <summary>Whether <see cref="ActionKind.Follow"/> holds the mouse button down while tracking (defaults to <c>true</c> in Rust core).</summary>
    [JsonPropertyName("hold")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? Hold { get; init; }

    /// <summary>Text payload for <see cref="ActionKind.Text"/> or <see cref="ActionKind.Search"/>.</summary>
    [JsonPropertyName("text")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Text { get; init; }

    /// <summary>Target application name or identifier.</summary>
    [JsonPropertyName("app")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? App { get; init; }

    /// <summary>Raw close target string (<c>tab</c>, <c>window</c>, <c>app</c>).</summary>
    [JsonPropertyName("close_target")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? CloseTargetRaw { get; init; }

    /// <summary>Search scope for <see cref="ActionKind.Search"/>.</summary>
    [JsonPropertyName("scope")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ModelSearchScope? Scope { get; init; }

    /// <summary>Optional site name when <see cref="Scope"/> is <see cref="ModelSearchScope.Page"/>.</summary>
    [JsonPropertyName("site")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Site { get; init; }

    /// <summary>Wait or hold-confirm duration in milliseconds (supports full Rust <c>u32</c> range).</summary>
    [JsonPropertyName("ms")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public long? Ms { get; init; }

    /// <summary>Completion summary for <see cref="ActionKind.Done"/>.</summary>
    [JsonPropertyName("summary")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Summary { get; init; }

    /// <summary>Claimed completion confidence for <see cref="ActionKind.Done"/>.</summary>
    [JsonPropertyName("completion")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public CompletionClaim? Completion { get; init; }

    /// <summary>Evidence description for <see cref="ActionKind.Done"/>.</summary>
    [JsonPropertyName("evidence")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Evidence { get; init; }

    /// <summary>Remaining work description for <see cref="ActionKind.Done"/>.</summary>
    [JsonPropertyName("remaining")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Remaining { get; init; }

    /// <summary>Clarifying question for <see cref="ActionKind.Ask"/>.</summary>
    [JsonPropertyName("question")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Question { get; init; }

    /// <summary>True when <see cref="ActionKind.Ask"/> requires an explicit user decision.</summary>
    [JsonPropertyName("decision_required")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? DecisionRequired { get; init; }

    /// <summary>True when <see cref="ActionKind.Move"/> uses relative deltas.</summary>
    [JsonPropertyName("relative")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? Relative { get; init; }

    /// <summary>Optional pointer movement speed multiplier.</summary>
    [JsonPropertyName("speed")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public double? Speed { get; init; }

    /// <summary>Optional annotation color token.</summary>
    [JsonPropertyName("color")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Color { get; init; }

    /// <summary>Shell command string for <see cref="ActionKind.Shell"/>.</summary>
    [JsonPropertyName("command")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Command { get; init; }

    /// <summary>Optional shell timeout in seconds.</summary>
    [JsonPropertyName("timeout_s")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? TimeoutS { get; init; }

    /// <summary>Optional shell working directory.</summary>
    [JsonPropertyName("cwd")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Cwd { get; init; }

    /// <summary>Path points for <see cref="ActionKind.Stroke"/>.</summary>
    [JsonPropertyName("points")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<UnitPoint>? Points { get; init; }

    /// <summary>Whether stroke interpolation should be smoothed.</summary>
    [JsonPropertyName("smooth")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? Smooth { get; init; }

    /// <summary>Optional hold duration at end of stroke in milliseconds.</summary>
    [JsonPropertyName("hold_end_ms")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? HoldEndMs { get; init; }

    /// <summary>Parsed <see cref="CloseTarget"/> when <see cref="Kind"/> is <see cref="ActionKind.Close"/>.</summary>
    [JsonIgnore]
    public CloseTarget? CloseTargetValue => Kind == ActionKind.Close
        ? TextRedaction.Trimmed(CloseTargetRaw).ToLowerInvariant() switch
        {
            "tab" => CloseTarget.Tab,
            "window" => CloseTarget.Window,
            "app" => CloseTarget.App,
            _ => null,
        }
        : null;

    /// <summary>Primary normalized point of the action, or <c>null</c> for relative moves and non-positional actions.</summary>
    [JsonIgnore]
    public UnitPoint? Point
    {
        get
        {
            if (Kind == ActionKind.Move && Relative == true)
            {
                return null;
            }
            if (X.HasValue && Y.HasValue)
            {
                return new UnitPoint(X.Value, Y.Value);
            }
            return From ?? (Points is { Count: > 0 } ? Points[0] : null);
        }
    }

    /// <summary>Terminal normalized point for drag or stroke actions.</summary>
    [JsonIgnore]
    public UnitPoint? EndPoint => To ?? (Points is { Count: > 0 } ? Points[^1] : null);

    /// <summary>True for a single left visual click without an accessibility element ID.</summary>
    [JsonIgnore]
    public bool IsVisualTap =>
        Kind == ActionKind.Click
        && Id is null
        && Point is not null
        && (Count ?? 1) == 1
        && (Button is null || string.Equals(Button, "left", StringComparison.Ordinal));

    private static readonly Dictionary<string, int> ClassificationModifierOrder = new(StringComparer.Ordinal)
    {
        ["CTRL"] = 0,
        ["ALT"] = 1,
        ["SHIFT"] = 2,
        ["CMD"] = 3,
        ["WIN"] = 4,
        ["SUPER"] = 5,
        ["META"] = 6,
    };

    private static readonly HashSet<string> TerminalLineMutationKeys = new(StringComparer.OrdinalIgnoreCase)
    {
        "RETURN", "ENTER", "BACKSPACE", "DELETE", "FORWARD_DELETE", "TAB", "SPACE",
    };

    /// <summary>
    /// Normalizes key tokens strictly for fail-closed security classification (R0, R2, and terminal gates).
    /// Maps exact <c>" "</c> to <c>"SPACE"</c> before trimming, canonicalizes DOM/modifier aliases,
    /// and sorts unique modifiers in canonical order before non-modifier keys.
    /// </summary>
    public static IReadOnlyList<string> NormalizeKeyTokensForClassification(IReadOnlyList<string>? keys)
    {
        if (keys is null || keys.Count == 0)
        {
            return [];
        }

        var modifiers = new List<string>(keys.Count);
        var seenModifiers = new HashSet<string>(StringComparer.Ordinal);
        var primaries = new List<string>(keys.Count);

        foreach (string? raw in keys)
        {
            if (raw is null)
            {
                primaries.Add(string.Empty);
                continue;
            }

            string normalized;
            if (raw == " ")
            {
                normalized = "SPACE";
            }
            else
            {
                string trimmed = raw.Trim().ToUpperInvariant();
                normalized = NormalizeSingleKeyToken(trimmed);
            }

            if (ClassificationModifierOrder.ContainsKey(normalized))
            {
                if (seenModifiers.Add(normalized))
                {
                    modifiers.Add(normalized);
                }
            }
            else
            {
                primaries.Add(normalized);
            }
        }

        modifiers.Sort(static (a, b) =>
            ClassificationModifierOrder[a].CompareTo(ClassificationModifierOrder[b]));

        var result = new List<string>(modifiers.Count + primaries.Count);
        result.AddRange(modifiers);
        result.AddRange(primaries);
        return result;
    }

    private static string NormalizeSingleKeyToken(string upper)
    {
        if (upper.Length == 0)
        {
            return string.Empty;
        }

        switch (upper)
        {
            case "SPACEBAR":
                return "SPACE";
            case "LSHIFT" or "RSHIFT" or "LEFTSHIFT" or "RIGHTSHIFT" or "⇧":
                return "SHIFT";
            case "LCTRL" or "RCTRL" or "CONTROL" or "LEFTCTRL" or "RIGHTCTRL" or "⌃":
                return "CTRL";
            case "LALT" or "RALT" or "OPTION" or "OPT" or "LEFTALT" or "RIGHTALT" or "MENU" or "⌥":
                return "ALT";
            case "COMMAND" or "LCMD" or "RCMD" or "LEFTCMD" or "RIGHTCMD" or "⌘":
                return "CMD";
            case "WINDOWS" or "LWIN" or "RWIN" or "LEFTWIN" or "RIGHTWIN":
                return "WIN";
            case "ARROWUP" or "ARROW_UP":
                return "UP";
            case "ARROWDOWN" or "ARROW_DOWN":
                return "DOWN";
            case "ARROWLEFT" or "ARROW_LEFT":
                return "LEFT";
            case "ARROWRIGHT" or "ARROW_RIGHT":
                return "RIGHT";
            case "MINUS" or "HYPHEN":
                return "-";
            case "EQUAL" or "EQUALS" or "PLUS":
                return "=";
            case "COMMA":
                return ",";
            case "PERIOD" or "DOT":
                return ".";
            case "SLASH":
                return "/";
            case "SEMICOLON":
                return ";";
            case "QUOTE" or "APOSTROPHE":
                return "'";
            case "BACKQUOTE" or "BACKTICK" or "GRAVE":
                return "`";
            case "BRACKETLEFT" or "LEFTBRACKET":
                return "[";
            case "BRACKETRIGHT" or "RIGHTBRACKET":
                return "]";
            case "BACKSLASH":
                return "\\";
            case "FORWARDDELETE" or "⌦":
                return "FORWARD_DELETE";
            case "BACK" or "⌫":
                return "BACKSPACE";
            case "ENTER" or "↩":
                return "RETURN";
            case "ESCAPE" or "⎋":
                return "ESC";
            case "PAGE_UP":
                return "PAGEUP";
            case "PAGE_DOWN":
                return "PAGEDOWN";
        }

        if (upper.Length == 4 && upper.StartsWith("KEY", StringComparison.Ordinal) && upper[3] is >= 'A' and <= 'Z')
        {
            return upper[3..];
        }
        if (upper.Length == 6 && upper.StartsWith("DIGIT", StringComparison.Ordinal) && upper[5] is >= '0' and <= '9')
        {
            return upper[5..];
        }
        if (upper.Length == 7 && upper.StartsWith("NUMPAD", StringComparison.Ordinal) && upper[6] is >= '0' and <= '9')
        {
            return upper[6..];
        }

        return upper;
    }

    private static bool IsAlphaNumericSingle(string token) =>
        token.Length == 1 && token[0] is (>= 'A' and <= 'Z') or (>= '0' and <= '9');

    private static bool IsUnshiftedPrintablePunctuation(string token) =>
        token.Length == 1 && token[0] is '[' or ']' or '-' or '=' or ',' or '.' or '/' or ';' or '\'' or '`';

    /// <summary>
    /// True when this <see cref="ActionKind.Key"/> action emits a printable character or <c>SPACE</c>
    /// (including <c>SHIFT+A..Z</c> and <c>SHIFT+0..9</c>; excluding <c>\</c>, <c>SHIFT</c>+punctuation,
    /// and <c>CTRL</c>/<c>ALT</c>/<c>WIN</c>/<c>CMD</c>/<c>SUPER</c>/<c>META</c> chords).
    /// </summary>
    [JsonIgnore]
    public bool IsPrintableCharacterKey
    {
        get
        {
            if (Kind != ActionKind.Key)
            {
                return false;
            }

            IReadOnlyList<string> tokens = NormalizeKeyTokensForClassification(Keys);
            if (tokens.Count == 0)
            {
                return false;
            }

            for (int i = 0; i < tokens.Count; i++)
            {
                string t = tokens[i];
                if (t.Length == 0 || t is "CTRL" or "ALT" or "WIN" or "CMD" or "SUPER" or "META")
                {
                    return false;
                }
            }

            if (tokens.Count == 1)
            {
                string single = tokens[0];
                return string.Equals(single, "SPACE", StringComparison.Ordinal)
                    || IsAlphaNumericSingle(single)
                    || IsUnshiftedPrintablePunctuation(single);
            }

            if (tokens.Count == 2 && string.Equals(tokens[0], "SHIFT", StringComparison.Ordinal))
            {
                return IsAlphaNumericSingle(tokens[1]);
            }

            return false;
        }
    }

    /// <summary>
    /// True when this <see cref="ActionKind.Key"/> action represents a paste shortcut:
    /// Windows <c>CTRL+[SHIFT|ALT]+V</c> or <c>SHIFT+{INSERT|INS}</c>;
    /// macOS <c>CMD+[SHIFT|ALT]+V</c>.
    /// </summary>
    [JsonIgnore]
    public bool IsPasteShortcut
    {
        get
        {
            if (Kind != ActionKind.Key)
            {
                return false;
            }

            IReadOnlyList<string> tokens = NormalizeKeyTokensForClassification(Keys);
            if (tokens.Count < 2)
            {
                return false;
            }

            string primary = tokens[^1];
            if (primary.Length == 0 || ClassificationModifierOrder.ContainsKey(primary))
            {
                return false;
            }

            int modCount = tokens.Count - 1;
            bool hasCtrl = false;
            bool hasCmd = false;
            bool hasShift = false;
            bool hasInvalidForCtrl = false;
            bool hasInvalidForCmd = false;

            for (int i = 0; i < modCount; i++)
            {
                string m = tokens[i];
                if (!ClassificationModifierOrder.ContainsKey(m))
                {
                    return false;
                }
                if (m == "CTRL") hasCtrl = true;
                else if (m == "CMD") hasCmd = true;
                else if (m == "SHIFT") hasShift = true;

                if (m is not ("CTRL" or "SHIFT" or "ALT"))
                {
                    hasInvalidForCtrl = true;
                }
                if (m is not ("CMD" or "SHIFT" or "ALT"))
                {
                    hasInvalidForCmd = true;
                }
            }

            if (string.Equals(primary, "V", StringComparison.Ordinal))
            {
                if (hasCtrl && !hasInvalidForCtrl)
                {
                    return true;
                }
                if (hasCmd && !hasInvalidForCmd)
                {
                    return true;
                }
            }

            if (modCount == 1 && hasShift && primary is "INSERT" or "INS")
            {
                return true;
            }

            return false;
        }
    }

    /// <summary>
    /// True when this <see cref="ActionKind.Key"/> action can mutate a terminal command line
    /// (printable keys, paste shortcuts, or <c>RETURN</c>/<c>ENTER</c>/<c>BACKSPACE</c>/<c>DELETE</c>/<c>FORWARD_DELETE</c>/<c>TAB</c>/<c>SPACE</c>).
    /// </summary>
    [JsonIgnore]
    public bool MutatesTerminalLine
    {
        get
        {
            if (Kind != ActionKind.Key)
            {
                return false;
            }

            if (IsPrintableCharacterKey || IsPasteShortcut)
            {
                return true;
            }

            IReadOnlyList<string> tokens = NormalizeKeyTokensForClassification(Keys);
            return tokens.Count == 1 && TerminalLineMutationKeys.Contains(tokens[0]);
        }
    }

    /// <summary>True if the action mutates external application or system state.</summary>
    [JsonIgnore]
    public bool HasEffect => Kind is not (
        ActionKind.Move
        or ActionKind.Release
        or ActionKind.Inspect
        or ActionKind.Wait
        or ActionKind.Done
        or ActionKind.Ask
        or ActionKind.Annotate
        or ActionKind.ClearAnnotations);

    /// <summary>True for overlay annotation actions.</summary>
    [JsonIgnore]
    public bool IsAnnotation => Kind is ActionKind.Annotate or ActionKind.ClearAnnotations;

    /// <summary>Short UI symbol key matching macOS <c>Action.symbol</c>.</summary>
    [JsonIgnore]
    public string Symbol => Kind switch
    {
        ActionKind.Click or ActionKind.ClickElement or ActionKind.Confirm or ActionKind.MouseDown or ActionKind.MouseUp => "cursorarrow.click",
        ActionKind.Move => "cursorarrow.motionlines",
        ActionKind.Release => "hand.raised",
        ActionKind.Drag or ActionKind.Stroke => "hand.draw",
        ActionKind.Follow => "scope",
        ActionKind.Scroll => "scroll",
        ActionKind.Inspect => "viewfinder",
        ActionKind.Key => "keyboard",
        ActionKind.Text => "text.cursor",
        ActionKind.Search => "magnifyingglass",
        ActionKind.Activate => "macwindow.on.rectangle",
        ActionKind.Close => "xmark.circle",
        ActionKind.Wait => "hourglass",
        ActionKind.Shell => "terminal",
        ActionKind.Done => "checkmark.circle",
        ActionKind.Ask => "questionmark.bubble",
        ActionKind.Annotate => "rectangle.dashed",
        ActionKind.ClearAnnotations => "eraser",
        _ => "circle",
    };

    /// <summary>Human-readable summary using normalized 0..1000 coordinates.</summary>
    public string Describe() => Describe(CoordinateSpace.Norm1000, null);

    /// <summary>Human-readable summary mirroring macOS <c>Action.desc(coordinateSpace:imageSize:)</c>.</summary>
    public string Describe(CoordinateSpace coordinateSpace, ScreenSize? imageSize)
    {
        string FormatPoint(ushort u, ushort v)
        {
            if (coordinateSpace == CoordinateSpace.ImagePixels && imageSize is { IsValid: true } sz)
            {
                int px = (int)Math.Round(u / 1000.0 * sz.Width, MidpointRounding.AwayFromZero);
                int py = (int)Math.Round(v / 1000.0 * sz.Height, MidpointRounding.AwayFromZero);
                return $"({px}, {py})";
            }
            return $"({u}, {v})";
        }

        switch (Kind)
        {
            case ActionKind.Click:
            {
                string btn = Button == "right" ? "右键" : Button == "middle" ? "中键" : string.Empty;
                string clicks = Count == 2 ? "双击" : Count == 3 ? "三击" : "点击";
                return $"{btn}{clicks} {FormatPoint(X ?? 0, Y ?? 0)}";
            }
            case ActionKind.ClickElement:
                return $"点击控件 #{Id ?? 0}";
            case ActionKind.Move:
                return Relative == true
                    ? $"相对移动 ({Dx ?? 0}, {Dy ?? 0})"
                    : $"移动指针 {FormatPoint(X ?? 0, Y ?? 0)}";
            case ActionKind.Confirm:
                return $"按住确认 {Ms ?? 0}ms {FormatPoint(X ?? 0, Y ?? 0)}";
            case ActionKind.Release:
                return "释放按键";
            case ActionKind.MouseDown:
                return $"按下鼠标 {FormatPoint(X ?? 0, Y ?? 0)}";
            case ActionKind.MouseUp:
                return $"松开鼠标 {FormatPoint(X ?? 0, Y ?? 0)}";
            case ActionKind.Drag:
                return $"拖动到 {FormatPoint(To?.X ?? 0, To?.Y ?? 0)}";
            case ActionKind.Stroke:
            {
                int count = Points?.Count ?? 0;
                return Points is { Count: > 0 }
                    ? $"路径拖动 {count} 点至 {FormatPoint(Points[^1].X, Points[^1].Y)}"
                    : $"路径拖动 {count} 点";
            }
            case ActionKind.Follow:
            {
                string verb = Hold == false ? "悬停跟随" : "按住跟随";
                string labelSuffix = !string.IsNullOrWhiteSpace(Label) ? $"「{TextRedaction.Redact(Label)}」" : string.Empty;
                return $"{verb}{labelSuffix} {FormatPoint(X ?? 0, Y ?? 0)}";
            }
            case ActionKind.Scroll:
                return $"滚动页面 ({Dx ?? 0}, {Dy ?? 0})";
            case ActionKind.Inspect:
                return $"检查位置 {FormatPoint(X ?? 0, Y ?? 0)}";
            case ActionKind.Key:
                return "按下 " + string.Join(" + ", Keys ?? Array.Empty<string>());
            case ActionKind.Text:
                return $"输入文字 · {(Text ?? string.Empty).Length} 字";
            case ActionKind.Search:
                return Scope?.GetTitle() ?? "应用内搜索";
            case ActionKind.Activate:
                return "切换到 " + (App ?? string.Empty);
            case ActionKind.Close:
            {
                string title = CloseTargetValue?.GetTitle() ?? "关闭窗口";
                string trimmedApp = TextRedaction.Trimmed(App);
                return trimmedApp.Length > 0 ? $"{title}（{trimmedApp}）" : title;
            }
            case ActionKind.Wait:
                return $"等待 {Ms ?? 0} 毫秒";
            case ActionKind.Done:
                return Summary ?? "已完成";
            case ActionKind.Ask:
                return Question ?? "等待补充";
            case ActionKind.Annotate:
                return !string.IsNullOrEmpty(Label) ? $"标注「{Label}」" : $"标注 {FormatPoint(X ?? 0, Y ?? 0)}";
            case ActionKind.ClearAnnotations:
                return "清除标注";
            case ActionKind.Shell:
            {
                string preview = TextRedaction.Compact(TextRedaction.Redact(Command), 64);
                return preview.Length == 0 ? "执行本地命令" : $"执行命令：{preview}";
            }
            default:
                return Kind.ToString();
        }
    }

    /// <summary>Converts an <see cref="ActionKind.Annotate"/> action into an <see cref="AnnotationItem"/>.</summary>
    public AnnotationItem? ToAnnotationItem(ScreenRect bounds)
    {
        if (Kind != ActionKind.Annotate || !X.HasValue || !Y.HasValue || bounds.Width < 1 || bounds.Height < 1)
        {
            return null;
        }

        var origin = new UnitPoint(X.Value, Y.Value).ToGlobal(bounds);
        if (!origin.IsFinite)
        {
            return null;
        }

        ushort nw = W ?? 0;
        ushort nh = H ?? 0;
        ScreenRect rect = (nw > 0 || nh > 0)
            ? new ScreenRect(
                origin.X,
                origin.Y,
                nw > 0 ? Math.Max(18, bounds.Width * nw / 1000.0) : 72,
                nh > 0 ? Math.Max(18, bounds.Height * nh / 1000.0) : 72)
            : new ScreenRect(origin.X - 36, origin.Y - 36, 72, 72);

        AnnotationShape parsedShape = (Shape ?? "box").ToLowerInvariant() switch
        {
            "circle" => AnnotationShape.Circle,
            "arrow" => AnnotationShape.Arrow,
            _ => AnnotationShape.Box,
        };

        return AnnotationItem.Create(rect, parsedShape, TextRedaction.Redact(Label));
    }
}
