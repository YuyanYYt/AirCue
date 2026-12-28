using System.Diagnostics;
using System.Text.Json;
using AirCue.Core.Domain;
using Microsoft.Win32;

namespace AirCue.Platform.Windows.Input;

/// <summary>
/// Detects conflicts between requested AirCue hotkeys and known Windows system bindings,
/// Microsoft PowerToys utilities (<c>Alt+Space</c>, <c>Win+Shift+T</c>, etc.), running processes,
/// and registry configuration flags.
/// </summary>
public sealed class PowerToysConflictDetector
{
    private const long MaxSettingsBytes = 512 * 1024;

    private static readonly string[] PowerToysProcessNames =
    [
        "PowerToys",
        "PowerToys.PowerLauncher",
        "PowerToys.FancyZones",
        "PowerToys.ColorPickerUI",
        "PowerToys.TextExtractor",
        "PowerToys.AlwaysOnTop",
        "PowerToys.CmdPal",
        "PowerToys.CropAndLock",
        "PowerToys.Awake",
    ];

    private static readonly Dictionary<string, (string Source, string Reason)> WindowsReservedHotkeys =
        new(StringComparer.OrdinalIgnoreCase)
        {
            ["WIN+SHIFT+S"] = ("Windows Snipping Tool", "Reserved by Windows screen capture overlay."),
            ["WIN+V"] = ("Windows Clipboard History", "Reserved by Windows clipboard history panel."),
            ["WIN+SPACE"] = ("Windows Input Switcher", "Reserved for keyboard/IME language switching."),
            ["WIN+G"] = ("Xbox Game Bar", "Reserved by Windows Game Bar overlay."),
            ["WIN+H"] = ("Windows Voice Typing", "Reserved by Windows built-in voice dictation."),
            ["WIN+L"] = ("Windows Lock Screen", "OS-reserved lock screen shortcut."),
            ["WIN+TAB"] = ("Windows Task View", "Reserved by Windows Task View switcher."),
            ["WIN+D"] = ("Windows Desktop", "Reserved to toggle desktop visibility."),
            ["WIN+R"] = ("Windows Run", "Reserved by the Run dialog."),
            ["WIN+E"] = ("Windows File Explorer", "Reserved to launch File Explorer."),
            ["WIN+X"] = ("Windows Quick Link", "Reserved by Power User menu."),
            ["WIN+A"] = ("Windows Quick Settings", "Reserved by Quick Settings flyout."),
            ["WIN+N"] = ("Windows Notification Center", "Reserved by Notification Center."),
            ["CTRL+SHIFT+ESC"] = ("Windows Task Manager", "OS-reserved Task Manager shortcut."),
            ["CTRL+ALT+DELETE"] = ("Windows Security Attention Sequence", "Protected kernel SAS sequence."),
            ["ALT+TAB"] = ("Windows Window Switcher", "OS-reserved window switcher."),
            ["ALT+SHIFT+TAB"] = ("Windows Window Switcher", "OS-reserved reverse window switcher."),
            ["ALT+F4"] = ("Windows Close Window", "Reserved to close the active window."),
        };

    private static readonly Dictionary<string, (string Source, string Reason, string ProcessName)> PowerToysDefaultHotkeys =
        new(StringComparer.OrdinalIgnoreCase)
        {
            ["ALT+SPACE"] = ("PowerToys Run", "Default PowerToys Run launcher shortcut.", "PowerToys.PowerLauncher"),
            ["WIN+SHIFT+T"] = ("PowerToys Text Extractor", "Default PowerToys OCR Text Extractor shortcut.", "PowerToys.TextExtractor"),
            ["WIN+SHIFT+C"] = ("PowerToys Color Picker", "Default PowerToys Color Picker shortcut.", "PowerToys.ColorPickerUI"),
            ["WIN+SHIFT+M"] = ("PowerToys Mouse Utilities / Awake", "Default PowerToys shortcut may intercept this chord.", "PowerToys"),
            ["WIN+SHIFT+R"] = ("PowerToys Screen Ruler", "Default PowerToys Screen Ruler shortcut.", "PowerToys"),
            ["WIN+CTRL+T"] = ("PowerToys Always on Top", "Default PowerToys Always on Top pin shortcut.", "PowerToys.AlwaysOnTop"),
            ["WIN+ALT+SPACE"] = ("PowerToys Command Palette", "PowerToys Command Palette activation shortcut.", "PowerToys.CmdPal"),
            ["WIN+CTRL+ALT+T"] = ("PowerToys Crop and Lock", "Default PowerToys Crop and Lock shortcut.", "PowerToys.CropAndLock"),
        };

    /// <summary>Scans requested bindings for Windows built-in, PowerToys, and registry-detected conflicts.</summary>
    public Task<IReadOnlyList<HotkeyConflict>> DetectConflictsAsync(
        IReadOnlyList<HotkeyBinding> bindings,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(bindings);
        ct.ThrowIfCancellationRequested();

        var conflicts = new List<HotkeyConflict>();
        var runningPowerToys = GetRunningPowerToysProcesses();
        bool powerToysInstalled = runningPowerToys.Count > 0 || IsPowerToysInstalledInRegistry();
        bool clipboardHistoryEnabled = IsClipboardHistoryEnabled();
        bool gameBarEnabled = IsGameBarEnabled();
        var disabledExplorerHotkeys = GetDisabledExplorerHotkeys();
        var configuredPowerToysChords = powerToysInstalled ? LoadPowerToysConfiguredChords() : new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        foreach (HotkeyBinding binding in bindings)
        {
            ct.ThrowIfCancellationRequested();
            string normalized = NormalizeChord(binding.Keys);
            if (normalized.Length == 0)
            {
                continue;
            }

            if (WindowsReservedHotkeys.TryGetValue(normalized, out var winConflict))
            {
                if (string.Equals(normalized, "WIN+V", StringComparison.OrdinalIgnoreCase) && !clipboardHistoryEnabled)
                {
                    continue;
                }
                if (string.Equals(normalized, "WIN+G", StringComparison.OrdinalIgnoreCase) && !gameBarEnabled)
                {
                    continue;
                }
                if (normalized.StartsWith("WIN+", StringComparison.OrdinalIgnoreCase)
                    && normalized.Length == 5
                    && disabledExplorerHotkeys.Contains(normalized[4]))
                {
                    continue;
                }

                conflicts.Add(new HotkeyConflict(binding, winConflict.Source, winConflict.Reason));
                continue;
            }

            if (configuredPowerToysChords.TryGetValue(normalized, out string? customModule))
            {
                conflicts.Add(new HotkeyConflict(
                    binding,
                    $"PowerToys ({customModule})",
                    "Active shortcut found in PowerToys user settings."));
                continue;
            }

            if (PowerToysDefaultHotkeys.TryGetValue(normalized, out var ptConflict))
            {
                bool moduleRunning = runningPowerToys.Contains(ptConflict.ProcessName, StringComparer.OrdinalIgnoreCase)
                    || runningPowerToys.Contains("PowerToys", StringComparer.OrdinalIgnoreCase);
                if (moduleRunning)
                {
                    conflicts.Add(new HotkeyConflict(binding, ptConflict.Source, $"{ptConflict.Reason} (process running)"));
                }
                else if (powerToysInstalled)
                {
                    conflicts.Add(new HotkeyConflict(binding, ptConflict.Source, $"{ptConflict.Reason} (PowerToys installed)"));
                }
                else if (string.Equals(normalized, "ALT+SPACE", StringComparison.OrdinalIgnoreCase))
                {
                    conflicts.Add(new HotkeyConflict(binding, "Windows System Menu / PowerToys Run", "Alt+Space opens the active window system menu and conflicts with PowerToys Run."));
                }
            }
        }

        return Task.FromResult<IReadOnlyList<HotkeyConflict>>(conflicts);
    }

    /// <summary>Returns the list of currently running PowerToys process names.</summary>
    public static IReadOnlyList<string> GetRunningPowerToysProcesses()
    {
        var active = new List<string>();
        foreach (string name in PowerToysProcessNames)
        {
            Process[] matches = [];
            try
            {
                matches = Process.GetProcessesByName(name);
                if (matches.Length > 0)
                {
                    active.Add(name);
                }
            }
            catch (Exception ex) when (ex is InvalidOperationException or PlatformNotSupportedException)
            {
                // Ignore inaccessible process queries.
            }
            finally
            {
                foreach (Process p in matches)
                {
                    p.Dispose();
                }
            }
        }
        return active;
    }

    /// <summary>Checks uninstall registry hives for Microsoft PowerToys.</summary>
    public static bool IsPowerToysInstalledInRegistry()
    {
        string[] uninstallPaths =
        [
            @"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
            @"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall",
        ];

        foreach (RegistryKey root in new[] { Registry.CurrentUser, Registry.LocalMachine })
        {
            foreach (string path in uninstallPaths)
            {
                try
                {
                    using RegistryKey? baseKey = root.OpenSubKey(path, writable: false);
                    if (baseKey is null)
                    {
                        continue;
                    }
                    foreach (string subName in baseKey.GetSubKeyNames())
                    {
                        using RegistryKey? sub = baseKey.OpenSubKey(subName, writable: false);
                        string? displayName = sub?.GetValue("DisplayName") as string;
                        if (!string.IsNullOrEmpty(displayName)
                            && displayName.Contains("PowerToys", StringComparison.OrdinalIgnoreCase))
                        {
                            return true;
                        }
                    }
                }
                catch (Exception ex) when (ex is UnauthorizedAccessException or System.Security.SecurityException or IOException)
                {
                    // Continue scanning remaining hives.
                }
            }
        }

        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        return !string.IsNullOrEmpty(localAppData)
            && Directory.Exists(Path.Combine(localAppData, "Microsoft", "PowerToys"));
    }

    /// <summary>Normalizes a key sequence into canonical sorted chord notation (e.g. <c>CTRL+ALT+SPACE</c>).</summary>
    public static string NormalizeChord(IReadOnlyList<string> keys)
    {
        if (keys is null || keys.Count == 0)
        {
            return string.Empty;
        }

        var mods = new List<string>(3);
        string? primary = null;
        foreach (string raw in keys)
        {
            string k = (raw ?? string.Empty).Trim().ToUpperInvariant() switch
            {
                "CONTROL" or "LCTRL" or "RCTRL" => "CTRL",
                "OPTION" or "MENU" or "LALT" or "RALT" => "ALT",
                "LSHIFT" or "RSHIFT" => "SHIFT",
                "WINDOWS" or "SUPER" or "META" or "LWIN" or "RWIN" => "WIN",
                "COMMAND" => "CMD",
                "ENTER" => "RETURN",
                "ESCAPE" => "ESC",
                var other => other,
            };

            if (k.Length == 0)
            {
                continue;
            }

            if (k is "CTRL" or "ALT" or "SHIFT" or "WIN" or "CMD")
            {
                if (!mods.Contains(k, StringComparer.Ordinal))
                {
                    mods.Add(k);
                }
            }
            else
            {
                primary = k;
            }
        }

        mods.Sort(static (a, b) => ModifierRank(a).CompareTo(ModifierRank(b)));
        if (primary is not null)
        {
            mods.Add(primary);
        }

        return string.Join('+', mods);
    }

    private static int ModifierRank(string mod) => mod switch
    {
        "CTRL" => 0,
        "WIN" => 1,
        "ALT" => 2,
        "SHIFT" => 3,
        "CMD" => 4,
        _ => 5,
    };

    private static bool IsClipboardHistoryEnabled()
    {
        try
        {
            using RegistryKey? key = Registry.CurrentUser.OpenSubKey(@"SOFTWARE\Microsoft\Clipboard", writable: false);
            return key?.GetValue("EnableClipboardHistory") is int v ? v != 0 : true;
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or System.Security.SecurityException or IOException)
        {
            return true;
        }
    }

    private static bool IsGameBarEnabled()
    {
        try
        {
            using RegistryKey? key = Registry.CurrentUser.OpenSubKey(@"SOFTWARE\Microsoft\GameBar", writable: false);
            return key?.GetValue("UseNexusForGameBarEnabled") is int v ? v != 0 : true;
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or System.Security.SecurityException or IOException)
        {
            return true;
        }
    }

    private static HashSet<char> GetDisabledExplorerHotkeys()
    {
        var result = new HashSet<char>();
        try
        {
            using RegistryKey? key = Registry.CurrentUser.OpenSubKey(
                @"SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\Advanced",
                writable: false);
            if (key?.GetValue("DisabledHotkeys") is string disabled)
            {
                foreach (char ch in disabled)
                {
                    result.Add(char.ToUpperInvariant(ch));
                }
            }
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or System.Security.SecurityException or IOException)
        {
            // Ignore registry access failures.
        }
        return result;
    }

    private static Dictionary<string, string> LoadPowerToysConfiguredChords()
    {
        var found = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        string root = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Microsoft",
            "PowerToys");
        if (!Directory.Exists(root))
        {
            return found;
        }

        (string Module, string FilePath)[] moduleFiles =
        [
            ("PowerToys Run", Path.Combine(root, "PowerToys Run", "settings.json")),
            ("ColorPicker", Path.Combine(root, "ColorPicker", "settings.json")),
            ("TextExtractor", Path.Combine(root, "TextExtractor", "settings.json")),
            ("AlwaysOnTop", Path.Combine(root, "AlwaysOnTop", "settings.json")),
            ("CropAndLock", Path.Combine(root, "CropAndLock", "settings.json")),
        ];

        foreach ((string module, string path) in moduleFiles)
        {
            try
            {
                var info = new FileInfo(path);
                if (!info.Exists || info.Length > MaxSettingsBytes)
                {
                    continue;
                }

                using FileStream stream = File.OpenRead(path);
                using JsonDocument doc = JsonDocument.Parse(stream);
                if (!doc.RootElement.TryGetProperty("properties", out JsonElement props))
                {
                    continue;
                }

                foreach (JsonProperty prop in props.EnumerateObject())
                {
                    if (!prop.Name.Contains("shortcut", StringComparison.OrdinalIgnoreCase)
                        && !prop.Name.Contains("hotkey", StringComparison.OrdinalIgnoreCase))
                    {
                        continue;
                    }

                    if (TryParsePowerToysHotkey(prop.Value, out string chord))
                    {
                        found[chord] = module;
                    }
                }
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
            {
                // Skip unreadable or malformed PowerToys settings files.
            }
        }

        return found;
    }

    private static bool TryParsePowerToysHotkey(JsonElement element, out string chord)
    {
        chord = string.Empty;
        JsonElement target = element;
        if (element.ValueKind == JsonValueKind.Object
            && element.TryGetProperty("value", out JsonElement inner)
            && inner.ValueKind == JsonValueKind.Object)
        {
            target = inner;
        }

        if (target.ValueKind != JsonValueKind.Object)
        {
            return false;
        }

        bool win = target.TryGetProperty("win", out JsonElement w) && w.ValueKind == JsonValueKind.True;
        bool ctrl = target.TryGetProperty("ctrl", out JsonElement c) && c.ValueKind == JsonValueKind.True;
        bool alt = target.TryGetProperty("alt", out JsonElement a) && a.ValueKind == JsonValueKind.True;
        bool shift = target.TryGetProperty("shift", out JsonElement s) && s.ValueKind == JsonValueKind.True;
        int code = target.TryGetProperty("code", out JsonElement codeEl) && codeEl.TryGetInt32(out int vk) ? vk : 0;
        if (code <= 0)
        {
            return false;
        }

        string keyName = VirtualKeyToToken((uint)code);
        if (keyName.Length == 0)
        {
            return false;
        }

        var parts = new List<string>(5);
        if (ctrl) parts.Add("CTRL");
        if (win) parts.Add("WIN");
        if (alt) parts.Add("ALT");
        if (shift) parts.Add("SHIFT");
        parts.Add(keyName);
        chord = NormalizeChord(parts);
        return chord.Length > 0;
    }

    private static string VirtualKeyToToken(uint vk) => vk switch
    {
        >= 0x41 and <= 0x5A => ((char)vk).ToString(),
        >= 0x30 and <= 0x39 => ((char)vk).ToString(),
        0x20 => "SPACE",
        0x0D => "RETURN",
        0x09 => "TAB",
        0x1B => "ESC",
        0x2E => "DELETE",
        0x08 => "BACKSPACE",
        >= 0x70 and <= 0x7B => $"F{vk - 0x6F}",
        _ => string.Empty,
    };
}
