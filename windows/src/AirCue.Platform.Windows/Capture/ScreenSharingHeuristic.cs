using System.Diagnostics;
using System.Runtime.Versioning;

namespace AirCue.Platform.Windows.Capture;

/// <summary>Result of a meeting / screen-sharing privacy heuristic check.</summary>
public sealed record ScreenSharingStatus(
    bool IsActive,
    IReadOnlyList<string> MatchedProcesses,
    bool HasSharingIndicatorWindow,
    string Reason);

/// <summary>
/// Detects running meeting and broadcasting apps (<c>Zoom</c>, <c>Teams</c>, <c>ms-teams</c>,
/// <c>WeMeetApp</c>, <c>wemeet</c>, <c>DingTalk</c>, <c>Feishu</c>, <c>Lark</c>, <c>obs64</c>)
/// plus floating sharing-toolbar window clues for privacy warnings before upload.
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public sealed class ScreenSharingHeuristic
{
    private static readonly HashSet<string> MeetingProcessNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "Zoom",
        "CptHost",
        "Teams",
        "ms-teams",
        "WeMeetApp",
        "wemeet",
        "DingTalk",
        "Feishu",
        "Lark",
        "obs64",
    };

    private static readonly string[] SharingWindowTitleKeywords =
    [
        "you are screen sharing",
        "screen sharing",
        "stop sharing",
        "正在共享屏幕",
        "共享屏幕中",
        "停止共享",
        "屏幕共享",
        "共享控制条",
        "meeting compact",
        "recording",
    ];

    private static readonly string[] SharingWindowClassHints =
    [
        "ZPFloatToolbarClass",
        "ZPContentViewWndClass",
        "ZPSharingToolbar",
    ];

    private readonly object _cacheLock = new();
    private readonly TimeSpan _cacheTtl;
    private long _lastCheckTicks;
    private ScreenSharingStatus _cachedStatus = new(false, [], false, "Not yet scanned.");

    /// <summary>Initializes the heuristic with an optional result cache TTL (default 1.5s).</summary>
    public ScreenSharingHeuristic(TimeSpan? cacheTtl = null)
    {
        _cacheTtl = cacheTtl ?? TimeSpan.FromMilliseconds(1500);
    }

    /// <summary>Returns <c>true</c> if a meeting/broadcast app or active screen-share toolbar is detected.</summary>
    public bool IsScreenSharingActive() => Evaluate().IsActive;

    /// <summary>Runs (or returns cached) meeting/screen-sharing detection across processes and top-level windows.</summary>
    public ScreenSharingStatus Evaluate(bool forceRefresh = false)
    {
        lock (_cacheLock)
        {
            long nowTicks = Stopwatch.GetTimestamp();
            if (!forceRefresh
                && _lastCheckTicks != 0
                && Stopwatch.GetElapsedTime(_lastCheckTicks, nowTicks) < _cacheTtl)
            {
                return _cachedStatus;
            }

            var status = ScanNow();
            _lastCheckTicks = nowTicks;
            _cachedStatus = status;
            return status;
        }
    }

    private static ScreenSharingStatus ScanNow()
    {
        var matched = new SortedSet<string>(StringComparer.OrdinalIgnoreCase);
        var meetingPids = new HashSet<int>();

        foreach (var proc in Process.GetProcesses())
        {
            try
            {
                string name = proc.ProcessName;
                if (MeetingProcessNames.Contains(name))
                {
                    matched.Add(name);
                    meetingPids.Add(proc.Id);
                }
            }
            catch (InvalidOperationException)
            {
                // Process exited during enumeration.
            }
            catch (System.ComponentModel.Win32Exception)
            {
                // Access denied to protected process metadata.
            }
            finally
            {
                proc.Dispose();
            }
        }

        bool hasSharingWindow = false;
        if (meetingPids.Count > 0)
        {
            var windows = WindowEnumerator.EnumerateTopLevelWindows(includeSelf: false, includeCloaked: false);
            foreach (var win in windows)
            {
                if (!meetingPids.Contains(win.ProcessId))
                {
                    continue;
                }

                if (MatchesSharingTitle(win.Title) || MatchesSharingClass((nint)win.WindowHandle))
                {
                    hasSharingWindow = true;
                    break;
                }
            }
        }

        if (matched.Count == 0)
        {
            return new ScreenSharingStatus(false, [], false, "No meeting or capture apps detected.");
        }

        var list = matched.ToArray();
        string reason = hasSharingWindow
            ? $"Active sharing indicator detected for: {string.Join(", ", list)}."
            : $"Meeting/broadcast process running: {string.Join(", ", list)}.";

        // Treat both explicit sharing toolbars and running meeting/broadcast apps as privacy-relevant.
        return new ScreenSharingStatus(true, list, hasSharingWindow, reason);
    }

    private static bool MatchesSharingTitle(string title)
    {
        if (string.IsNullOrWhiteSpace(title))
        {
            return false;
        }

        foreach (string keyword in SharingWindowTitleKeywords)
        {
            if (title.Contains(keyword, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        return false;
    }

    private static bool MatchesSharingClass(nint hwnd)
    {
        string cls = WindowEnumerator.GetWindowClassName(hwnd);
        if (cls.Length == 0)
        {
            return false;
        }

        foreach (string hint in SharingWindowClassHints)
        {
            if (cls.Contains(hint, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        return false;
    }
}
