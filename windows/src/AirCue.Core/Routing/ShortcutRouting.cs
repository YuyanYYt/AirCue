using System.Text.Json;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using AirCue.Core.Live;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Routing;

/// <summary>Result of scanning a live application menu for an enabled command binding.</summary>
public abstract record MenuBinding
{
    /// <summary>No unambiguous binding found.</summary>
    public sealed record Unavailable() : MenuBinding;
    /// <summary>Binding exists but is currently disabled.</summary>
    public sealed record Disabled() : MenuBinding;
    /// <summary>Enabled shortcut chord tokens.</summary>
    public sealed record Shortcut(IReadOnlyList<string> Keys) : MenuBinding;
}

/// <summary>
/// Scans live accessibility menu entries for an enabled command binding while rejecting
/// competing chords in the same menu bar (mirroring <c>EditingMenuScan</c>).
/// </summary>
public sealed class EditingMenuScan
{
    private readonly MenuIntent _intent;
    private readonly Dictionary<string, int> _owners = new(StringComparer.Ordinal);
    private MenuBinding? _match;

    /// <summary>Initializes a scanner for <paramref name="intent"/>.</summary>
    public EditingMenuScan(MenuIntent intent)
    {
        _intent = intent;
    }

    /// <summary>Records one menu item observation.</summary>
    public void Observe(
        string? title,
        bool? enabled,
        string? key,
        bool hasShift,
        bool hasAlt,
        bool hasCtrlOrCmd,
        PlatformMode platform)
    {
        string label = TextRedaction.Trimmed(title);
        string letter = TextRedaction.Trimmed(key).ToUpperInvariant();
        if (enabled != false && letter.Length > 0)
        {
            string mod = platform == PlatformMode.Windows ? "CTRL" : "CMD";
            string chordKey = hasShift ? $"{mod}+SHIFT+{letter}" : $"{mod}+{letter}";
            _owners[chordKey] = _owners.TryGetValue(chordKey, out int c) ? c + 1 : 1;
        }

        if (!MatchesIntentTitle(_intent, label))
        {
            return;
        }

        if (_match is not null)
        {
            return;
        }

        if (!enabled.HasValue || letter.Length == 0)
        {
            _match = new MenuBinding.Unavailable();
            return;
        }

        if (!enabled.Value)
        {
            _match = new MenuBinding.Disabled();
            return;
        }

        var chord = new List<string>(4);
        if (hasCtrlOrCmd)
        {
            chord.Add(platform == PlatformMode.Windows ? "CTRL" : "CMD");
        }
        if (hasAlt)
        {
            chord.Add("ALT");
        }
        if (hasShift)
        {
            chord.Add("SHIFT");
        }
        chord.Add(letter);
        _match = new MenuBinding.Shortcut(chord);
    }

    /// <summary>Final resolved binding (returns unavailable if multiple menu items share the chord).</summary>
    public MenuBinding Binding
    {
        get
        {
            if (_match is MenuBinding.Shortcut s)
            {
                string key = string.Join('+', s.Keys);
                if (_owners.TryGetValue(key, out int count) && count > 1)
                {
                    return new MenuBinding.Unavailable();
                }
            }
            return _match ?? new MenuBinding.Unavailable();
        }
    }

    private static bool MatchesIntentTitle(MenuIntent intent, string title)
    {
        if (title.Length == 0)
        {
            return false;
        }
        string lower = title.ToLowerInvariant();
        return intent switch
        {
            MenuIntent.Undo => lower.Contains("undo", StringComparison.Ordinal) || lower.Contains("撤销", StringComparison.Ordinal),
            MenuIntent.Redo => lower.Contains("redo", StringComparison.Ordinal) || lower.Contains("重做", StringComparison.Ordinal),
            MenuIntent.Copy => lower.Contains("copy", StringComparison.Ordinal) || lower.Contains("复制", StringComparison.Ordinal),
            MenuIntent.Cut => lower.Contains("cut", StringComparison.Ordinal) || lower.Contains("剪切", StringComparison.Ordinal),
            MenuIntent.Paste => lower.Contains("paste", StringComparison.Ordinal) || lower.Contains("粘贴", StringComparison.Ordinal),
            MenuIntent.SelectAll => lower.Contains("select all", StringComparison.Ordinal) || lower.Contains("全选", StringComparison.Ordinal),
            MenuIntent.Save => lower.Contains("save", StringComparison.Ordinal) || lower.Contains("保存", StringComparison.Ordinal),
            MenuIntent.OpenFind or MenuIntent.Find => lower.Contains("find", StringComparison.Ordinal) || lower.Contains("查找", StringComparison.Ordinal),
            MenuIntent.NewTab => lower.Contains("new tab", StringComparison.Ordinal) || lower.Contains("新建标签页", StringComparison.Ordinal),
            MenuIntent.ReopenTab => lower.Contains("reopen", StringComparison.Ordinal) || lower.Contains("恢复", StringComparison.Ordinal),
            MenuIntent.NewWindow => lower.Contains("new window", StringComparison.Ordinal) || lower.Contains("新建窗口", StringComparison.Ordinal),
            MenuIntent.CloseTab => lower.Contains("close tab", StringComparison.Ordinal) || lower.Contains("关闭标签页", StringComparison.Ordinal),
            MenuIntent.CloseWindow => lower.Contains("close window", StringComparison.Ordinal) || lower.Contains("关闭窗口", StringComparison.Ordinal),
            MenuIntent.Quit => lower.Contains("quit", StringComparison.Ordinal) || lower.Contains("exit", StringComparison.Ordinal) || lower.Contains("退出", StringComparison.Ordinal),
            MenuIntent.Preferences => lower.Contains("preferences", StringComparison.Ordinal) || lower.Contains("settings", StringComparison.Ordinal) || lower.Contains("设置", StringComparison.Ordinal),
            _ => false,
        };
    }
}

/// <summary>
/// Full bidirectional macOS <c>CMD</c> &lt;-&gt; Windows <c>CTRL</c> / <c>ALT+F4</c> / <c>ALT+Left/Right</c> / <c>DELETE</c>
/// shortcut mapping and canonicalization aligned with Rust <c>platform_windows::normalize_windows_keys</c>.
/// </summary>
public static class HotkeyMapping
{
    private static readonly Dictionary<string, int> MacModOrder = new(StringComparer.Ordinal)
    {
        ["CMD"] = 0, ["CTRL"] = 1, ["ALT"] = 2, ["SHIFT"] = 3, ["WIN"] = 4,
    };

    private static readonly Dictionary<string, int> WindowsModOrder = new(StringComparer.Ordinal)
    {
        ["CTRL"] = 0, ["ALT"] = 1, ["SHIFT"] = 2, ["WIN"] = 3, ["CMD"] = 4,
    };

    /// <summary>Normalizes a single key alias token into a canonical uppercase token.</summary>
    public static string NormalizeToken(string raw, bool preferWindowsDeleteToken = false)
    {
        string token = TextRedaction.Trimmed(raw).ToUpperInvariant();
        return token switch
        {
            "COMMAND" or "⌘" or "SUPER" or "META" => "CMD",
            "CONTROL" or "⌃" or "LCTRL" or "RCTRL" => "CTRL",
            "OPTION" or "OPT" or "⌥" or "MENU" or "LALT" or "RALT" => "ALT",
            "LSHIFT" or "RSHIFT" or "⇧" => "SHIFT",
            "WINDOWS" or "LWIN" or "RWIN" => "WIN",
            "ENTER" or "↩" => "RETURN",
            "ESCAPE" or "⎋" => "ESC",
            "BACK" or "⌫" => "BACKSPACE",
            "DEL" or "DELETE" or "FORWARDDELETE" or "FORWARD_DELETE" or "⌦" =>
                preferWindowsDeleteToken ? "FORWARD_DELETE" : "DELETE",
            "COMMA" or "，" or "逗号" => ",",
            "PERIOD" or "DOT" or "。" or "句号" => ".",
            "SLASH" or "斜杠" => "/",
            "EQUAL" or "EQUALS" or "PLUS" or "加号" or "等号" => "=",
            "MINUS" or "HYPHEN" or "减号" => "-",
            "LEFTBRACKET" or "【" or "左中括号" or "左方括号" => "[",
            "RIGHTBRACKET" or "】" or "右中括号" or "右方括号" => "]",
            "SEMICOLON" or "；" or "分号" => ";",
            "QUOTE" or "APOSTROPHE" or "引号" or "单引号" => "'",
            "BACKSLASH" or "反斜杠" => "\\",
            "BACKTICK" or "GRAVE" or "反引号" => "`",
            "PAGE_UP" or "上一页键" => "PAGEUP",
            "PAGE_DOWN" or "下一页键" => "PAGEDOWN",
            "空格" or "空格键" => "SPACE",
            "回车" or "回车键" => "RETURN",
            "退出键" => "ESC",
            "制表键" => "TAB",
            "退格" or "删除键" => "BACKSPACE",
            "向前删除" => preferWindowsDeleteToken ? "FORWARD_DELETE" : "DELETE",
            "上" or "向上" or "上方向键" => "UP",
            "下" or "向下" or "下方向键" => "DOWN",
            "左" or "向左" or "左方向键" => "LEFT",
            "右" or "向右" or "右方向键" => "RIGHT",
            _ => token,
        };
    }

    /// <summary>
    /// Maps a canonical macOS shortcut chord to Windows conventions:
    /// <list type="bullet">
    /// <item><c>CMD+Q</c> → <c>ALT+F4</c></item>
    /// <item><c>CMD+[</c> / <c>CMD+]</c> → <c>ALT+LEFT</c> / <c>ALT+RIGHT</c></item>
    /// <item><c>CMD+BACKSPACE</c> → <c>DELETE</c> (or <c>SHIFT+DELETE</c> when <paramref name="destructivePermanentDelete"/> is true)</item>
    /// <item><c>CMD+SHIFT+Z</c> → <c>CTRL+Y</c></item>
    /// <item><c>CMD+G</c> / <c>CMD+SHIFT+G</c> → <c>F3</c> / <c>SHIFT+F3</c></item>
    /// <item><c>CMD+ALT+I</c> → <c>CTRL+SHIFT+I</c></item>
    /// <item><c>CMD+&lt;key&gt;</c> → <c>CTRL+&lt;key&gt;</c></item>
    /// </list>
    /// </summary>
    /// <param name="keys">Input chord tokens (macOS or mixed aliases).</param>
    /// <param name="destructivePermanentDelete">When true, maps <c>CMD+BACKSPACE</c> to <c>SHIFT+DELETE</c> (bypass Recycle Bin).</param>
    /// <param name="useRustForwardDeleteToken">When true, emits <c>FORWARD_DELETE</c> instead of <c>DELETE</c> for Rust <c>cpt_validate_platform</c>.</param>
    public static IReadOnlyList<string> MacToWindows(
        IReadOnlyList<string> keys,
        bool destructivePermanentDelete = false,
        bool useRustForwardDeleteToken = false)
    {
        ArgumentNullException.ThrowIfNull(keys);
        if (keys.Count == 0)
        {
            return [];
        }

        string[] normalized = NormalizeOrder(keys, MacModOrder, preferWindowsDeleteToken: false);
        string joined = string.Join('+', normalized);
        string deleteKey = useRustForwardDeleteToken ? "FORWARD_DELETE" : "DELETE";

        // Exact semantic macOS -> Windows chord overrides.
        IReadOnlyList<string>? exact = joined switch
        {
            "CMD+Q" => ["ALT", "F4"],
            "CMD+[" => ["ALT", "LEFT"],
            "CMD+]" => ["ALT", "RIGHT"],
            "CMD+BACKSPACE" => destructivePermanentDelete ? ["SHIFT", deleteKey] : [deleteKey],
            "CMD+SHIFT+BACKSPACE" => ["SHIFT", deleteKey],
            "CMD+DELETE" => destructivePermanentDelete ? ["SHIFT", deleteKey] : [deleteKey],
            "CMD+SHIFT+Z" => ["CTRL", "Y"],
            "CMD+G" => ["F3"],
            "CMD+SHIFT+G" => ["SHIFT", "F3"],
            "CMD+SPACE" => ["WIN", "S"],
            "CMD+ALT+I" => ["CTRL", "SHIFT", "I"],
            "CMD+ALT+ESC" => ["CTRL", "SHIFT", "ESC"],
            "CMD+CTRL+Q" => ["WIN", "L"],
            "CMD+CTRL+F" => ["F11"],
            "CMD+LEFT" => ["HOME"],
            "CMD+RIGHT" => ["END"],
            "CMD+UP" => ["CTRL", "HOME"],
            "CMD+DOWN" => ["CTRL", "END"],
            "ALT+LEFT" => ["CTRL", "LEFT"],
            "ALT+RIGHT" => ["CTRL", "RIGHT"],
            "ALT+BACKSPACE" => ["CTRL", "BACKSPACE"],
            "ALT+DELETE" => ["CTRL", deleteKey],
            _ => null,
        };
        if (exact is not null)
        {
            return exact;
        }

        // General modifier translation: CMD -> CTRL; leave CTRL if not colliding.
        var translated = new List<string>(normalized.Length);
        bool hasCmd = false;
        foreach (string token in normalized)
        {
            if (token == "CMD")
            {
                hasCmd = true;
                translated.Add("CTRL");
            }
            else if (token == "DELETE" && useRustForwardDeleteToken)
            {
                translated.Add("FORWARD_DELETE");
            }
            else
            {
                translated.Add(token);
            }
        }

        // Deduplicate modifiers if both CMD and CTRL appeared.
        if (hasCmd)
        {
            var deduped = new List<string>(translated.Count);
            var seenMods = new HashSet<string>(StringComparer.Ordinal);
            for (int i = 0; i < translated.Count; i++)
            {
                string t = translated[i];
                bool isModifierPos = i < translated.Count - 1;
                if (isModifierPos && WindowsModOrder.ContainsKey(t))
                {
                    if (seenMods.Add(t))
                    {
                        deduped.Add(t);
                    }
                }
                else
                {
                    deduped.Add(t);
                }
            }
            translated = deduped;
        }

        return NormalizeOrder(translated, WindowsModOrder, preferWindowsDeleteToken: useRustForwardDeleteToken);
    }

    /// <summary>
    /// Maps a canonical Windows shortcut chord back to macOS conventions:
    /// <list type="bullet">
    /// <item><c>ALT+F4</c> → <c>CMD+Q</c></item>
    /// <item><c>ALT+LEFT</c> / <c>ALT+RIGHT</c> → <c>CMD+[</c> / <c>CMD+]</c></item>
    /// <item><c>DELETE</c> / <c>FORWARD_DELETE</c> → <c>CMD+BACKSPACE</c> (when <paramref name="treatDeleteAsMoveToTrash"/> is true)</item>
    /// <item><c>CTRL+Y</c> → <c>CMD+SHIFT+Z</c></item>
    /// <item><c>F3</c> / <c>SHIFT+F3</c> → <c>CMD+G</c> / <c>CMD+SHIFT+G</c></item>
    /// <item><c>CTRL+&lt;key&gt;</c> → <c>CMD+&lt;key&gt;</c> (unless <paramref name="preserveCtrlForTerminal"/> is true)</item>
    /// </list>
    /// </summary>
    public static IReadOnlyList<string> WindowsToMac(
        IReadOnlyList<string> keys,
        bool treatDeleteAsMoveToTrash = true,
        bool preserveCtrlForTerminal = false)
    {
        ArgumentNullException.ThrowIfNull(keys);
        if (keys.Count == 0)
        {
            return [];
        }

        string[] normalized = NormalizeOrder(keys, WindowsModOrder, preferWindowsDeleteToken: false);
        string joined = string.Join('+', normalized);

        IReadOnlyList<string>? exact = joined switch
        {
            "ALT+F4" => ["CMD", "Q"],
            "ALT+LEFT" => ["CMD", "["],
            "ALT+RIGHT" => ["CMD", "]"],
            "CTRL+Y" => ["CMD", "SHIFT", "Z"],
            "F3" => ["CMD", "G"],
            "SHIFT+F3" => ["CMD", "SHIFT", "G"],
            "CTRL+SHIFT+ESC" => ["CMD", "ALT", "ESC"],
            "WIN+L" => ["CMD", "CTRL", "Q"],
            "F11" => ["CMD", "CTRL", "F"],
            "DELETE" when treatDeleteAsMoveToTrash => ["CMD", "BACKSPACE"],
            "SHIFT+DELETE" when treatDeleteAsMoveToTrash => ["CMD", "SHIFT", "BACKSPACE"],
            "CTRL+LEFT" => ["ALT", "LEFT"],
            "CTRL+RIGHT" => ["ALT", "RIGHT"],
            "CTRL+BACKSPACE" => ["ALT", "BACKSPACE"],
            "CTRL+HOME" => ["CMD", "UP"],
            "CTRL+END" => ["CMD", "DOWN"],
            _ => null,
        };
        if (exact is not null)
        {
            return exact;
        }

        if (preserveCtrlForTerminal)
        {
            return normalized;
        }

        var translated = new List<string>(normalized.Length);
        foreach (string token in normalized)
        {
            translated.Add(token == "CTRL" ? "CMD" : token);
        }
        return NormalizeOrder(translated, MacModOrder, preferWindowsDeleteToken: false);
    }

    /// <summary>
    /// Converts any chord into the canonical token list accepted by Rust
    /// <c>cpt_validate_platform</c> / <c>cpt_review_platform</c> for <paramref name="platform"/>.
    /// </summary>
    public static IReadOnlyList<string> NormalizeForPlatform(
        IReadOnlyList<string> keys,
        PlatformMode platform,
        bool destructivePermanentDelete = false)
    {
        return platform == PlatformMode.Windows
            ? MacToWindows(keys, destructivePermanentDelete, useRustForwardDeleteToken: true)
            : WindowsToMac(keys, treatDeleteAsMoveToTrash: false, preserveCtrlForTerminal: false);
    }

    /// <summary>Normalizes a chord string key (e.g. <c>"CTRL+SHIFT+T"</c>) or returns <c>null</c> if invalid.</summary>
    public static string? NormalizedChordString(IReadOnlyList<string>? keys, PlatformMode platform = PlatformMode.Windows)
    {
        if (keys is null || keys.Count is < 1 or > 3)
        {
            return null;
        }
        if (keys.Count == 1 && keys[0].Contains('+'))
        {
            return null;
        }

        var order = platform == PlatformMode.Windows ? WindowsModOrder : MacModOrder;
        string[] normalized = NormalizeOrder(keys, order, preferWindowsDeleteToken: platform == PlatformMode.Windows);
        if (normalized.Any(static k => k.Length == 0))
        {
            return null;
        }

        if (normalized.Length >= 2)
        {
            for (int i = 0; i < normalized.Length - 1; i++)
            {
                if (!order.ContainsKey(normalized[i]))
                {
                    return null;
                }
                if (i > 0 && normalized[i] == normalized[i - 1])
                {
                    return null;
                }
            }
            if (order.ContainsKey(normalized[^1]))
            {
                return null;
            }
        }
        else if (order.ContainsKey(normalized[0]))
        {
            return null;
        }

        return string.Join('+', normalized);
    }

    /// <summary>Formats a shortcut chord for UI display.</summary>
    public static string FormatDisplay(IReadOnlyList<string> keys) =>
        string.Join(" + ", keys.Select(static k => k == "FORWARD_DELETE" ? "Delete" : k));

    private static string[] NormalizeOrder(
        IReadOnlyList<string> keys,
        Dictionary<string, int> modOrder,
        bool preferWindowsDeleteToken)
    {
        var arr = new string[keys.Count];
        for (int i = 0; i < keys.Count; i++)
        {
            arr[i] = NormalizeToken(keys[i], preferWindowsDeleteToken);
        }

        if (arr.Length >= 2)
        {
            bool allModsPrefix = true;
            for (int i = 0; i < arr.Length - 1; i++)
            {
                if (!modOrder.ContainsKey(arr[i]))
                {
                    allModsPrefix = false;
                    break;
                }
            }

            if (allModsPrefix && !modOrder.ContainsKey(arr[^1]))
            {
                Array.Sort(arr, 0, arr.Length - 1, Comparer<string>.Create((a, b) =>
                {
                    int oa = modOrder.TryGetValue(a, out int va) ? va : 99;
                    int ob = modOrder.TryGetValue(b, out int vb) ? vb : 99;
                    return oa.CompareTo(ob);
                }));
            }
        }

        return arr;
    }
}

/// <summary>Kind of parsed explicit shortcut request.</summary>
public enum ShortcutRequestKind
{
    /// <summary>System search launcher (<c>CMD+SPACE</c> / <c>WIN+S</c>).</summary>
    SystemSearch,
    /// <summary>Open a named app via system search launcher.</summary>
    LauncherOpen,
    /// <summary>Standard menu intent (optionally pinned to an exact chord).</summary>
    Menu,
    /// <summary>Explicit keyboard chord.</summary>
    Chord,
}

/// <summary>
/// Deterministic, regex-free parser and verifier for explicit spoken/typed shortcuts
/// mirroring macOS <c>ShortcutRequest</c> with full Windows <c>CTRL</c>/<c>ALT</c>/<c>DELETE</c> parity.
/// </summary>
public sealed record ShortcutRequest(
    ShortcutRequestKind Kind,
    MenuIntent? Intent = null,
    IReadOnlyList<string>? ExactKeys = null,
    string? AppName = null)
{
    /// <summary>
    /// Parses explicit spoken or typed shortcut requests into canonical platform-neutral form.
    /// Translates hotkeys strictly BEFORE calling <c>CoreFfiClient.Validate</c>.
    /// </summary>
    public static ShortcutRequest? Parse(
        string? raw,
        PlatformMode platform = PlatformMode.Windows,
        CoreFfiClient? ffiClient = null)
    {
        if (string.IsNullOrEmpty(raw) || raw.Length > 160 || raw.Contains('\n') || raw.Contains('\r'))
        {
            return null;
        }

        string cleaned = TextRedaction.Trimmed(SpokenPrefix.Clean(raw));
        if (cleaned.Length == 0)
        {
            return null;
        }

        string? searchApp = ParseSystemLauncherAppQuery(cleaned);
        if (searchApp is not null)
        {
            return new ShortcutRequest(ShortcutRequestKind.LauncherOpen, AppName: searchApp);
        }

        string words = cleaned.ToLowerInvariant().TrimEnd('。', '！', '!', '？', '?', '吧', '啊', '呀', ' ');
        foreach (string lead in new[] { "请帮我", "麻烦帮我", "帮我", "请你", "请", "麻烦", "please " })
        {
            if (words.StartsWith(lead, StringComparison.Ordinal))
            {
                words = TextRedaction.Trimmed(words[lead.Length..]);
                break;
            }
        }

        string compact = RemoveWhitespace(words);
        ShortcutRequest? named = compact switch
        {
            "打开聚焦搜索" or "唤出聚焦搜索" or "呼出聚焦搜索" or "打开spotlight" or "呼出spotlight" or "聚焦搜索"
                or "打开开始菜单搜索" or "打开windows搜索" => new ShortcutRequest(ShortcutRequestKind.SystemSearch),
            "分割片段" or "分割当前片段" or "分割选中片段" or "拆分片段" or "分割剪辑" or "splitclip"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.SplitClip),
            "撤销" or "撤销一下" or "撤销上一步" or "还原上一步" or "undo"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Undo),
            "重做" or "重做一下" or "恢复上一步" or "redo"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Redo),
            "复制" or "拷贝" or "复制选中内容" or "copy"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Copy),
            "剪切" or "剪切选中内容" or "cut"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Cut),
            "粘贴" or "粘贴一下" or "paste"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Paste),
            "全选" or "全部选中" or "选中全部" or "selectall"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.SelectAll),
            "保存" or "保存一下" or "保存当前文件" or "保存文档" or "save"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Save),
            "刷新" or "刷新一下" or "刷新页面" or "刷新当前页面" or "重新加载" or "重新载入" or "reload" or "refresh"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Refresh),
            "敲回车" or "按回车" or "按下回车" or "回车一下" or "回车" or "按enter" or "按回车键"
                => new ShortcutRequest(ShortcutRequestKind.Chord, ExactKeys: ["RETURN"]),
            "按esc" or "esc" or "退出键"
                => new ShortcutRequest(ShortcutRequestKind.Chord, ExactKeys: ["ESC"]),
            "按tab" or "下一格" or "下一个输入框"
                => new ShortcutRequest(ShortcutRequestKind.Chord, ExactKeys: ["TAB"]),
            "上一格" or "上一个输入框"
                => new ShortcutRequest(ShortcutRequestKind.Chord, ExactKeys: ["SHIFT", "TAB"]),
            "下一个标签页" or "后一个标签页"
                => new ShortcutRequest(ShortcutRequestKind.Chord, ExactKeys: ["CTRL", "TAB"]),
            "上一个标签页" or "前一个标签页"
                => new ShortcutRequest(ShortcutRequestKind.Chord, ExactKeys: ["CTRL", "SHIFT", "TAB"]),
            "进入全屏" or "退出全屏"
                => new ShortcutRequest(
                    ShortcutRequestKind.Chord,
                    ExactKeys: platform == PlatformMode.Windows ? ["F11"] : ["CMD", "CTRL", "F"]),
            "敲空格" or "按空格" or "按下空格"
                => new ShortcutRequest(ShortcutRequestKind.Chord, ExactKeys: ["SPACE"]),
            "强制刷新"
                => new ShortcutRequest(
                    ShortcutRequestKind.Chord,
                    ExactKeys: platform == PlatformMode.Windows ? ["CTRL", "SHIFT", "R"] : ["CMD", "SHIFT", "R"]),
            "打开查找" or "页面查找" or "在页面中查找" or "openfind"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.OpenFind),
            "查找下一个" or "下一个匹配项" or "findnext"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.FindNext),
            "查找上一个" or "上一个匹配项" or "findprevious"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.FindPrevious),
            "新建标签页" or "新建一个标签页" or "打开新标签页" or "新增标签页" or "newtab"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.NewTab),
            "恢复刚关闭的标签页" or "恢复关闭的标签页" or "重新打开关闭的标签页" or "恢复标签页" or "reopenclosedtab"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.ReopenTab),
            "新建窗口" or "打开新窗口" or "newwindow"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.NewWindow),
            "聚焦地址栏" or "定位地址栏" or "打开地址栏" or "focusaddressbar"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.AddressBar),
            "打开偏好设置" or "偏好设置" or "打开应用设置" or "打开当前应用设置" or "preferences"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Preferences),
            "最小化窗口" or "最小化当前窗口" or "最小化" or "minimize"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Minimize),
            "隐藏当前应用" or "隐藏窗口" or "隐藏当前窗口"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Hide),
            "返回上一页" or "返回上个页面" or "网页后退" or "后退一页" or "后退" or "返回去" or "退回去" or "回到上一页" or "回上一页"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Back),
            "前进下一页" or "网页前进" or "前进一页"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Forward),
            "放大页面" or "放大视图" or "放大字体" or "zoomin"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.ZoomIn),
            "缩小页面" or "缩小视图" or "缩小字体" or "zoomout"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.ZoomOut),
            "实际大小" or "恢复默认缩放" or "重置缩放" or "actualsize"
                => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.ActualSize),
            _ => null,
        };
        if (named is not null)
        {
            return named;
        }

        string? pressPrefix = new[] { "按一下", "按下", "按", "触发", "发送快捷键", "快捷键", "press" }
            .FirstOrDefault(p => compact.StartsWith(p, StringComparison.Ordinal));
        if (pressPrefix is null)
        {
            return null;
        }

        const string plusNameSentinel = "\uE000";
        string tail = compact[pressPrefix.Length..]
            .Replace("加号", plusNameSentinel, StringComparison.Ordinal)
            .Replace("＋", "+", StringComparison.Ordinal)
            .Replace("加上", "+", StringComparison.Ordinal)
            .Replace("加", "+", StringComparison.Ordinal)
            .Replace(plusNameSentinel, "加号", StringComparison.Ordinal);
        if (tail.Length == 0)
        {
            return null;
        }

        string[] rawTokens = tail.Split('+', StringSplitOptions.RemoveEmptyEntries);
        List<string> tokens = rawTokens.Length == 1
            ? SplitGluedChordTokens(rawTokens[0])
            : [.. rawTokens];
        if (tokens.Count is 0 or > 3)
        {
            return null;
        }

        var canonical = new List<string>(tokens.Count);
        foreach (string rawToken in tokens)
        {
            string? mapped = MapSpokenKeyToken(rawToken);
            if (mapped is null)
            {
                return null;
            }
            canonical.Add(mapped);
        }

        // Route explicit user-spoken close/quit chords through menu intents rather than raw key validation.
        IReadOnlyList<string> platformKeys = HotkeyMapping.NormalizeForPlatform(canonical, platform);
        string platformChord = string.Join('+', platformKeys);
        if (platformChord is "CMD+Q" or "ALT+F4")
        {
            return new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Quit, ExactKeys: platformKeys);
        }
        if (platformChord is "CMD+W" or "CTRL+W")
        {
            return new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.CloseWindow, ExactKeys: platformKeys);
        }
        if (platformChord is "CMD+SHIFT+W" or "CTRL+SHIFT+W")
        {
            return new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.CloseWindow, ExactKeys: platformKeys);
        }

        // Validate translated keys strictly via Rust core when available.
        if (ffiClient is not null)
        {
            byte[] json = JsonSerializer.SerializeToUtf8Bytes(
                new CoreAction { Kind = ActionKind.Key, Keys = platformKeys },
                CoreJsonOptions.Ffi);
            CoreValidationResult check = ffiClient.Validate(json, platform);
            if (!check.IsValid || check.Action?.Keys is null || check.Action.Keys.Count == 0)
            {
                return null;
            }
            platformKeys = check.Action.Keys;
            platformChord = string.Join('+', platformKeys);
        }

        return platformChord switch
        {
            "CMD+SPACE" or "WIN+S" => new ShortcutRequest(ShortcutRequestKind.SystemSearch),
            "CMD+Z" or "CTRL+Z" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Undo, ExactKeys: platformKeys),
            "CMD+SHIFT+Z" or "CTRL+Y" or "CMD+Y" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Redo, ExactKeys: platformKeys),
            "CMD+A" or "CTRL+A" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.SelectAll, ExactKeys: platformKeys),
            "CMD+C" or "CTRL+C" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Copy, ExactKeys: platformKeys),
            "CMD+X" or "CTRL+X" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Cut, ExactKeys: platformKeys),
            "CMD+V" or "CTRL+V" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Paste, ExactKeys: platformKeys),
            "CMD+S" or "CTRL+S" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Save, ExactKeys: platformKeys),
            "CMD+R" or "CTRL+R" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Refresh, ExactKeys: platformKeys),
            "CMD+F" or "CTRL+F" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.OpenFind, ExactKeys: platformKeys),
            "CMD+G" or "F3" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.FindNext, ExactKeys: platformKeys),
            "CMD+SHIFT+G" or "SHIFT+F3" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.FindPrevious, ExactKeys: platformKeys),
            "CMD+T" or "CTRL+T" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.NewTab, ExactKeys: platformKeys),
            "CMD+SHIFT+T" or "CTRL+SHIFT+T" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.ReopenTab, ExactKeys: platformKeys),
            "CMD+N" or "CTRL+N" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.NewWindow, ExactKeys: platformKeys),
            "CMD+L" or "CTRL+L" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.AddressBar, ExactKeys: platformKeys),
            "CMD+," or "CTRL+," => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Preferences, ExactKeys: platformKeys),
            "CMD+B" or "CTRL+B" or "CMD+K" or "CTRL+K" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.SplitClip, ExactKeys: platformKeys),
            "CMD+[" or "ALT+LEFT" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Back, ExactKeys: platformKeys),
            "CMD+]" or "ALT+RIGHT" => new ShortcutRequest(ShortcutRequestKind.Menu, Intent: MenuIntent.Forward, ExactKeys: platformKeys),
            _ => new ShortcutRequest(ShortcutRequestKind.Chord, ExactKeys: platformKeys),
        };
    }

    /// <summary>
    /// Resolves and verifies the platform-native shortcut keys against policy, protection flags,
    /// and OS hotkey conflict scanning.
    /// </summary>
    public async Task<(IReadOnlyList<string> Keys, string Route, string Description)> ResolveKeysAsync(
        Observation frame,
        IPlatformPolicy policy,
        IInputInjector inputInjector,
        Func<int, MenuIntent, CancellationToken, Task<MenuBinding>>? menuLookup = null,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(frame);
        ArgumentNullException.ThrowIfNull(policy);
        ArgumentNullException.ThrowIfNull(inputInjector);

        if (frame.Accessibility.Secure || policy.IsProtectedApp(frame.BundleOrAppId))
        {
            throw new DiveError("当前窗口处于保护状态，未派发快捷键。");
        }

        IReadOnlyList<string> chosen;
        string route;
        string description;

        switch (Kind)
        {
            case ShortcutRequestKind.SystemSearch:
                chosen = policy.Platform == PlatformMode.Windows ? ["WIN", "S"] : ["CMD", "SPACE"];
                route = "system." + string.Join('+', chosen);
                description = policy.Platform == PlatformMode.Windows ? "Win + S（系统搜索）" : "Command + 空格（聚焦搜索）";
                break;

            case ShortcutRequestKind.LauncherOpen:
                chosen = policy.Platform == PlatformMode.Windows ? ["WIN", "S"] : ["CMD", "SPACE"];
                route = "system.launcher";
                description = $"系统搜索打开 {AppName}";
                break;

            case ShortcutRequestKind.Menu when Intent.HasValue:
            {
                MenuIntent intent = Intent.Value;
                MenuBinding binding = menuLookup is not null
                    ? await menuLookup(frame.ProcessId, intent, ct).ConfigureAwait(false)
                    : new MenuBinding.Unavailable();
                ct.ThrowIfCancellationRequested();

                switch (binding)
                {
                    case MenuBinding.Disabled:
                        throw new DiveError($"当前菜单中的「{intent.GetDescription()}」暂不可用。");
                    case MenuBinding.Shortcut s:
                        IReadOnlyList<string> translatedFound = policy.TranslateHotkeys(s.Keys, frame.BundleOrAppId);
                        if (ExactKeys is not null && !ExactKeys.SequenceEqual(translatedFound, StringComparer.OrdinalIgnoreCase))
                        {
                            throw new DiveError($"请求的快捷键与当前应用菜单绑定（{string.Join('+', translatedFound)}）不一致，未派发。");
                        }
                        chosen = translatedFound;
                        route = "menu." + string.Join('+', chosen);
                        break;
                    default:
                        if (ExactKeys is not null)
                        {
                            chosen = policy.TranslateHotkeys(ExactKeys, frame.BundleOrAppId);
                            route = "system." + string.Join('+', chosen);
                        }
                        else if (intent.GetStandardFallback(policy.Platform) is IReadOnlyList<string> fallback)
                        {
                            chosen = policy.TranslateHotkeys(fallback, frame.BundleOrAppId);
                            route = "standard." + string.Join('+', chosen);
                        }
                        else
                        {
                            throw new DiveError($"未在当前应用菜单中找到可用的「{intent.GetDescription()}」快捷键，未盲发。");
                        }
                        break;
                }
                description = intent.GetDescription();
                break;
            }

            case ShortcutRequestKind.Chord when ExactKeys is { Count: > 0 }:
                chosen = policy.TranslateHotkeys(ExactKeys, frame.BundleOrAppId);
                route = "system." + string.Join('+', chosen);
                description = HotkeyMapping.FormatDisplay(chosen);
                break;

            default:
                throw new DiveError("快捷键请求无效。");
        }

        if (Kind != ShortcutRequestKind.SystemSearch && Kind != ShortcutRequestKind.LauncherOpen)
        {
            var bindingProbe = new HotkeyBinding("dispatch-probe", chosen, HotkeyMapping.FormatDisplay(chosen), IsGlobal: false);
            IReadOnlyList<HotkeyConflict> conflicts = await inputInjector
                .ScanHotkeyConflictsAsync([bindingProbe], ct)
                .ConfigureAwait(false);
            if (conflicts.Count > 0)
            {
                throw new DiveError($"组合键 {HotkeyMapping.FormatDisplay(chosen)} 已被系统全局快捷键占用，未向应用派发。");
            }
        }

        return (chosen, route, description);
    }

    private static string? ParseSystemLauncherAppQuery(string text)
    {
        string lower = text.ToLowerInvariant();
        string? extracted = null;

        string[] leads = ["通过", "使用", "用", "按一下", "按下", "按"];
        string? lead = leads.FirstOrDefault(l => lower.StartsWith(l, StringComparison.Ordinal));
        if (lead is not null)
        {
            int openIdx = lower.IndexOf("打开", lead.Length, StringComparison.Ordinal);
            if (openIdx >= lead.Length)
            {
                string route = RemoveWhitespace(lower[lead.Length..openIdx]);
                bool byName = route is "聚焦搜索" or "聚焦" or "spotlight" or "spotlight搜索" or "开始菜单搜索" or "windows搜索";
                bool byKey = new[] { "command", "cmd", "⌘", "win", "windows" }.Any(p =>
                {
                    if (!route.StartsWith(p, StringComparison.Ordinal))
                    {
                        return false;
                    }
                    string rem = route[p.Length..].TrimStart('+', '＋', '加');
                    return rem is "空格" or "空格键" or "space" or "s";
                });
                if (byKey || (byName && !lead.StartsWith('按')))
                {
                    extracted = text[(openIdx + 2)..];
                }
            }
        }
        else if (lower.StartsWith("use spotlight to open ", StringComparison.Ordinal))
        {
            extracted = text["use spotlight to open ".Length..];
        }
        else if (lower.StartsWith("using spotlight open ", StringComparison.Ordinal))
        {
            extracted = text["using spotlight open ".Length..];
        }

        if (extracted is null)
        {
            return null;
        }

        string name = TextRedaction.Trimmed(extracted).TrimEnd('。', '！', '!', '吧', '啊', ' ');
        if (name.EndsWith("一下", StringComparison.Ordinal) && name.Length > 2)
        {
            name = TextRedaction.Trimmed(name[..^2]);
        }

        return IsSafeLauncherName(name) ? name : null;
    }

    private static bool IsSafeLauncherName(string name)
    {
        if (name.Length is 0 or > 80
            || !string.Equals(name, TextRedaction.Trimmed(name), StringComparison.Ordinal)
            || !string.Equals(name, TextRedaction.Redact(name), StringComparison.Ordinal))
        {
            return false;
        }

        bool hasAlnum = false;
        foreach (char c in name)
        {
            if (char.IsLetterOrDigit(c))
            {
                hasAlnum = true;
            }
            else if (!" .-+_&()".Contains(c))
            {
                return false;
            }
        }
        return hasAlnum;
    }

    private static List<string> SplitGluedChordTokens(string raw)
    {
        var tokens = new List<string>(3);
        ReadOnlySpan<char> rest = raw.AsSpan();
        (string[] Prefixes, string Canonical)[] modTable =
        [
            (["command", "cmd", "⌘", "苹果键", "花键"], "CMD"),
            (["windows", "win", "super", "meta"], "WIN"),
            (["control", "ctrl", "⌃"], "CTRL"),
            (["option", "opt", "alt", "⌥"], "ALT"),
            (["shift", "⇧"], "SHIFT"),
        ];

        int guard = 0;
        while (!rest.IsEmpty && guard < 4)
        {
            guard++;
            bool matched = false;
            foreach (var entry in modTable)
            {
                foreach (string p in entry.Prefixes)
                {
                    if (rest.StartsWith(p, StringComparison.OrdinalIgnoreCase))
                    {
                        tokens.Add(entry.Canonical);
                        rest = rest[p.Length..];
                        matched = true;
                        break;
                    }
                }
                if (matched)
                {
                    break;
                }
            }
            if (!matched)
            {
                break;
            }
        }

        if (!rest.IsEmpty)
        {
            tokens.Add(rest.ToString());
        }
        return tokens;
    }

    private static string? MapSpokenKeyToken(string rawToken)
    {
        string lower = TextRedaction.Trimmed(rawToken).ToLowerInvariant();
        if (lower.Length == 0)
        {
            return null;
        }

        string mapped = lower switch
        {
            "command" or "cmd" or "⌘" or "苹果键" or "花键" => "CMD",
            "windows" or "win" or "super" or "meta" => "WIN",
            "shift" or "⇧" => "SHIFT",
            "option" or "opt" or "alt" or "⌥" => "ALT",
            "control" or "ctrl" or "⌃" => "CTRL",
            "space" or "空格" or "空格键" => "SPACE",
            "return" or "enter" or "回车" or "回车键" or "↩" => "RETURN",
            "esc" or "escape" or "退出键" or "⎋" => "ESC",
            "tab" or "制表键" => "TAB",
            "backspace" or "退格" or "⌫" => "BACKSPACE",
            "delete" or "del" or "forwarddelete" or "向前删除" or "删除键" or "⌦" => "DELETE",
            "up" or "上" or "向上" or "上方向键" => "UP",
            "down" or "下" or "向下" or "下方向键" => "DOWN",
            "left" or "左" or "向左" or "左方向键" => "LEFT",
            "right" or "右" or "向右" or "右方向键" => "RIGHT",
            "home" => "HOME",
            "end" => "END",
            "pageup" or "page_up" or "上一页键" => "PAGEUP",
            "pagedown" or "page_down" or "下一页键" => "PAGEDOWN",
            "comma" or "," or "，" or "逗号" => ",",
            "period" or "dot" or "." or "。" or "句号" => ".",
            "slash" or "/" or "斜杠" => "/",
            "equal" or "equals" or "plus" or "=" or "+" or "加号" or "等号" => "=",
            "minus" or "hyphen" or "-" or "减号" => "-",
            "leftbracket" or "[" or "【" or "左中括号" or "左方括号" => "[",
            "rightbracket" or "]" or "】" or "右中括号" or "右方括号" => "]",
            "semicolon" or ";" or "；" or "分号" => ";",
            "quote" or "apostrophe" or "'" or "引号" or "单引号" => "'",
            "backslash" or "\\" or "反斜杠" => "\\",
            "backtick" or "grave" or "`" or "反引号" => "`",
            "f1" or "f2" or "f3" or "f4" or "f5" or "f6" or "f7" or "f8" or "f9" or "f10" or "f11" or "f12" => lower.ToUpperInvariant(),
            _ => lower.Length == 1 && IsAsciiAlphaNum(lower[0]) ? lower.ToUpperInvariant() : string.Empty,
        };

        return mapped.Length > 0 ? mapped : null;
    }

    private static string RemoveWhitespace(string value)
    {
        var sb = new System.Text.StringBuilder(value.Length);
        foreach (char c in value)
        {
            if (!char.IsWhiteSpace(c))
            {
                sb.Append(c);
            }
        }
        return sb.ToString();
    }

    private static bool IsAsciiAlphaNum(char c) =>
        (c is >= 'a' and <= 'z') || (c is >= '0' and <= '9');
}
