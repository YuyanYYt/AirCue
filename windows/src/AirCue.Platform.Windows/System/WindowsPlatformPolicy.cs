using AirCue.Core.Domain;
using AirCue.Core.Interfaces;

namespace AirCue.Platform.Windows.OsSystem;

/// <summary>
/// Enforcement classification matching the shared Rust safety core (<c>Core/src/lib.rs</c>
/// <c>platform_windows::review_windows</c>).
/// </summary>
public enum RiskActionClass
{
    /// <summary>Permitted without extra prompt (subject to Rust core review).</summary>
    Allow,
    /// <summary>Requires explicit user confirmation or pausing automation (<c>CONFIRM_OR_PAUSE</c>).</summary>
    ConfirmOrPause,
    /// <summary>Strictly prohibited (<c>HARD_BLOCK</c>).</summary>
    HardBlock,
}

/// <summary>
/// Windows 11 implementation of <see cref="IPlatformPolicy"/> matching <c>Core/src/lib.rs</c>
/// (<c>platform_windows</c>) process lists, sensitive substrings, and hotkey translations.
/// </summary>
public sealed class WindowsPlatformPolicy : IPlatformPolicy
{
    private static readonly HashSet<string> CriticalOsProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "csrss",
        "lsass",
        "winlogon",
        "services",
        "svchost",
        "smss",
        "wininit",
        "dwm",
        "consent",
        "logonui",
        "lockapp",
        "securityhealthhost",
        "system",
        "sihost",
        "securityhealthservice",
        "msmpeng",
        "explorer",
    };

    private static readonly HashSet<string> SecureDesktopProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "consent",
        "logonui",
        "lockapp",
        "credentialuibroker",
        "credentialui",
        "securityhealthhost",
        "lsass",
        "winlogon",
        "dwm",
    };

    private static readonly HashSet<string> VaultProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "1password",
        "bitwarden",
        "keepass",
        "keepassxc",
        "dashlane",
        "lastpass",
        "enpass",
        "nordpass",
        "protonpass",
        "roboform",
        "keeper",
        "vaultcmd",
        "credwiz",
        "credentialui",
        "credentialuibroker",
        "consent",
        "logonui",
        "lsass",
        "winlogon",
        "dwm",
    };

    private static readonly HashSet<string> TerminalProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "windowsterminal",
        "wt",
        "cmd",
        "powershell",
        "powershell_ise",
        "pwsh",
        "conhost",
        "openconsole",
        "alacritty",
        "wezterm",
        "wezterm-gui",
        "kitty",
        "hyper",
        "tabby",
        "mintty",
        "git-bash",
        "bash",
        "wsl",
        "wslg",
        "putty",
        "terminus",
        "cmder",
        "conemu",
        "conemu64",
        "rio",
        "warp",
    };

    private static readonly HashSet<string> HighRiskSettingsProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "systemsettings",
        "control",
        "mmc",
        "regedit",
        "regedt32",
        "gpedit",
        "secpol",
        "services",
        "taskmgr",
        "devmgmt",
        "diskmgmt",
        "compmgmt",
        "eventvwr",
        "lusrmgr",
        "wf",
        "msconfig",
        "resmon",
        "perfmon",
        "certmgr",
        "certlm",
        "cleanmgr",
        "dfrgui",
        "systempropertiesadvanced",
        "systempropertiesprotection",
        "optionalfeatures",
        "appwiz",
        "ncpa",
        "windowsdefender",
        "sechealthui",
        "securityhealthsystray",
        "ms-settings",
    };

    private static readonly HashSet<string> BrowserProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "chrome",
        "msedge",
        "firefox",
        "brave",
        "opera",
        "vivaldi",
        "arc",
        "waterfox",
        "chromium",
    };

    private static readonly HashSet<string> OpaqueCanvasProcesses = new(StringComparer.OrdinalIgnoreCase)
    {
        "photoshop",
        "illustrator",
        "premiere",
        "afterfx",
        "blender",
        "unity",
        "unrealeditor",
        "figma",
        "obs64",
        "capcut",
        "jianyingpro",
        "davinciresolve",
        "resolve",
        "wechat",
        "weixin",
        "qq",
        "feishu",
        "lark",
        "dingtalk",
    };

    private static readonly string[] VaultSubstrings =
    [
        "1password",
        "bitwarden",
        "keepass",
        "dashlane",
        "lastpass",
        "credential manager",
        "凭据管理器",
        "windows hello",
        "passkey",
        "keychain",
        "钥匙串",
    ];

    private static readonly string[] SensitiveSubstrings =
    [
        "password",
        "passwd",
        "api_key",
        "api-key",
        "apikey",
        "access_token",
        "bearer ",
        "secret",
        "private key",
        "recovery code",
        "otp",
        "密码",
        "验证码",
        "私钥",
        "恢复码",
        "turn off defender",
        "turn off firewall",
        "disable real-time protection",
        "关闭防火墙",
        "禁用实时保护",
        "重置此电脑",
        "恢复出厂设置",
        "delete permanently",
        "permanently delete",
        "empty recycle bin",
    ];

    /// <summary>Shared default singleton instance.</summary>
    public static WindowsPlatformPolicy Shared { get; } = new();

    /// <inheritdoc />
    public PlatformMode Platform => PlatformMode.Windows;

    /// <inheritdoc />
    public string OsName => "windows";

    /// <inheritdoc />
    /// <remarks>
    /// MUST execute strictly BEFORE <c>cpt_validate_platform</c> and <c>cpt_review_platform</c>.
    /// Implements <c>CMD -&gt; CTRL</c>, <c>CMD+Q -&gt; ALT+F4</c>, <c>CMD+[/] -&gt; ALT+LEFT/RIGHT</c>,
    /// and <c>CMD+BACKSPACE -&gt; DELETE | SHIFT+DELETE</c>.
    /// </remarks>
    public IReadOnlyList<string> TranslateHotkeys(
        IReadOnlyList<string> canonicalKeys,
        string? targetAppId = null,
        bool isDestructiveDeleteContext = false)
    {
        _ = targetAppId;
        if (canonicalKeys is null || canonicalKeys.Count == 0)
        {
            return [];
        }

        var normalized = new List<string>(canonicalKeys.Count);
        foreach (string raw in canonicalKeys)
        {
            string k = (raw ?? string.Empty).Trim().ToUpperInvariant() switch
            {
                "CONTROL" or "⌃" or "LCTRL" or "RCTRL" => "CTRL",
                "OPTION" or "⌥" or "MENU" or "LALT" or "RALT" => "ALT",
                "LSHIFT" or "RSHIFT" or "⇧" => "SHIFT",
                "WINDOWS" or "SUPER" or "META" or "LWIN" or "RWIN" => "WIN",
                "COMMAND" or "⌘" => "CMD",
                "ENTER" or "↩" => "RETURN",
                "ESCAPE" or "⎋" => "ESC",
                "BACK" or "⌫" => "BACKSPACE",
                "DEL" or "FORWARDDELETE" or "⌦" => "DELETE",
                var other => other,
            };
            if (k.Length > 0)
            {
                normalized.Add(k);
            }
        }

        if (normalized.Count == 2 && normalized.Contains("CMD", StringComparer.Ordinal))
        {
            string nonMod = normalized.First(static k => !string.Equals(k, "CMD", StringComparison.Ordinal));
            switch (nonMod)
            {
                case "Q":
                    return ["ALT", "F4"];
                case "[":
                    return ["ALT", "LEFT"];
                case "]":
                    return ["ALT", "RIGHT"];
                case "BACKSPACE":
                    return isDestructiveDeleteContext ? ["SHIFT", "DELETE"] : ["DELETE"];
            }
        }

        for (int i = 0; i < normalized.Count; i++)
        {
            if (string.Equals(normalized[i], "CMD", StringComparison.Ordinal))
            {
                normalized[i] = "CTRL";
            }
        }

        if (normalized.Count >= 2)
        {
            int modCount = normalized.Count - 1;
            if (normalized.Take(modCount).All(IsModifier) && !IsModifier(normalized[^1]))
            {
                var mods = normalized.Take(modCount)
                    .Distinct(StringComparer.Ordinal)
                    .OrderBy(ModifierRank)
                    .ToList();
                mods.Add(normalized[^1]);
                return mods;
            }
        }

        return normalized;
    }

    /// <summary>
    /// Classifies an application target into <see cref="RiskActionClass.HardBlock"/>,
    /// <see cref="RiskActionClass.ConfirmOrPause"/>, or <see cref="RiskActionClass.Allow"/>,
    /// mirroring <c>Core/src/lib.rs</c>.
    /// </summary>
    public RiskActionClass ClassifyTarget(string appId, string? executablePath = null, bool isSecureDesktop = false)
    {
        if (isSecureDesktop || IsProtectedApp(appId, executablePath) || IsCredentialVaultApp(appId, executablePath))
        {
            return RiskActionClass.HardBlock;
        }

        if (IsHighRiskApp(appId, executablePath) || IsTerminalApp(appId, executablePath))
        {
            return RiskActionClass.ConfirmOrPause;
        }

        return RiskActionClass.Allow;
    }

    /// <summary>Classifies a specific action against a target window matching <c>Core/src/lib.rs</c> semantics.</summary>
    public RiskActionClass ClassifyAction(
        string appId,
        string? executablePath,
        ActionKind actionKind,
        bool isSecureDesktop = false)
    {
        if (isSecureDesktop)
        {
            return RiskActionClass.HardBlock;
        }

        if (actionKind is ActionKind.Inspect or ActionKind.Wait or ActionKind.Done or ActionKind.Ask
            or ActionKind.Annotate or ActionKind.ClearAnnotations or ActionKind.Move or ActionKind.Release)
        {
            return RiskActionClass.Allow;
        }

        if (IsSecureDesktopProcess(appId, executablePath))
        {
            return RiskActionClass.HardBlock;
        }

        if (IsCredentialVaultApp(appId, executablePath))
        {
            return actionKind == ActionKind.Activate
                ? RiskActionClass.ConfirmOrPause
                : RiskActionClass.HardBlock;
        }

        if (actionKind == ActionKind.Follow)
        {
            // Parity with Rust review_windows: settings/SecHealthUI escalate to ConfirmOrPause,
            // while terminals allow Follow (without weakening Text/Key/Shell in terminals).
            return IsHighRiskSettingsApp(appId, executablePath)
                ? RiskActionClass.ConfirmOrPause
                : RiskActionClass.Allow;
        }

        if (actionKind == ActionKind.Close && IsCriticalOsProcess(appId, executablePath))
        {
            return RiskActionClass.HardBlock;
        }

        if (IsHighRiskApp(appId, executablePath) || (IsTerminalApp(appId, executablePath) && actionKind is ActionKind.Text or ActionKind.Key or ActionKind.Shell))
        {
            return RiskActionClass.ConfirmOrPause;
        }

        return RiskActionClass.Allow;
    }

    /// <inheritdoc />
    public bool IsProtectedApp(string appId, string? executablePath = null) =>
        IsSecureDesktopProcess(appId, executablePath)
        || IsCriticalOsProcess(appId, executablePath)
        || IsCredentialVaultApp(appId, executablePath);

    /// <inheritdoc />
    public bool IsHighRiskApp(string appId, string? executablePath = null) =>
        IsHighRiskSettingsApp(appId, executablePath) || IsTerminalApp(appId, executablePath);

    private static bool IsHighRiskSettingsApp(string appId, string? executablePath = null)
    {
        string idName = NormalizeProcessStem(appId);
        string exeName = NormalizeProcessStem(executablePath);
        return HighRiskSettingsProcesses.Contains(idName)
            || HighRiskSettingsProcesses.Contains(exeName)
            || idName.StartsWith("windows.immersivecontrolpanel", StringComparison.OrdinalIgnoreCase)
            || idName.StartsWith("microsoft.windows.sechealthui", StringComparison.OrdinalIgnoreCase)
            || (appId ?? string.Empty).StartsWith("ms-settings:", StringComparison.OrdinalIgnoreCase);
    }

    /// <inheritdoc />
    public bool IsOpaqueCanvasApp(string appId, string? executablePath = null) =>
        OpaqueCanvasProcesses.Contains(NormalizeProcessStem(appId))
        || OpaqueCanvasProcesses.Contains(NormalizeProcessStem(executablePath));

    /// <inheritdoc />
    public bool IsTerminalApp(string appId, string? executablePath = null)
    {
        string idName = NormalizeProcessStem(appId);
        string exeName = NormalizeProcessStem(executablePath);
        return TerminalProcesses.Contains(idName)
            || TerminalProcesses.Contains(exeName)
            || idName.StartsWith("microsoft.windowsterminal_", StringComparison.OrdinalIgnoreCase)
            || idName.StartsWith("microsoft.powershell_", StringComparison.OrdinalIgnoreCase);
    }

    /// <inheritdoc />
    public bool IsBrowserApp(string appId, string? executablePath = null) =>
        BrowserProcesses.Contains(NormalizeProcessStem(appId))
        || BrowserProcesses.Contains(NormalizeProcessStem(executablePath));

    /// <inheritdoc />
    public bool IsCredentialVaultApp(string appId, string? executablePath = null)
    {
        string idName = NormalizeProcessStem(appId);
        string exeName = NormalizeProcessStem(executablePath);
        if (VaultProcesses.Contains(idName) || VaultProcesses.Contains(exeName))
        {
            return true;
        }

        string combined = $"{appId} {executablePath}";
        foreach (string token in VaultSubstrings)
        {
            if (combined.Contains(token, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }
        return false;
    }

    /// <inheritdoc />
    public bool ContainsSensitiveSubstring(string text)
    {
        if (string.IsNullOrEmpty(text))
        {
            return false;
        }

        foreach (string token in SensitiveSubstrings)
        {
            if (text.Contains(token, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }
        return false;
    }

    /// <inheritdoc />
    public string? GetOpaqueInputHint(string appId)
    {
        if (!IsOpaqueCanvasApp(appId))
        {
            return null;
        }

        return "当前窗口为自绘界面，Windows UIA 无法读取内部焦点状态；若尚未聚焦目标输入框，请先点击一次再输入文本。";
    }

    /// <inheritdoc />
    public string GetPlatformPromptHints() =>
        "当前运行平台为 Windows 11。快捷键使用 CTRL/ALT/SHIFT（禁止 WIN+L、CTRL+ALT+DELETE、CTRL+SHIFT+ESC 等系统保留键）；" +
        "关闭应用/窗口前需谨慎确认；遇到 UAC、锁屏、密码管理器（1Password/Bitwarden/KeePassXC）或管理员提升窗口时立即暂停并请用户接管。";

    private static bool IsCriticalOsProcess(string appId, string? executablePath) =>
        CriticalOsProcesses.Contains(NormalizeProcessStem(appId))
        || CriticalOsProcesses.Contains(NormalizeProcessStem(executablePath));

    private static bool IsSecureDesktopProcess(string appId, string? executablePath) =>
        SecureDesktopProcesses.Contains(NormalizeProcessStem(appId))
        || SecureDesktopProcesses.Contains(NormalizeProcessStem(executablePath));

    private static string NormalizeProcessStem(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return string.Empty;
        }

        string trimmed = raw.Trim().Trim('"');
        int slash = Math.Max(trimmed.LastIndexOf('\\'), trimmed.LastIndexOf('/'));
        string name = slash >= 0 ? trimmed[(slash + 1)..] : trimmed;
        if (name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)
            || name.EndsWith(".msc", StringComparison.OrdinalIgnoreCase)
            || name.EndsWith(".cpl", StringComparison.OrdinalIgnoreCase))
        {
            name = name[..^4];
        }
        return name.ToLowerInvariant();
    }

    private static bool IsModifier(string key) => key is "CTRL" or "ALT" or "SHIFT" or "WIN" or "CMD";

    private static int ModifierRank(string key) => key switch
    {
        "CTRL" => 0,
        "ALT" => 1,
        "SHIFT" => 2,
        "WIN" => 3,
        "CMD" => 4,
        _ => 5,
    };
}
