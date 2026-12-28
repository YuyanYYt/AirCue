using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AirCue.Core.Interfaces;
using AirCue.Platform.Windows.Capture;

namespace AirCue.Platform.Windows.Accessibility;

/// <summary>
/// Chromium, Edge, and Electron accessibility tree warm-up helper.
/// Sends <c>WM_GETOBJECT(OBJID_CLIENT)</c> with bounded timeouts to top-level and
/// <c>Chrome_RenderWidgetHostHWND</c> child windows, then retries hydration verification
/// via an MTA-thread UIA probe callback.
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public sealed partial class BrowserWarmup
{
    private const uint WmGetObject = 0x003D;
    private const int ObjIdClient = unchecked((int)0xFFFFFFFC); // -4
    private const uint SmtoAbortIfHung = 0x0002;
    private const uint SmtoBlock = 0x0001;

    private static readonly HashSet<string> ChromiumProcessNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "chrome",
        "msedge",
        "brave",
        "vivaldi",
        "opera",
        "arc",
        "electron",
        "code",
        "cursor",
        "slack",
        "discord",
        "teams",
        "ms-teams",
        "notion",
        "obsidian",
        "feishu",
        "lark",
        "dingtalk",
        "wemeetapp",
        "wechat",
        "qq",
    };

    private static readonly string[] ChromiumWindowClasses =
    [
        "Chrome_WidgetWin_1",
        "Chrome_WidgetWin_0",
        "Chrome_RenderWidgetHostHWND",
    ];

    private static readonly int[] RetryDelaysMs = [60, 120, 240, 400];

    private readonly ConcurrentDictionary<(int Pid, long Hwnd), long> _lastWarmupUptimeNs = new();
    private readonly INanoClock _clock;
    private readonly ILogSink _log;
    private readonly long _cooldownNs = 15L * 1_000_000_000L;

    /// <summary>Initializes a new browser accessibility warm-up coordinator.</summary>
    public BrowserWarmup(INanoClock? clock = null, ILogSink? log = null)
    {
        _clock = clock ?? SystemNanoClock.Shared;
        _log = log ?? NullLogSink.Instance;
    }

    /// <summary>Returns <c>true</c> when the process or window class belongs to a Chromium/Electron host.</summary>
    public static bool IsChromiumFamily(int processId, long windowHandle)
    {
        if (windowHandle != 0)
        {
            string className = WindowEnumerator.GetWindowClassName((nint)windowHandle);
            foreach (string hint in ChromiumWindowClasses)
            {
                if (className.Equals(hint, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
        }

        if (processId > 0)
        {
            string exePath = WindowEnumerator.QueryProcessImagePath(processId);
            if (exePath.Length > 0)
            {
                string procName = Path.GetFileNameWithoutExtension(exePath);
                if (ChromiumProcessNames.Contains(procName))
                {
                    return true;
                }
            }
        }

        return false;
    }

    /// <summary>
    /// Nudges Chromium/Electron to expose its UI Automation tree and optionally waits across
    /// bounded retries for <paramref name="hasHydratedTree"/> to confirm populated child nodes.
    /// </summary>
    public async Task<bool> WarmUpAsync(
        int processId,
        long windowHandle,
        Func<CancellationToken, Task<bool>>? hasHydratedTree = null,
        bool force = false,
        CancellationToken ct = default)
    {
        if (windowHandle == 0)
        {
            return false;
        }

        long nowNs = _clock.NowUptimeNs;
        var key = (processId, windowHandle);
        if (!force
            && _lastWarmupUptimeNs.TryGetValue(key, out long lastNs)
            && nowNs - lastNs < _cooldownNs)
        {
            return true;
        }

        if (!IsChromiumFamily(processId, windowHandle))
        {
            return false;
        }

        _lastWarmupUptimeNs[key] = nowNs;
        int pinged = SendWakeMessages((nint)windowHandle);
        _log.Write(
            LogLevel.Debug,
            nameof(BrowserWarmup),
            $"Sent WM_GETOBJECT(OBJID_CLIENT) to {pinged} HWND(s) for PID {processId} / HWND 0x{windowHandle:X}.");

        if (hasHydratedTree is null)
        {
            await _clock.DelayAsync(TimeSpan.FromMilliseconds(RetryDelaysMs[0]), ct).ConfigureAwait(false);
            return pinged > 0;
        }

        for (int attempt = 0; attempt < RetryDelaysMs.Length; attempt++)
        {
            ct.ThrowIfCancellationRequested();
            if (await hasHydratedTree(ct).ConfigureAwait(false))
            {
                return true;
            }

            if (attempt < RetryDelaysMs.Length - 1)
            {
                await _clock.DelayAsync(TimeSpan.FromMilliseconds(RetryDelaysMs[attempt]), ct).ConfigureAwait(false);
                _ = SendWakeMessages((nint)windowHandle);
            }
        }

        _log.Write(
            LogLevel.Warning,
            nameof(BrowserWarmup),
            $"Chromium accessibility tree did not hydrate after {RetryDelaysMs.Length} retries (PID {processId}, HWND 0x{windowHandle:X}).");
        return false;
    }

    private static unsafe int SendWakeMessages(nint topHwnd)
    {
        int sent = 0;
        if (PingWindow(topHwnd))
        {
            sent++;
        }

        var children = new List<nint>(4);
        var handle = GCHandle.Alloc(children);
        try
        {
            EnumChildWindows(topHwnd, &EnumChildCallback, GCHandle.ToIntPtr(handle));
        }
        finally
        {
            handle.Free();
        }

        foreach (nint child in children)
        {
            if (PingWindow(child))
            {
                sent++;
            }
        }

        return sent;
    }

    private static unsafe bool PingWindow(nint hwnd)
    {
        nuint result = 0;
        nint ok = SendMessageTimeoutW(
            hwnd,
            WmGetObject,
            0,
            new nint(ObjIdClient),
            SmtoAbortIfHung | SmtoBlock,
            250,
            &result);
        return ok != 0;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static int EnumChildCallback(nint hwnd, nint lParam)
    {
        var handle = GCHandle.FromIntPtr(lParam);
        if (handle.Target is not List<nint> list)
        {
            return 0;
        }

        string cls = WindowEnumerator.GetWindowClassName(hwnd);
        if (cls.Equals("Chrome_RenderWidgetHostHWND", StringComparison.OrdinalIgnoreCase))
        {
            list.Add(hwnd);
        }

        return list.Count < 8 ? 1 : 0;
    }

    [LibraryImport("user32.dll")]
    private static unsafe partial int EnumChildWindows(
        nint hWndParent,
        delegate* unmanaged[Stdcall]<nint, nint, int> lpEnumFunc,
        nint lParam);

    [LibraryImport("user32.dll", SetLastError = true)]
    private static unsafe partial nint SendMessageTimeoutW(
        nint hWnd,
        uint msg,
        nuint wParam,
        nint lParam,
        uint fuFlags,
        uint uTimeout,
        nuint* lpdwResult);
}
