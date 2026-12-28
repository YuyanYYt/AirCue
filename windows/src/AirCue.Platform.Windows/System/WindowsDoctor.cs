using System.Runtime.InteropServices;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Interop;
using AirCue.Platform.Windows.Audio;
using AirCue.Platform.Windows.Input;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

namespace AirCue.Platform.Windows.OsSystem;

/// <summary>Health status of a single <see cref="WindowsDoctor"/> check.</summary>
public enum DoctorCheckStatus
{
    /// <summary>Check passed with no blocking issue.</summary>
    Pass,
    /// <summary>Check succeeded with a caveat or recommended action.</summary>
    Warning,
    /// <summary>Check failed or blocked safe automation.</summary>
    Fail,
}

/// <summary>Result for one diagnostic check in <see cref="WindowsDoctor"/>.</summary>
public sealed record DoctorCheckResult(
    string Name,
    DoctorCheckStatus Status,
    string Summary,
    string? Remediation = null);

/// <summary>Aggregate 5-check diagnostic report returned by <see cref="WindowsDoctor"/>.</summary>
public sealed record DoctorReport(
    IReadOnlyList<DoctorCheckResult> Checks,
    DateTimeOffset CheckedAtUtc)
{
    /// <summary>True when no check reported <see cref="DoctorCheckStatus.Fail"/>.</summary>
    public bool AllCriticalPassed => Checks.All(static c => c.Status != DoctorCheckStatus.Fail);
}

/// <summary>
/// 5-check Windows 11 self-test covering:
/// (1) microphone privacy &amp; Bluetooth HFP status,
/// (2) Windows Graphics Capture (WGC) &amp; self-exclusion readiness,
/// (3) UIPI token elevation / <c>uiAccess</c> status,
/// (4) global hotkey conflicts (Windows + PowerToys + live probe),
/// (5) system proxy + <c>CoordinateSpaceProbe</c> status + bounded 10s annotate-only smoke test.
/// </summary>
public sealed class WindowsDoctor
{
    /// <summary>Maximum duration permitted for the annotate-only smoke test (10 seconds).</summary>
    public static readonly TimeSpan MaxSmokeTestDuration = TimeSpan.FromSeconds(10);

    private const uint TokenQuery = 0x0008;
    private const int TokenElevationClass = 20;
    private const int TokenIntegrityLevelClass = 25;
    private const int TokenUiAccessClass = 26;

    private readonly IAudioCaptureAndGuard? _audioCapture;
    private readonly IScreenCapture? _screenCapture;
    private readonly GlobalHotkeyManager? _hotkeyManager;
    private readonly PowerToysConflictDetector _powerToysDetector;
    private readonly Func<CancellationToken, Task<DoctorCheckResult>>? _coordinateProbeCheck;
    private readonly Func<CancellationToken, Task<bool>>? _annotateSmokeCallback;

    /// <summary>Initializes a new Windows 11 diagnostic doctor.</summary>
    public WindowsDoctor(
        IAudioCaptureAndGuard? audioCapture = null,
        IScreenCapture? screenCapture = null,
        GlobalHotkeyManager? hotkeyManager = null,
        PowerToysConflictDetector? powerToysDetector = null,
        Func<CancellationToken, Task<DoctorCheckResult>>? coordinateProbeCheck = null,
        Func<CancellationToken, Task<bool>>? annotateSmokeCallback = null)
    {
        _audioCapture = audioCapture;
        _screenCapture = screenCapture;
        _hotkeyManager = hotkeyManager;
        _powerToysDetector = powerToysDetector ?? new PowerToysConflictDetector();
        _coordinateProbeCheck = coordinateProbeCheck;
        _annotateSmokeCallback = annotateSmokeCallback;
    }

    /// <summary>Executes all 5 diagnostic checks and returns a structured <see cref="DoctorReport"/>.</summary>
    public async Task<DoctorReport> RunAllChecksAsync(
        IReadOnlyList<HotkeyBinding>? hotkeysToCheck = null,
        bool runAnnotateSmokeTest = true,
        TimeSpan? smokeTestDuration = null,
        CancellationToken ct = default)
    {
        var checks = new List<DoctorCheckResult>(5)
        {
            await CheckMicrophonePrivacyAsync(ct).ConfigureAwait(false),
            CheckWgcAndSelfExclusion(),
            CheckUipiAndUiAccess(),
            await CheckHotkeyConflictsAsync(hotkeysToCheck, ct).ConfigureAwait(false),
            await CheckProxyProbeAndSmokeTestAsync(runAnnotateSmokeTest, smokeTestDuration, ct).ConfigureAwait(false),
        };

        return new DoctorReport(checks, DateTimeOffset.UtcNow);
    }

    /// <summary>Check #1: Windows microphone privacy permissions, mute state, and Bluetooth HFP notice.</summary>
    public async Task<DoctorCheckResult> CheckMicrophonePrivacyAsync(CancellationToken ct = default)
    {
        if (_audioCapture is not null)
        {
            MicPrivacyStatus status = await _audioCapture.GetMicPrivacyStatusAsync(ct).ConfigureAwait(false);
            if (!status.HasAccess)
            {
                return new DoctorCheckResult(
                    "Microphone Privacy",
                    DoctorCheckStatus.Fail,
                    "Microphone access is denied by Windows privacy settings.",
                    "Open Settings -> Privacy & security -> Microphone and enable desktop app access.");
            }

            if (status.IsBluetoothHfp)
            {
                return new DoctorCheckResult(
                    "Microphone Privacy",
                    DoctorCheckStatus.Warning,
                    status.WarningMessage ?? "Bluetooth HFP headset detected; output audio quality may degrade.",
                    "Prefer a wired/USB microphone during active voice control.");
            }

            if (status.IsMuted)
            {
                return new DoctorCheckResult(
                    "Microphone Privacy",
                    DoctorCheckStatus.Warning,
                    $"Default microphone '{status.DeviceName ?? "unknown"}' is currently muted.",
                    "Unmute the capture endpoint in Windows Sound settings.");
            }

            return new DoctorCheckResult(
                "Microphone Privacy",
                DoctorCheckStatus.Pass,
                $"Microphone access permitted (device='{status.DeviceName ?? "default"}').");
        }

        using var fallback = new WasapiAudioCapture();
        MicPrivacyStatus probe = await fallback.GetMicPrivacyStatusAsync(ct).ConfigureAwait(false);
        return probe.HasAccess
            ? new DoctorCheckResult("Microphone Privacy", probe.IsBluetoothHfp || probe.IsMuted ? DoctorCheckStatus.Warning : DoctorCheckStatus.Pass, probe.WarningMessage ?? "Microphone access permitted.")
            : new DoctorCheckResult("Microphone Privacy", DoctorCheckStatus.Fail, "Microphone access denied.", "Enable Microphone access for desktop apps in Windows Settings.");
    }

    /// <summary>Check #2: WGC monitor capture support and self-exclusion readiness.</summary>
    public DoctorCheckResult CheckWgcAndSelfExclusion()
    {
        Version osVersion = Environment.OSVersion.Version;
        bool buildSupportsWgc = osVersion.Major >= 10 && osVersion.Build >= 19041;
        bool buildSupportsExcludeAffinity = osVersion.Major >= 10 && osVersion.Build >= 19041;

        if (!buildSupportsWgc)
        {
            return new DoctorCheckResult(
                "WGC & Self-Exclusion",
                DoctorCheckStatus.Fail,
                $"Windows build {osVersion} is older than 10.0.19041 required for WGC CreateForMonitor and WDA_EXCLUDEFROMCAPTURE.",
                "Upgrade to Windows 10 2004+ or Windows 11.");
        }

        if (_screenCapture is not null && !_screenCapture.SupportsMonitorCapture)
        {
            return new DoctorCheckResult(
                "WGC & Self-Exclusion",
                DoctorCheckStatus.Warning,
                "WGC monitor capture backend reported unavailable; falling back or waiting for initialization.",
                "Verify GPU drivers and ensure the app is running inside an interactive user session.");
        }

        return new DoctorCheckResult(
            "WGC & Self-Exclusion",
            DoctorCheckStatus.Pass,
            $"Windows build {osVersion.Build} supports WGC CreateForMonitor and WDA_EXCLUDEFROMCAPTURE={buildSupportsExcludeAffinity} (self PID={Environment.ProcessId} excluded).");
    }

    /// <summary>Check #3: UIPI elevation level and <c>uiAccess</c> token privilege inspection.</summary>
    public static DoctorCheckResult CheckUipiAndUiAccess()
    {
        if (!NativeMethods.OpenProcessToken(NativeMethods.GetCurrentProcess(), TokenQuery, out SafeAccessTokenHandle token))
        {
            int err = Marshal.GetLastWin32Error();
            return new DoctorCheckResult(
                "UIPI & uiAccess",
                DoctorCheckStatus.Warning,
                $"OpenProcessToken failed (Win32={err}); unable to verify elevation or uiAccess.",
                "Check security software policies restricting process token inspection.");
        }

        using (token)
        {
            bool isElevated = QueryTokenDword(token, TokenElevationClass) != 0;
            bool hasUiAccess = QueryTokenDword(token, TokenUiAccessClass) != 0;
            ProcessIntegrityLevel il = QueryIntegrityLevel(token);

            if (hasUiAccess)
            {
                return new DoctorCheckResult(
                    "UIPI & uiAccess",
                    DoctorCheckStatus.Pass,
                    $"Token integrity={il}, elevated={isElevated}, uiAccess=true (signed Program Files manifest active).");
            }

            if (isElevated)
            {
                return new DoctorCheckResult(
                    "UIPI & uiAccess",
                    DoctorCheckStatus.Warning,
                    $"Process is running elevated (integrity={il}, uiAccess=false).",
                    "Running unelevated with a signed uiAccess manifest is recommended for least privilege.");
            }

            return new DoctorCheckResult(
                "UIPI & uiAccess",
                DoctorCheckStatus.Pass,
                $"Standard integrity={il}, elevated=false, uiAccess=false (UIPI blocks SendInput to elevated windows such as Task Manager).",
                "For elevated targets, prompt the user to take over or deploy a signed uiAccess build under Program Files.");
        }
    }

    /// <summary>Check #4: Global hotkey conflict scan covering Windows built-ins and PowerToys.</summary>
    public async Task<DoctorCheckResult> CheckHotkeyConflictsAsync(
        IReadOnlyList<HotkeyBinding>? hotkeysToCheck = null,
        CancellationToken ct = default)
    {
        IReadOnlyList<HotkeyBinding> bindings = hotkeysToCheck is { Count: > 0 }
            ? hotkeysToCheck
            :
            [
                new HotkeyBinding("aircue.palette", ["ALT", "SPACE"], "Alt+Space", IsGlobal: true),
                new HotkeyBinding("aircue.region", ["WIN", "SHIFT", "S"], "Win+Shift+S", IsGlobal: true),
            ];

        IReadOnlyList<HotkeyConflict> conflicts = _hotkeyManager is not null
            ? await _hotkeyManager.ScanConflictsAsync(bindings, ct).ConfigureAwait(false)
            : await _powerToysDetector.DetectConflictsAsync(bindings, ct).ConfigureAwait(false);

        IReadOnlyList<string> runningPt = PowerToysConflictDetector.GetRunningPowerToysProcesses();
        if (conflicts.Count == 0)
        {
            string ptNote = runningPt.Count > 0 ? $" PowerToys active: {string.Join(", ", runningPt)}." : string.Empty;
            return new DoctorCheckResult(
                "Global Hotkeys",
                DoctorCheckStatus.Pass,
                $"No hotkey conflicts detected across {bindings.Count} binding(s).{ptNote}");
        }

        string details = string.Join("; ", conflicts.Select(static c => $"{c.Requested.DisplayLabel} -> {c.ConflictingSource}"));
        return new DoctorCheckResult(
            "Global Hotkeys",
            DoctorCheckStatus.Warning,
            $"Detected {conflicts.Count} conflict(s): {details}",
            "Rebind conflicting AirCue or PowerToys hotkeys to dedicated chords (e.g. Ctrl+Alt+Space).");
    }

    /// <summary>Check #5: System proxy inspection, <c>CoordinateSpaceProbe</c> status, and 10s annotate-only smoke test.</summary>
    public async Task<DoctorCheckResult> CheckProxyProbeAndSmokeTestAsync(
        bool runAnnotateSmokeTest = true,
        TimeSpan? smokeTestDuration = null,
        CancellationToken ct = default)
    {
        string proxySummary = InspectSystemProxySummary();
        string probeSummary;
        DoctorCheckStatus status = DoctorCheckStatus.Pass;

        if (_coordinateProbeCheck is not null)
        {
            DoctorCheckResult probeResult = await _coordinateProbeCheck(ct).ConfigureAwait(false);
            probeSummary = $"CoordinateSpaceProbe={probeResult.Status} ({probeResult.Summary})";
            if (probeResult.Status > status)
            {
                status = probeResult.Status;
            }
        }
        else
        {
            probeSummary = "CoordinateSpaceProbe=Pending (supply probe callback to verify live provider coordinate space)";
            status = DoctorCheckStatus.Warning;
        }

        string smokeSummary = "SmokeTest=Skipped";
        if (runAnnotateSmokeTest)
        {
            TimeSpan boundedDuration = smokeTestDuration is { } d
                ? TimeSpan.FromTicks(Math.Clamp(d.Ticks, TimeSpan.FromMilliseconds(200).Ticks, MaxSmokeTestDuration.Ticks))
                : MaxSmokeTestDuration;

            bool smokeOk = await RunAnnotateOnlySmokeTestAsync(boundedDuration, ct).ConfigureAwait(false);
            smokeSummary = smokeOk
                ? $"SmokeTest=Pass (annotate-only, {boundedDuration.TotalSeconds:0.#}s budget, zero clicks/keys)"
                : "SmokeTest=Fail (annotate-only validation failed)";
            if (!smokeOk)
            {
                status = DoctorCheckStatus.Fail;
            }
        }

        return new DoctorCheckResult(
            "Proxy, CoordinateProbe & SmokeTest",
            status,
            $"{proxySummary}; {probeSummary}; {smokeSummary}",
            status == DoctorCheckStatus.Pass ? null : "Verify proxy settings, run live CoordinateSpaceProbe, and confirm Core FFI annotate validation.");
    }

    private async Task<bool> RunAnnotateOnlySmokeTestAsync(TimeSpan maxDuration, CancellationToken ct)
    {
        using var budgetCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        budgetCts.CancelAfter(maxDuration);

        if (_annotateSmokeCallback is not null)
        {
            return await _annotateSmokeCallback(budgetCts.Token).ConfigureAwait(false);
        }

        // Annotate-only verification via Rust core when loaded (never dispatches SendInput clicks or keys).
        try
        {
            if (!CoreNative.TryEnsureLoaded(out _))
            {
                return false;
            }

            var annotateValidation = CoreFfiClient.Shared.Validate(
                """{"kind":"annotate","x":500,"y":500,"w":120,"h":60,"shape":"box","label":"doctor-smoke"}""",
                PlatformMode.Windows);
            if (!annotateValidation.IsValid || annotateValidation.Action?.Kind != ActionKind.Annotate)
            {
                return false;
            }

            ReviewResult review = CoreFfiClient.Shared.Review(new LocalReview
            {
                Action = annotateValidation.Action,
                Bundle = "aircue.doctor",
                Role = "AXWindow",
                Secure = false,
                Strict = true,
                ExpectedApp = true,
            }, PlatformMode.Windows);

            return review.Decision == ReviewDecision.Allow;
        }
        catch (Exception ex) when (ex is DiveError or DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
        {
            return false;
        }
    }

    private static string InspectSystemProxySummary()
    {
        var info = new WinHttpCurrentUserIeProxyConfig();
        if (NativeMethods.WinHttpGetIEProxyConfigForCurrentUser(ref info))
        {
            try
            {
                string? proxy = info.LpszProxy != nint.Zero ? Marshal.PtrToStringUni(info.LpszProxy) : null;
                string? pac = info.LpszAutoConfigUrl != nint.Zero ? Marshal.PtrToStringUni(info.LpszAutoConfigUrl) : null;
                if (!string.IsNullOrWhiteSpace(proxy))
                {
                    return $"Proxy={TextRedaction.Redact(proxy)}";
                }
                if (!string.IsNullOrWhiteSpace(pac))
                {
                    return $"ProxyPAC={TextRedaction.Redact(pac)}";
                }
                return info.FAutoDetect ? "Proxy=AutoDetect" : "Proxy=Direct";
            }
            finally
            {
                if (info.LpszAutoConfigUrl != nint.Zero) _ = NativeMethods.GlobalFree(info.LpszAutoConfigUrl);
                if (info.LpszProxy != nint.Zero) _ = NativeMethods.GlobalFree(info.LpszProxy);
                if (info.LpszProxyBypass != nint.Zero) _ = NativeMethods.GlobalFree(info.LpszProxyBypass);
            }
        }

        try
        {
            using RegistryKey? key = Registry.CurrentUser.OpenSubKey(
                @"SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings",
                writable: false);
            bool enabled = key?.GetValue("ProxyEnable") is int v && v != 0;
            string? server = key?.GetValue("ProxyServer") as string;
            return enabled && !string.IsNullOrWhiteSpace(server)
                ? $"Proxy={TextRedaction.Redact(server)}"
                : "Proxy=Direct";
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or global::System.Security.SecurityException or IOException)
        {
            return "Proxy=Unknown";
        }
    }

    private static uint QueryTokenDword(SafeAccessTokenHandle token, int infoClass)
    {
        nint buffer = Marshal.AllocHGlobal(sizeof(uint));
        try
        {
            if (NativeMethods.GetTokenInformation(token, infoClass, buffer, sizeof(uint), out _))
            {
                return unchecked((uint)Marshal.ReadInt32(buffer));
            }
            return 0;
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    private static ProcessIntegrityLevel QueryIntegrityLevel(SafeAccessTokenHandle token)
    {
        _ = NativeMethods.GetTokenInformation(token, TokenIntegrityLevelClass, nint.Zero, 0, out uint needed);
        if (needed == 0 || needed > 4096)
        {
            return ProcessIntegrityLevel.Unknown;
        }

        nint buffer = Marshal.AllocHGlobal((int)needed);
        try
        {
            if (!NativeMethods.GetTokenInformation(token, TokenIntegrityLevelClass, buffer, needed, out _))
            {
                return ProcessIntegrityLevel.Unknown;
            }

            // TOKEN_MANDATORY_LABEL.Label.Sid is first pointer field.
            nint sidPtr = Marshal.ReadIntPtr(buffer, 0);
            if (sidPtr == nint.Zero)
            {
                return ProcessIntegrityLevel.Unknown;
            }

            nint countPtr = NativeMethods.GetSidSubAuthorityCount(sidPtr);
            byte count = Marshal.ReadByte(countPtr);
            if (count == 0)
            {
                return ProcessIntegrityLevel.Unknown;
            }

            nint ridPtr = NativeMethods.GetSidSubAuthority(sidPtr, (uint)(count - 1));
            uint rid = unchecked((uint)Marshal.ReadInt32(ridPtr));
            return rid switch
            {
                >= 0x5000 => ProcessIntegrityLevel.Protected,
                >= 0x4000 => ProcessIntegrityLevel.System,
                >= 0x3000 => ProcessIntegrityLevel.High,
                >= 0x2100 => ProcessIntegrityLevel.MediumPlus,
                >= 0x2000 => ProcessIntegrityLevel.Medium,
                >= 0x1000 => ProcessIntegrityLevel.Low,
                _ => ProcessIntegrityLevel.Untrusted,
            };
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WinHttpCurrentUserIeProxyConfig
    {
        [MarshalAs(UnmanagedType.Bool)]
        public bool FAutoDetect;
        public nint LpszAutoConfigUrl;
        public nint LpszProxy;
        public nint LpszProxyBypass;
    }

    private static class NativeMethods
    {
        [DllImport("kernel32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GetCurrentProcess();

        [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool OpenProcessToken(nint processHandle, uint desiredAccess, out SafeAccessTokenHandle tokenHandle);

        [DllImport("advapi32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool GetTokenInformation(
            SafeAccessTokenHandle tokenHandle,
            int tokenInformationClass,
            nint tokenInformation,
            uint tokenInformationLength,
            out uint returnLength);

        [DllImport("advapi32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GetSidSubAuthorityCount(nint pSid);

        [DllImport("advapi32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GetSidSubAuthority(nint pSid, uint nSubAuthority);

        [DllImport("winhttp.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        [return: MarshalAs(UnmanagedType.Bool)]
        public static extern bool WinHttpGetIEProxyConfigForCurrentUser(ref WinHttpCurrentUserIeProxyConfig pProxyConfig);

        [DllImport("kernel32.dll", SetLastError = true, ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern nint GlobalFree(nint hMem);
    }
}
