using AirCue.Core.Domain;

namespace AirCue.Core.Interfaces;

/// <summary>
/// OS abstraction #10: platform identity (<c>os="windows"</c>), hotkey translation executed
/// STRICTLY BEFORE <c>cpt_validate_platform</c> + <c>cpt_review_platform</c>
/// (<c>CMD -&gt; CTRL</c>, <c>CMD+Q -&gt; ALT+F4</c>, <c>CMD+[/] -&gt; ALT+Left/Right</c>,
/// <c>CMD+BACKSPACE -&gt; DELETE | SHIFT+DELETE</c>), protected/high-risk/opaque exe &amp; AUMID lists,
/// sensitive substrings, and planner prompt hints.
/// </summary>
public interface IPlatformPolicy
{
    /// <summary>Target platform identifier passed to Rust <c>*_platform</c> FFI calls.</summary>
    PlatformMode Platform { get; }

    /// <summary>Canonical lowercase OS identifier (e.g. <c>"windows"</c>).</summary>
    string OsName { get; }

    /// <summary>
    /// Translates canonical macOS-origin shortcuts into platform-native keys.
    /// Must run strictly BEFORE <c>cpt_validate_platform</c> and <c>cpt_review_platform</c>.
    /// </summary>
    IReadOnlyList<string> TranslateHotkeys(
        IReadOnlyList<string> canonicalKeys,
        string? targetAppId = null,
        bool isDestructiveDeleteContext = false);

    /// <summary>True for OS-protected/security-critical executables or AUMIDs (e.g. UAC, LogonUI, LockApp).</summary>
    bool IsProtectedApp(string appId, string? executablePath = null);

    /// <summary>True for high-risk apps requiring extra confirmation (terminals, registry/disk tools, admin consoles).</summary>
    bool IsHighRiskApp(string appId, string? executablePath = null);

    /// <summary>True for self-drawn/opaque canvas apps with sparse accessibility trees.</summary>
    bool IsOpaqueCanvasApp(string appId, string? executablePath = null);

    /// <summary>True for terminal emulators or shells.</summary>
    bool IsTerminalApp(string appId, string? executablePath = null);

    /// <summary>True for web browsers.</summary>
    bool IsBrowserApp(string appId, string? executablePath = null);

    /// <summary>True for password managers and credential vaults.</summary>
    bool IsCredentialVaultApp(string appId, string? executablePath = null);

    /// <summary>True when text contains platform-specific sensitive tokens or secret indicators.</summary>
    bool ContainsSensitiveSubstring(string text);

    /// <summary>Optional app-specific guidance hint shown for clean opaque canvases.</summary>
    string? GetOpaqueInputHint(string appId);

    /// <summary>Returns concise OS-specific instructions appended to planner system prompts.</summary>
    string GetPlatformPromptHints();
}
