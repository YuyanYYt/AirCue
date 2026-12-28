using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Threading.Channels;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Platform.Windows.Capture;

namespace AirCue.Platform.Windows.Accessibility;

/// <summary>
/// Detailed UIA text/value read result distinguishing genuinely empty controls from
/// non-atomic or unreadable address-bar reads that require OCR fallback.
/// </summary>
public sealed record UiaValueReadResult(
    string? Value,
    bool NeedsOcrFallback,
    string Reason);

/// <summary>
/// Dedicated-MTA COM <c>IUIAutomation</c> + <c>IUIAutomationCacheRequest</c> accessibility service
/// implementing <see cref="IAccessibilityTree"/> with bounded request queuing, timeout worker recovery,
/// strict <c>IsPassword</c> redaction, Chromium/Electron warm-up retries, <see cref="ControlRole"/>
/// normalization, and address-bar non-atomic OCR fallback signaling.
/// No live COM/UIA pointer ever crosses method boundaries.
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public sealed partial class UiaAccessibilityService : IAccessibilityTree, IDisposable
{
    private const uint CoInitMultithreaded = 0x0;
    private const uint ClsCtxInprocServer = 0x1;

    private const int QueueCapacity = 32;
    private const int MaxNodesPerSnapshot = 256;
    private const int MaxTreeDepth = 14;
    private const int MaxDisabledAncestorHops = 3;
    private const int MaxRetiredWorkers = 4;
    private const uint ConnectionTimeoutMs = 1500;
    private const uint TransactionTimeoutMs = 2000;
    private const uint GaRoot = 2;
    private static readonly TimeSpan DisabledProbeTimeout = TimeSpan.FromMilliseconds(35);

    // UIA Property IDs (UIAutomationClient.h)
    private const int UiaRuntimeIdPropertyId = 30000;
    private const int UiaBoundingRectanglePropertyId = 30001;
    private const int UiaProcessIdPropertyId = 30002;
    private const int UiaControlTypePropertyId = 30003;
    private const int UiaNamePropertyId = 30005;
    private const int UiaHasKeyboardFocusPropertyId = 30008;
    private const int UiaIsKeyboardFocusablePropertyId = 30009;
    private const int UiaIsEnabledPropertyId = 30010;
    private const int UiaAutomationIdPropertyId = 30011;
    private const int UiaClassNamePropertyId = 30012;
    private const int UiaIsPasswordPropertyId = 30019;
    private const int UiaNativeWindowHandlePropertyId = 30020;
    private const int UiaIsOffscreenPropertyId = 30022;
    private const int UiaIsInvokePatternAvailablePropertyId = 30031;
    private const int UiaIsScrollPatternAvailablePropertyId = 30037;
    private const int UiaIsTextPatternAvailablePropertyId = 30040;
    private const int UiaIsValuePatternAvailablePropertyId = 30043;

    // UIA Pattern IDs
    private const int UiaInvokePatternId = 10000;
    private const int UiaValuePatternId = 10002;
    private const int UiaTextPatternId = 10014;

    // UIA enums
    private const int TreeScopeElement = 1;
    private const int AutomationElementModeFull = 1;

    // VARIANT types
    private const ushort VtEmpty = 0;
    private const ushort VtI4 = 3;
    private const ushort VtR8 = 5;
    private const ushort VtBstr = 8;
    private const ushort VtBool = 11;
    private const ushort VtArray = 0x2000;

    private static readonly Guid ClsidCUIAutomation8 = new("e22ad333-b25f-460c-83d0-0581107395c9");
    private static readonly Guid ClsidCUIAutomation = new("ff48dba4-60ef-4201-aa87-54103eef594e");
    private static readonly Guid IidIUIAutomation = new("30cbe57d-d9d0-452a-ab13-7ac5ac4825ee");
    private static readonly Guid IidIUIAutomation2 = new("34723aff-0c9d-49d0-9896-7ab52df8cd8a");
    private static readonly Guid IidIUIAutomationInvokePattern = new("fb377fbe-8ea6-46d5-9c73-6499642d3059");
    private static readonly Guid IidIUIAutomationValuePattern = new("a94cd8b1-0844-4cd6-9d2d-640537ab39e9");
    private static readonly Guid IidIUIAutomationTextPattern = new("32eba289-3583-42c9-9c59-3b6d9a1e9b6a");

    private static readonly int[] CachedPropertyIds =
    [
        UiaRuntimeIdPropertyId,
        UiaBoundingRectanglePropertyId,
        UiaProcessIdPropertyId,
        UiaControlTypePropertyId,
        UiaNamePropertyId,
        UiaHasKeyboardFocusPropertyId,
        UiaIsKeyboardFocusablePropertyId,
        UiaIsEnabledPropertyId,
        UiaAutomationIdPropertyId,
        UiaClassNamePropertyId,
        UiaIsPasswordPropertyId,
        UiaNativeWindowHandlePropertyId,
        UiaIsOffscreenPropertyId,
        UiaIsInvokePatternAvailablePropertyId,
        UiaIsScrollPatternAvailablePropertyId,
        UiaIsTextPatternAvailablePropertyId,
        UiaIsValuePatternAvailablePropertyId,
    ];

    private static readonly string[] AddressBarTokens =
    [
        "address and search bar",
        "address bar",
        "addressbar",
        "view_1012",
        "omnibox",
        "urlbar",
        "urlbar-input",
        "location bar",
        "地址栏",
        "搜索或输入网址",
    ];

    private readonly object _workerLock = new();
    private readonly BrowserWarmup _browserWarmup;
    private readonly ILogSink _log;
    private readonly TimeSpan _requestTimeout;
    private readonly TimeSpan _recoveryCooldown = TimeSpan.FromSeconds(5);

    private MtaWorker? _worker;
    private int _activeRetiredWorkers;
    private bool _workerCapLogged;
    private long _lastRecoveryTicks;
    private bool _disposed;

    /// <summary>Initializes a new dedicated-MTA UI Automation accessibility service.</summary>
    public UiaAccessibilityService(
        BrowserWarmup? browserWarmup = null,
        ILogSink? log = null,
        TimeSpan? requestTimeout = null)
    {
        _browserWarmup = browserWarmup ?? new BrowserWarmup(log: log);
        _log = log ?? NullLogSink.Instance;
        _requestTimeout = requestTimeout ?? TimeSpan.FromMilliseconds(2500);
        _worker = StartWorker();
    }

    /// <inheritdoc />
    public async Task<AccessibilityContext> InspectWindowAsync(
        WindowSnapshot window,
        bool warmUpChromium = false,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(window);
        ObjectDisposedException.ThrowIf(_disposed, this);

        if (window.IsSecureDesktop || window.IsSelfProcess)
        {
            return AccessibilityContext.Empty(secure: window.IsSecureDesktop);
        }

        if (warmUpChromium && BrowserWarmup.IsChromiumFamily(window.ProcessId, window.WindowHandle))
        {
            await _browserWarmup.WarmUpAsync(
                window.ProcessId,
                window.WindowHandle,
                hasHydratedTree: async token =>
                {
                    var probe = await DispatchAsync(
                        session => session.HasHydratedContent((nint)window.WindowHandle),
                        fallbackValue: false,
                        token).ConfigureAwait(false);
                    return probe;
                },
                force: false,
                ct).ConfigureAwait(false);
        }

        return await DispatchAsync(
            session => session.InspectWindow(window),
            fallbackValue: AccessibilityContext.Empty(secure: false),
            ct).ConfigureAwait(false);
    }

    /// <inheritdoc />
    public Task<AccessibilityItem?> HitTestAsync(
        WindowSnapshot window,
        ScreenPoint pointGlobal,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(window);
        ObjectDisposedException.ThrowIf(_disposed, this);

        if (window.IsSecureDesktop || window.IsSelfProcess || !pointGlobal.IsFinite)
        {
            return Task.FromResult<AccessibilityItem?>(null);
        }

        return DispatchAsync(
            session => session.HitTest(window, pointGlobal),
            fallbackValue: null,
            ct);
    }

    /// <inheritdoc />
    public async Task<bool> IsDisabledControlAsync(
        WindowSnapshot window,
        ScreenPoint pointGlobal,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(window);
        ObjectDisposedException.ThrowIf(_disposed, this);

        if (window.IsSecureDesktop || window.IsSelfProcess || !pointGlobal.IsFinite || ct.IsCancellationRequested)
        {
            return false;
        }

        // Enforce the 35ms probe deadline strictly via linked caller CT so _requestTimeout is
        // never lowered and transient slow probes never trigger RecoverWedgedWorker churn.
        using var deadlineCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadlineCts.CancelAfter(DisabledProbeTimeout);
        try
        {
            return await DispatchAsync(
                session => session.IsDisabledControl(window, pointGlobal),
                fallbackValue: false,
                deadlineCts.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            return false;
        }
    }

    /// <inheritdoc />
    public Task<bool> TryInvokeAsync(
        WindowSnapshot window,
        AccessibilityItem item,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(window);
        ArgumentNullException.ThrowIfNull(item);
        ObjectDisposedException.ThrowIf(_disposed, this);

        if (window.IsSecureDesktop || window.IsSelfProcess || item.IsProtectedInput)
        {
            return Task.FromResult(false);
        }

        return DispatchAsync(
            session => session.TryInvoke(window, item),
            fallbackValue: false,
            ct);
    }

    /// <inheritdoc />
    public async Task<string?> TryReadValueAsync(
        WindowSnapshot window,
        AccessibilityItem item,
        CancellationToken ct = default)
    {
        var result = await TryReadValueWithSignalAsync(window, item, ct).ConfigureAwait(false);
        return result.NeedsOcrFallback ? null : result.Value;
    }

    /// <summary>
    /// Reads a control's text/value and returns an explicit <see cref="UiaValueReadResult.NeedsOcrFallback"/>
    /// signal when a browser address bar exhibits non-atomic or unreadable UIA reads.
    /// </summary>
    public Task<UiaValueReadResult> TryReadValueWithSignalAsync(
        WindowSnapshot window,
        AccessibilityItem item,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(window);
        ArgumentNullException.ThrowIfNull(item);
        ObjectDisposedException.ThrowIf(_disposed, this);

        if (window.IsSecureDesktop || window.IsSelfProcess || item.IsProtectedInput)
        {
            return Task.FromResult(new UiaValueReadResult(null, NeedsOcrFallback: false, "protected_or_self"));
        }

        return DispatchAsync(
            session => session.TryReadValue(window, item),
            fallbackValue: new UiaValueReadResult(null, NeedsOcrFallback: IsAddressBarLike(item), "uia_timeout_or_error"),
            ct);
    }

    /// <inheritdoc />
    public Task WarmUpChromiumAsync(int processId, long windowHandle, CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        return _browserWarmup.WarmUpAsync(
            processId,
            windowHandle,
            hasHydratedTree: token => DispatchAsync(
                session => session.HasHydratedContent((nint)windowHandle),
                fallbackValue: false,
                token),
            force: true,
            ct);
    }

    private async Task<T> DispatchAsync<T>(Func<UiaComSession, T> action, T fallbackValue, CancellationToken ct)
    {
        MtaWorker? worker = EnsureActiveWorker();
        if (worker is null)
        {
            return fallbackValue;
        }
        var tcs = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var deadlineUtc = DateTimeOffset.UtcNow + _requestTimeout;
        var work = new WorkItem(session => action(session), tcs, deadlineUtc, ct);

        if (!worker.TryEnqueue(work))
        {
            _log.Write(LogLevel.Warning, nameof(UiaAccessibilityService), "UIA MTA request queue full; dropping request.");
            return fallbackValue;
        }

        using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeoutCts.CancelAfter(_requestTimeout);
        using var reg = timeoutCts.Token.Register(static s => ((TaskCompletionSource<object?>)s!).TrySetCanceled(), tcs);

        try
        {
            object? raw = await tcs.Task.ConfigureAwait(false);
            return raw is T typed ? typed : fallbackValue;
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            _log.Write(
                LogLevel.Warning,
                nameof(UiaAccessibilityService),
                $"UIA request exceeded {_requestTimeout.TotalMilliseconds:0}ms; scheduling MTA worker recovery.");
            RecoverWedgedWorker(worker);
            return fallbackValue;
        }
    }

    private MtaWorker? EnsureActiveWorker()
    {
        lock (_workerLock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (_worker is null || _worker.IsRetired)
            {
                if (Volatile.Read(ref _activeRetiredWorkers) >= MaxRetiredWorkers)
                {
                    if (!_workerCapLogged)
                    {
                        _workerCapLogged = true;
                        _log.Write(
                            LogLevel.Warning,
                            nameof(UiaAccessibilityService),
                            $"UIA retired MTA worker cap ({MaxRetiredWorkers}) reached; failing closed until a wedged worker exits.");
                    }
                    return null;
                }

                _workerCapLogged = false;
                _worker = StartWorker();
            }
            return _worker;
        }
    }

    private void RecoverWedgedWorker(MtaWorker wedged)
    {
        lock (_workerLock)
        {
            if (_disposed || !ReferenceEquals(_worker, wedged))
            {
                return;
            }

            long nowTicks = System.Diagnostics.Stopwatch.GetTimestamp();
            if (_lastRecoveryTicks != 0 && System.Diagnostics.Stopwatch.GetElapsedTime(_lastRecoveryTicks, nowTicks) < _recoveryCooldown)
            {
                return;
            }

            _lastRecoveryTicks = nowTicks;
            if (wedged.TryMarkRetiredForRecovery())
            {
                Interlocked.Increment(ref _activeRetiredWorkers);
            }
            wedged.Retire();

            if (Volatile.Read(ref _activeRetiredWorkers) >= MaxRetiredWorkers)
            {
                _worker = null;
                _workerCapLogged = true;
                _log.Write(
                    LogLevel.Warning,
                    nameof(UiaAccessibilityService),
                    $"UIA retired MTA worker cap ({MaxRetiredWorkers}) reached after timeout; deferring new worker spawn.");
                return;
            }

            _workerCapLogged = false;
            _worker = StartWorker();
        }
    }

    private MtaWorker StartWorker() => new(_log, OnRetiredWorkerExited);

    private void OnRetiredWorkerExited()
    {
        int remaining = Interlocked.Decrement(ref _activeRetiredWorkers);
        if (remaining < 0)
        {
            Interlocked.Exchange(ref _activeRetiredWorkers, 0);
        }
        lock (_workerLock)
        {
            if (Volatile.Read(ref _activeRetiredWorkers) < MaxRetiredWorkers)
            {
                _workerCapLogged = false;
            }
        }
    }

    internal static bool IsAddressBarLike(AccessibilityItem item)
    {
        if (item.IsProtectedInput || item.Role is not (ControlRole.TextField or ControlRole.SearchField or ControlRole.ComboBox))
        {
            return false;
        }

        return ContainsAddressToken(item.AutomationId)
               || ContainsAddressToken(item.Label)
               || ContainsAddressToken(item.RawRole);
    }

    private static bool ContainsAddressToken(string value)
    {
        if (string.IsNullOrEmpty(value))
        {
            return false;
        }

        foreach (string token in AddressBarTokens)
        {
            if (value.Contains(token, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        return false;
    }

    /// <inheritdoc />
    public void Dispose()
    {
        MtaWorker? worker;
        lock (_workerLock)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            worker = _worker;
            _worker = null;
        }

        worker?.Retire();
        GC.SuppressFinalize(this);
    }

    private sealed record WorkItem(
        Func<UiaComSession, object?> Execute,
        TaskCompletionSource<object?> Completion,
        DateTimeOffset DeadlineUtc,
        CancellationToken CallerCt);

    private sealed class MtaWorker
    {
        private readonly Channel<WorkItem> _channel;
        private readonly ILogSink _log;
        private readonly global::System.Action? _onRetiredExit;
        private readonly Thread _thread;
        private int _countedAsRetired;
        private volatile bool _retired;

        public bool IsRetired => _retired;

        public MtaWorker(ILogSink log, global::System.Action? onRetiredExit = null)
        {
            _log = log;
            _onRetiredExit = onRetiredExit;
            _channel = Channel.CreateBounded<WorkItem>(new BoundedChannelOptions(QueueCapacity)
            {
                FullMode = BoundedChannelFullMode.DropWrite,
                SingleReader = true,
                SingleWriter = false,
            });

            _thread = new Thread(RunLoop)
            {
                IsBackground = true,
                Name = "AirCue.UIA.MTA",
            };
            _thread.SetApartmentState(ApartmentState.MTA);
            _thread.Start();
        }

        public bool TryEnqueue(WorkItem item) => !_retired && _channel.Writer.TryWrite(item);

        public bool TryMarkRetiredForRecovery() => Interlocked.Exchange(ref _countedAsRetired, 1) == 0;

        public void Retire()
        {
            if (_retired)
            {
                return;
            }

            _retired = true;
            _channel.Writer.TryComplete();
        }

        private void RunLoop()
        {
            int coHr = CoInitializeEx(0, CoInitMultithreaded);
            bool comInitialized = coHr >= 0; // S_OK or S_FALSE
            UiaComSession? session = null;
            try
            {
                session = UiaComSession.TryCreate(_log);
                var reader = _channel.Reader;
                while (!_retired && reader.WaitToReadAsync().AsTask().GetAwaiter().GetResult())
                {
                    while (!_retired && reader.TryRead(out var work))
                    {
                        if (work.CallerCt.IsCancellationRequested || DateTimeOffset.UtcNow >= work.DeadlineUtc)
                        {
                            work.Completion.TrySetCanceled();
                            continue;
                        }

                        try
                        {
                            if (session is null)
                            {
                                session = UiaComSession.TryCreate(_log);
                            }

                            if (session is null)
                            {
                                work.Completion.TrySetResult(null);
                                continue;
                            }

                            object? result = work.Execute(session);
                            work.Completion.TrySetResult(result);
                        }
                        catch (Exception ex) when (ex is COMException or InvalidOperationException or ArgumentException)
                        {
                            _log.Write(LogLevel.Warning, nameof(UiaAccessibilityService), $"UIA MTA call failed: {ex.Message}", ex);
                            work.Completion.TrySetResult(null);
                        }
                    }
                }
            }
            finally
            {
                session?.Dispose();
                if (comInitialized)
                {
                    CoUninitialize();
                }
                if (Volatile.Read(ref _countedAsRetired) != 0)
                {
                    _onRetiredExit?.Invoke();
                }
            }
        }
    }

    /// <summary>
    /// Thread-confined COM UIA wrapper living exclusively inside a single MTA worker thread.
    /// </summary>
    private sealed unsafe class UiaComSession : IDisposable
    {
        private readonly ILogSink _log;
        private nint _automation;
        private nint _controlWalker;
        private nint _cacheRequest;

        private UiaComSession(nint automation, nint controlWalker, nint cacheRequest, ILogSink log)
        {
            _automation = automation;
            _controlWalker = controlWalker;
            _cacheRequest = cacheRequest;
            _log = log;
        }

        public static UiaComSession? TryCreate(ILogSink log)
        {
            Guid iid = IidIUIAutomation;
            Guid clsid8 = ClsidCUIAutomation8;
            nint automation = 0;
            int hr = CoCreateInstance(&clsid8, 0, ClsCtxInprocServer, &iid, &automation);
            if (hr < 0 || automation == 0)
            {
                Guid clsidBase = ClsidCUIAutomation;
                hr = CoCreateInstance(&clsidBase, 0, ClsCtxInprocServer, &iid, &automation);
                if (hr < 0 || automation == 0)
                {
                    log.Write(LogLevel.Warning, nameof(UiaAccessibilityService), $"CoCreateInstance(CUIAutomation) failed (0x{hr:X8}).");
                    return null;
                }
            }

            // Configure IUIAutomation2 timeouts if available so hung providers fail promptly.
            Guid iid2 = IidIUIAutomation2;
            nint automation2 = 0;
            if (QueryInterface(automation, &iid2, &automation2) >= 0 && automation2 != 0)
            {
                try
                {
                    // IUIAutomation2: 61 put_ConnectionTimeout, 63 put_TransactionTimeout
                    _ = ((delegate* unmanaged[Stdcall]<nint, uint, int>)(*(void***)automation2)[61])(automation2, ConnectionTimeoutMs);
                    _ = ((delegate* unmanaged[Stdcall]<nint, uint, int>)(*(void***)automation2)[63])(automation2, TransactionTimeoutMs);
                }
                finally
                {
                    Release(automation2);
                }
            }

            nint walker = 0;
            // IUIAutomation::get_ControlViewWalker = slot 14
            if (((delegate* unmanaged[Stdcall]<nint, nint*, int>)(*(void***)automation)[14])(automation, &walker) < 0 || walker == 0)
            {
                Release(automation);
                return null;
            }

            nint cacheReq = 0;
            // IUIAutomation::CreateCacheRequest = slot 20
            if (((delegate* unmanaged[Stdcall]<nint, nint*, int>)(*(void***)automation)[20])(automation, &cacheReq) < 0 || cacheReq == 0)
            {
                Release(walker);
                Release(automation);
                return null;
            }

            // IUIAutomationCacheRequest: 3 AddProperty, 4 AddPattern, 7 put_TreeScope, 11 put_AutomationElementMode
            foreach (int propId in CachedPropertyIds)
            {
                _ = ((delegate* unmanaged[Stdcall]<nint, int, int>)(*(void***)cacheReq)[3])(cacheReq, propId);
            }
            _ = ((delegate* unmanaged[Stdcall]<nint, int, int>)(*(void***)cacheReq)[4])(cacheReq, UiaInvokePatternId);
            _ = ((delegate* unmanaged[Stdcall]<nint, int, int>)(*(void***)cacheReq)[4])(cacheReq, UiaValuePatternId);
            _ = ((delegate* unmanaged[Stdcall]<nint, int, int>)(*(void***)cacheReq)[4])(cacheReq, UiaTextPatternId);
            _ = ((delegate* unmanaged[Stdcall]<nint, int, int>)(*(void***)cacheReq)[7])(cacheReq, TreeScopeElement);
            _ = ((delegate* unmanaged[Stdcall]<nint, int, int>)(*(void***)cacheReq)[11])(cacheReq, AutomationElementModeFull);

            return new UiaComSession(automation, walker, cacheReq, log);
        }

        public bool HasHydratedContent(nint hwnd)
        {
            nint root = ElementFromHandleBuildCache(hwnd);
            if (root == 0)
            {
                return false;
            }

            try
            {
                nint firstChild = GetFirstChildBuildCache(root);
                if (firstChild == 0)
                {
                    return false;
                }
                Release(firstChild);
                return true;
            }
            finally
            {
                Release(root);
            }
        }

        public AccessibilityContext InspectWindow(WindowSnapshot window)
        {
            nint root = ElementFromHandleBuildCache((nint)window.WindowHandle);
            if (root == 0)
            {
                return AccessibilityContext.Empty(secure: false);
            }

            try
            {
                var items = new List<AccessibilityItem>(64);
                var scrollAreas = new List<ScreenRect>(8);
                var textRegions = new List<ScreenRect>(16);
                var readouts = new List<AccessibilityReadout>(16);
                var queue = new Queue<(nint Element, int Depth)>(64);

                bool traversalComplete = true;
                bool hasNonShellNode = false;
                int windowControlCount = 0;
                int nextId = 1;

                queue.Enqueue((root, 0));
                bool rootEnqueued = true;
                int visited = 0;

                while (queue.Count > 0)
                {
                    var (element, depth) = queue.Dequeue();
                    bool isRoot = rootEnqueued && element == root;
                    if (isRoot)
                    {
                        rootEnqueued = false;
                    }

                    try
                    {
                        if (visited >= MaxNodesPerSnapshot)
                        {
                            traversalComplete = false;
                            continue;
                        }

                        visited++;
                        CachedNode node = ReadCachedNode(element);

                        if (!isRoot && !node.IsOffscreen && !node.Frame.IsEmpty)
                        {
                            if (!node.Role.IsOpaqueShellRole())
                            {
                                hasNonShellNode = true;
                            }

                            if (node.IsPassword)
                            {
                                // Never expose password bounds, labels, automation IDs, or values.
                                // Only continue skipping children inside protected inputs.
                                continue;
                            }

                            if (node.IsScrollAvailable)
                            {
                                scrollAreas.Add(node.Frame);
                            }

                            if (node.Role is ControlRole.StaticText or ControlRole.Document or ControlRole.WebArea)
                            {
                                textRegions.Add(node.Frame);
                                if (node.Role == ControlRole.StaticText && node.Name.Length > 0)
                                {
                                    readouts.Add(AccessibilityReadout.FromText(node.Role, node.Frame, node.Name));
                                }
                            }

                            bool isWindowControl = node.Role == ControlRole.TitleBar || depth == 1 && node.Frame.Height <= 44 && node.Role == ControlRole.Button;
                            if (isWindowControl)
                            {
                                windowControlCount++;
                            }

                            bool actionable = node.IsInvokeAvailable || node.IsValueAvailable || node.IsTextAvailable || node.Role.IsEditableInput() || node.Name.Length > 0;
                            if (actionable && nextId <= MaxNodesPerSnapshot)
                            {
                                string label = node.Name.Length > 0 ? TextRedaction.Compact(node.Name, 120) : string.Empty;
                                items.Add(new AccessibilityItem(
                                    Id: nextId++,
                                    Role: node.Role,
                                    Label: label,
                                    Frame: node.Frame,
                                    CanPress: node.IsInvokeAvailable || node.Role is ControlRole.Button or ControlRole.Link or ControlRole.MenuItem or ControlRole.Tab or ControlRole.CheckBox or ControlRole.RadioButton,
                                    WindowControl: isWindowControl,
                                    IsEnabled: node.IsEnabled,
                                    IsPassword: false,
                                    RawRole: node.ClassName,
                                    AutomationId: node.AutomationId,
                                    ValuePatternAvailable: node.IsValueAvailable,
                                    TextPatternAvailable: node.IsTextAvailable,
                                    RuntimeIdentityHash: node.RuntimeIdHash));
                            }
                        }

                        if (depth < MaxTreeDepth && visited < MaxNodesPerSnapshot)
                        {
                            nint child = GetFirstChildBuildCache(element);
                            int siblings = 0;
                            while (child != 0)
                            {
                                if (siblings >= 64 || queue.Count >= MaxNodesPerSnapshot)
                                {
                                    traversalComplete = false;
                                    Release(child);
                                    break;
                                }

                                queue.Enqueue((child, depth + 1));
                                siblings++;
                                nint next = GetNextSiblingBuildCache(child);
                                child = next;
                            }
                        }
                        else if (depth >= MaxTreeDepth)
                        {
                            traversalComplete = false;
                        }
                    }
                    finally
                    {
                        if (!isRoot)
                        {
                            Release(element);
                        }
                    }
                }

                // Drain any unvisited queued elements on early exit so zero COM refs leak.
                while (queue.Count > 0)
                {
                    var (leftover, _) = queue.Dequeue();
                    if (leftover != root)
                    {
                        Release(leftover);
                    }
                }

                (ControlRole focusedRole, bool focusedSecure, ScreenRect? focusedFrame, _, bool focusClean, bool? focusedIsEmpty, bool? focusedIsEditable) =
                    QueryFocusState();

                ScreenRect rootFrame = ReadCachedBoundingRect(root);
                return new AccessibilityContext(
                    WindowTitle: window.Title,
                    WindowFrame: !rootFrame.IsEmpty ? rootFrame : window.EffectiveBoundsPx,
                    Items: items,
                    FocusedRole: focusedRole,
                    Secure: focusedSecure,
                    FocusedFrame: focusedSecure ? null : focusedFrame,
                    ScrollAreas: scrollAreas,
                    FocusedIsEmpty: focusedIsEmpty,
                    FocusedIsEditable: focusedIsEditable,
                    TextRegions: textRegions,
                    Readouts: readouts,
                    Readable: true,
                    TraversalComplete: traversalComplete,
                    FocusQueryClean: focusClean,
                    HasNonShellNode: hasNonShellNode,
                    FocusedEditableAncestor: false,
                    WindowControlCount: windowControlCount,
                    FocusedRawRole: focusedSecure ? "AXSecureTextField" : string.Empty);
            }
            finally
            {
                Release(root);
            }
        }

        public AccessibilityItem? HitTest(WindowSnapshot window, ScreenPoint pointGlobal)
        {
            var nativePt = new DisplayMetrics.POINT
            {
                X = (int)Math.Round(pointGlobal.X, MidpointRounding.AwayFromZero),
                Y = (int)Math.Round(pointGlobal.Y, MidpointRounding.AwayFromZero),
            };

            nint hit = 0;
            // IUIAutomation::ElementFromPointBuildCache = slot 11
            int hr = ((delegate* unmanaged[Stdcall]<nint, DisplayMetrics.POINT, nint, nint*, int>)(*(void***)_automation)[11])(
                _automation, nativePt, _cacheRequest, &hit);
            if (hr < 0 || hit == 0)
            {
                return null;
            }

            try
            {
                CachedNode node = ReadCachedNode(hit);
                if (node.IsPassword)
                {
                    return AccessibilityItem.ProtectedInput(pointGlobal);
                }

                if (node.Frame.IsEmpty)
                {
                    return null;
                }

                return new AccessibilityItem(
                    Id: 0,
                    Role: node.Role,
                    Label: TextRedaction.Compact(node.Name, 120),
                    Frame: node.Frame,
                    CanPress: node.IsInvokeAvailable || node.Role is ControlRole.Button or ControlRole.Link or ControlRole.MenuItem or ControlRole.Tab,
                    WindowControl: node.Role == ControlRole.TitleBar,
                    IsEnabled: node.IsEnabled,
                    IsPassword: false,
                    RawRole: node.ClassName,
                    AutomationId: node.AutomationId,
                    ValuePatternAvailable: node.IsValueAvailable,
                    TextPatternAvailable: node.IsTextAvailable,
                    RuntimeIdentityHash: node.RuntimeIdHash);
            }
            finally
            {
                Release(hit);
            }
        }

        public bool IsDisabledControl(WindowSnapshot window, ScreenPoint pointGlobal)
        {
            nint current = ElementFromPointBuildCache(pointGlobal);
            if (current == 0)
            {
                return false;
            }

            try
            {
                for (int depth = 0; depth <= MaxDisabledAncestorHops && current != 0; depth++)
                {
                    // Cached property reads only — never touch ValuePattern or TextPattern here.
                    CachedNode node = ReadCachedNode(current);
                    if (node.IsPassword || !MatchesTargetWindow(node, window))
                    {
                        return false;
                    }

                    if (depth == 0 && node.IsOffscreen)
                    {
                        return false;
                    }

                    if (!node.IsOffscreen
                        && IsDisabledClickableControlType(node.ControlTypeId)
                        && !node.IsEnabled)
                    {
                        return true;
                    }

                    if (depth == MaxDisabledAncestorHops)
                    {
                        break;
                    }

                    nint parent = GetParentBuildCache(current);
                    if (parent == 0)
                    {
                        break;
                    }
                    if (parent == current)
                    {
                        Release(parent);
                        break;
                    }

                    Release(current);
                    current = parent;
                }

                return false;
            }
            finally
            {
                if (current != 0)
                {
                    Release(current);
                }
            }
        }

        public bool TryInvoke(WindowSnapshot window, AccessibilityItem item)
        {
            if (item.Frame.IsEmpty)
            {
                return false;
            }

            nint element = ElementFromPointBuildCache(item.Frame.Center);
            if (element == 0)
            {
                return false;
            }

            try
            {
                CachedNode node = ReadCachedNode(element);
                if (node.IsPassword
                    || (!node.IsEnabled && IsDisabledClickableControlType(node.ControlTypeId))
                    || (item.RuntimeIdentityHash.HasValue && node.RuntimeIdHash != item.RuntimeIdentityHash))
                {
                    return false;
                }

                if (!MatchesTargetWindow(node, window))
                {
                    _log.Write(
                        LogLevel.Warning,
                        nameof(UiaAccessibilityService),
                        $"Refusing UIA Invoke: hit element (pid={node.ProcessId}, hwnd=0x{node.NativeWindowHandle:X}) does not match target window (pid={window.ProcessId}, hwnd=0x{window.WindowHandle:X}).");
                    return false;
                }

                nint pattern = GetPatternObject(element, UiaInvokePatternId);
                if (pattern == 0)
                {
                    return false;
                }

                try
                {
                    Guid invokeIid = IidIUIAutomationInvokePattern;
                    nint typed = 0;
                    if (QueryInterface(pattern, &invokeIid, &typed) < 0 || typed == 0)
                    {
                        return false;
                    }

                    try
                    {
                        // IUIAutomationInvokePattern::Invoke = slot 3
                        return ((delegate* unmanaged[Stdcall]<nint, int>)(*(void***)typed)[3])(typed) >= 0;
                    }
                    finally
                    {
                        Release(typed);
                    }
                }
                finally
                {
                    Release(pattern);
                }
            }
            finally
            {
                Release(element);
            }
        }

        public UiaValueReadResult TryReadValue(WindowSnapshot window, AccessibilityItem item)
        {
            if (item.Frame.IsEmpty)
            {
                return new UiaValueReadResult(null, NeedsOcrFallback: IsAddressBarLike(item), "empty_frame");
            }

            bool isAddressBar = IsAddressBarLike(item);
            nint element = ElementFromPointBuildCache(item.Frame.Center);
            if (element == 0)
            {
                return new UiaValueReadResult(null, NeedsOcrFallback: isAddressBar, "element_not_found");
            }

            try
            {
                CachedNode node = ReadCachedNode(element);
                if (node.IsPassword)
                {
                    return new UiaValueReadResult(null, NeedsOcrFallback: false, "password_control");
                }

                if (!MatchesTargetWindow(node, window))
                {
                    _log.Write(
                        LogLevel.Warning,
                        nameof(UiaAccessibilityService),
                        $"Refusing UIA value read: hit element (pid={node.ProcessId}, hwnd=0x{node.NativeWindowHandle:X}) does not match target window (pid={window.ProcessId}, hwnd=0x{window.WindowHandle:X}).");
                    return new UiaValueReadResult(null, NeedsOcrFallback: isAddressBar, "window_mismatch");
                }

                isAddressBar |= IsAddressBarLike(item with
                {
                    Role = node.Role != ControlRole.Unknown ? node.Role : item.Role,
                    AutomationId = node.AutomationId,
                    Label = node.Name,
                    RawRole = node.ClassName,
                });

                string? firstRead = ReadValueOrTextPattern(element);
                if (!isAddressBar)
                {
                    return new UiaValueReadResult(firstRead, NeedsOcrFallback: false, firstRead is null ? "pattern_unavailable" : "ok");
                }

                // Chromium/Edge omnibox ValuePattern reads can be non-atomic mid-edit or return stale/empty text.
                // Re-read immediately and verify stability; signal OCR fallback if empty or inconsistent.
                string? secondRead = ReadValueOrTextPattern(element);
                if (string.IsNullOrEmpty(firstRead) || !string.Equals(firstRead, secondRead, StringComparison.Ordinal))
                {
                    _log.Write(
                        LogLevel.Information,
                        nameof(UiaAccessibilityService),
                        "Address bar UIA read was empty or non-atomic across double-read; signaling OCR fallback.");
                    return new UiaValueReadResult(null, NeedsOcrFallback: true, "address_bar_non_atomic");
                }

                return new UiaValueReadResult(firstRead, NeedsOcrFallback: false, "ok");
            }
            finally
            {
                Release(element);
            }
        }

        private (ControlRole Role, bool Secure, ScreenRect? Frame, string RawRole, bool Clean, bool? IsEmpty, bool? IsEditable) QueryFocusState()
        {
            nint focused = 0;
            // IUIAutomation::GetFocusedElementBuildCache = slot 12
            int hr = ((delegate* unmanaged[Stdcall]<nint, nint, nint*, int>)(*(void***)_automation)[12])(
                _automation, _cacheRequest, &focused);
            if (hr < 0 || focused == 0)
            {
                return (ControlRole.Unknown, false, null, string.Empty, false, null, null);
            }

            try
            {
                CachedNode node = ReadCachedNode(focused);
                if (node.IsPassword)
                {
                    return (ControlRole.SecureTextField, true, null, "AXSecureTextField", true, null, false);
                }

                bool isEditable = node.Role.IsEditableInput() || node.IsValueAvailable || node.IsTextAvailable;
                bool? isEmpty = null;
                if (isEditable)
                {
                    string? val = ReadValueOrTextPattern(focused);
                    if (val is not null)
                    {
                        isEmpty = val.Length == 0;
                    }
                }

                return (node.Role, false, node.Frame.IsEmpty ? null : node.Frame, node.ClassName, true, isEmpty, isEditable);
            }
            finally
            {
                Release(focused);
            }
        }

        private static string? ReadValueOrTextPattern(nint element)
        {
            nint valPatUnk = GetPatternObject(element, UiaValuePatternId);
            if (valPatUnk != 0)
            {
                try
                {
                    Guid valIid = IidIUIAutomationValuePattern;
                    nint valPat = 0;
                    if (QueryInterface(valPatUnk, &valIid, &valPat) >= 0 && valPat != 0)
                    {
                        try
                        {
                            nint bstr = 0;
                            // IUIAutomationValuePattern: 3 SetValue, 4 get_CurrentValue
                            if (((delegate* unmanaged[Stdcall]<nint, nint*, int>)(*(void***)valPat)[4])(valPat, &bstr) >= 0 && bstr != 0)
                            {
                                try
                                {
                                    return Marshal.PtrToStringBSTR(bstr);
                                }
                                finally
                                {
                                    Marshal.FreeBSTR(bstr);
                                }
                            }
                        }
                        finally
                        {
                            Release(valPat);
                        }
                    }
                }
                finally
                {
                    Release(valPatUnk);
                }
            }

            nint textPatUnk = GetPatternObject(element, UiaTextPatternId);
            if (textPatUnk != 0)
            {
                try
                {
                    Guid textIid = IidIUIAutomationTextPattern;
                    nint textPat = 0;
                    if (QueryInterface(textPatUnk, &textIid, &textPat) >= 0 && textPat != 0)
                    {
                        try
                        {
                            nint docRange = 0;
                            // IUIAutomationTextPattern::get_DocumentRange = slot 7
                            if (((delegate* unmanaged[Stdcall]<nint, nint*, int>)(*(void***)textPat)[7])(textPat, &docRange) >= 0 && docRange != 0)
                            {
                                try
                                {
                                    nint bstr = 0;
                                    // IUIAutomationTextRange::GetText = slot 12
                                    if (((delegate* unmanaged[Stdcall]<nint, int, nint*, int>)(*(void***)docRange)[12])(docRange, 4096, &bstr) >= 0 && bstr != 0)
                                    {
                                        try
                                        {
                                            return Marshal.PtrToStringBSTR(bstr);
                                        }
                                        finally
                                        {
                                            Marshal.FreeBSTR(bstr);
                                        }
                                    }
                                }
                                finally
                                {
                                    Release(docRange);
                                }
                            }
                        }
                        finally
                        {
                            Release(textPat);
                        }
                    }
                }
                finally
                {
                    Release(textPatUnk);
                }
            }

            return null;
        }

        private nint ElementFromHandleBuildCache(nint hwnd)
        {
            nint el = 0;
            // IUIAutomation::ElementFromHandleBuildCache = slot 10
            int hr = ((delegate* unmanaged[Stdcall]<nint, nint, nint, nint*, int>)(*(void***)_automation)[10])(
                _automation, hwnd, _cacheRequest, &el);
            return hr >= 0 ? el : 0;
        }

        private nint ElementFromPointBuildCache(ScreenPoint point)
        {
            var pt = new DisplayMetrics.POINT
            {
                X = (int)Math.Round(point.X, MidpointRounding.AwayFromZero),
                Y = (int)Math.Round(point.Y, MidpointRounding.AwayFromZero),
            };
            nint el = 0;
            int hr = ((delegate* unmanaged[Stdcall]<nint, DisplayMetrics.POINT, nint, nint*, int>)(*(void***)_automation)[11])(
                _automation, pt, _cacheRequest, &el);
            return hr >= 0 ? el : 0;
        }

        private nint GetParentBuildCache(nint element)
        {
            nint parent = 0;
            // IUIAutomationTreeWalker::GetParentElementBuildCache = slot 9
            int hr = ((delegate* unmanaged[Stdcall]<nint, nint, nint, nint*, int>)(*(void***)_controlWalker)[9])(
                _controlWalker, element, _cacheRequest, &parent);
            return hr >= 0 ? parent : 0;
        }

        private nint GetFirstChildBuildCache(nint element)
        {
            nint child = 0;
            // IUIAutomationTreeWalker::GetFirstChildElementBuildCache = slot 10
            int hr = ((delegate* unmanaged[Stdcall]<nint, nint, nint, nint*, int>)(*(void***)_controlWalker)[10])(
                _controlWalker, element, _cacheRequest, &child);
            return hr >= 0 ? child : 0;
        }

        private nint GetNextSiblingBuildCache(nint element)
        {
            nint next = 0;
            // IUIAutomationTreeWalker::GetNextSiblingElementBuildCache = slot 12
            int hr = ((delegate* unmanaged[Stdcall]<nint, nint, nint, nint*, int>)(*(void***)_controlWalker)[12])(
                _controlWalker, element, _cacheRequest, &next);
            return hr >= 0 ? next : 0;
        }

        private static nint GetPatternObject(nint element, int patternId)
        {
            nint pattern = 0;
            // IUIAutomationElement::GetCachedPattern = slot 17, fallback GetCurrentPattern = slot 16
            if (((delegate* unmanaged[Stdcall]<nint, int, nint*, int>)(*(void***)element)[17])(element, patternId, &pattern) >= 0 && pattern != 0)
            {
                return pattern;
            }
            if (((delegate* unmanaged[Stdcall]<nint, int, nint*, int>)(*(void***)element)[16])(element, patternId, &pattern) >= 0 && pattern != 0)
            {
                return pattern;
            }
            return 0;
        }

        private static bool MatchesTargetWindow(CachedNode node, WindowSnapshot window)
        {
            if (window.ProcessId != 0 && node.ProcessId != window.ProcessId)
            {
                return false;
            }

            nint targetHwnd = new(window.WindowHandle);
            if (targetHwnd != 0 && node.NativeWindowHandle != 0 && node.NativeWindowHandle != targetHwnd)
            {
                nint rootHwnd = GetAncestor(node.NativeWindowHandle, GaRoot);
                if (rootHwnd != targetHwnd)
                {
                    return false;
                }
            }

            return true;
        }

        private static CachedNode ReadCachedNode(nint element)
        {
            bool isPassword = ReadCachedBool(element, UiaIsPasswordPropertyId);
            int controlTypeId = ReadCachedInt(element, UiaControlTypePropertyId);
            int processId = ReadCachedInt(element, UiaProcessIdPropertyId);
            nint nativeHwnd = new(unchecked((uint)ReadCachedInt(element, UiaNativeWindowHandlePropertyId)));
            ControlRole role = ControlRoleExtensions.FromUiaControlTypeId(controlTypeId, isPassword);
            if (isPassword)
            {
                return new CachedNode(
                    Role: ControlRole.SecureTextField,
                    ControlTypeId: controlTypeId,
                    Name: string.Empty,
                    AutomationId: string.Empty,
                    ClassName: "AXSecureTextField",
                    Frame: ScreenRect.Empty,
                    IsEnabled: true,
                    IsOffscreen: false,
                    IsPassword: true,
                    IsInvokeAvailable: false,
                    IsValueAvailable: false,
                    IsTextAvailable: false,
                    IsScrollAvailable: false,
                    RuntimeIdHash: null,
                    ProcessId: processId,
                    NativeWindowHandle: nativeHwnd);
            }

            string name = ReadCachedString(element, UiaNamePropertyId);
            string automationId = ReadCachedString(element, UiaAutomationIdPropertyId);
            string className = ReadCachedString(element, UiaClassNamePropertyId);
            ScreenRect frame = ReadCachedBoundingRect(element);
            bool isEnabled = ReadCachedBool(element, UiaIsEnabledPropertyId, defaultValue: true);
            bool isOffscreen = ReadCachedBool(element, UiaIsOffscreenPropertyId);
            bool isInvoke = ReadCachedBool(element, UiaIsInvokePatternAvailablePropertyId);
            bool isValue = ReadCachedBool(element, UiaIsValuePatternAvailablePropertyId);
            bool isText = ReadCachedBool(element, UiaIsTextPatternAvailablePropertyId);
            bool isScroll = ReadCachedBool(element, UiaIsScrollPatternAvailablePropertyId);
            long? runtimeHash = ReadCachedRuntimeIdHash(element);

            if (role == ControlRole.TextField
                && (automationId.Contains("search", StringComparison.OrdinalIgnoreCase)
                    || name.Contains("search", StringComparison.OrdinalIgnoreCase)
                    || name.Contains("搜索", StringComparison.Ordinal)))
            {
                role = ControlRole.SearchField;
            }

            return new CachedNode(role, controlTypeId, name, automationId, className, frame, isEnabled, isOffscreen, false, isInvoke, isValue, isText, isScroll, runtimeHash, processId, nativeHwnd);
        }

        private static bool ReadCachedBool(nint element, int propertyId, bool defaultValue = false)
        {
            VARIANT v = default;
            if (!TryGetCachedVariant(element, propertyId, &v))
            {
                return defaultValue;
            }

            try
            {
                return v.Vt == VtBool ? v.Data.BoolVal != 0 : defaultValue;
            }
            finally
            {
                _ = VariantClear(&v);
            }
        }

        private static int ReadCachedInt(nint element, int propertyId)
        {
            VARIANT v = default;
            if (!TryGetCachedVariant(element, propertyId, &v))
            {
                return 0;
            }

            try
            {
                return v.Vt == VtI4 ? v.Data.IntVal : 0;
            }
            finally
            {
                _ = VariantClear(&v);
            }
        }

        private static string ReadCachedString(nint element, int propertyId)
        {
            VARIANT v = default;
            if (!TryGetCachedVariant(element, propertyId, &v))
            {
                return string.Empty;
            }

            try
            {
                return v.Vt == VtBstr && v.Data.PtrVal != 0
                    ? Marshal.PtrToStringBSTR(v.Data.PtrVal)
                    : string.Empty;
            }
            finally
            {
                _ = VariantClear(&v);
            }
        }

        private static ScreenRect ReadCachedBoundingRect(nint element)
        {
            VARIANT v = default;
            if (!TryGetCachedVariant(element, UiaBoundingRectanglePropertyId, &v))
            {
                return ScreenRect.Empty;
            }

            try
            {
                if (v.Vt != (VtArray | VtR8) || v.Data.PtrVal == 0)
                {
                    return ScreenRect.Empty;
                }

                nint psa = v.Data.PtrVal;
                int lBound = 0;
                int uBound = -1;
                if (SafeArrayGetLBound(psa, 1, &lBound) < 0 || SafeArrayGetUBound(psa, 1, &uBound) < 0 || uBound - lBound + 1 < 4)
                {
                    return ScreenRect.Empty;
                }

                void* raw = null;
                if (SafeArrayAccessData(psa, &raw) < 0 || raw == null)
                {
                    return ScreenRect.Empty;
                }

                try
                {
                    double* d = (double*)raw;
                    double x = d[0];
                    double y = d[1];
                    double w = d[2];
                    double h = d[3];
                    return double.IsFinite(x) && double.IsFinite(y) && double.IsFinite(w) && double.IsFinite(h) && w > 0 && h > 0
                        ? new ScreenRect(x, y, w, h)
                        : ScreenRect.Empty;
                }
                finally
                {
                    _ = SafeArrayUnaccessData(psa);
                }
            }
            finally
            {
                _ = VariantClear(&v);
            }
        }

        private static long? ReadCachedRuntimeIdHash(nint element)
        {
            VARIANT v = default;
            if (!TryGetCachedVariant(element, UiaRuntimeIdPropertyId, &v))
            {
                return null;
            }

            try
            {
                if (v.Vt != (VtArray | VtI4) || v.Data.PtrVal == 0)
                {
                    return null;
                }

                nint psa = v.Data.PtrVal;
                int lBound = 0;
                int uBound = -1;
                if (SafeArrayGetLBound(psa, 1, &lBound) < 0 || SafeArrayGetUBound(psa, 1, &uBound) < 0)
                {
                    return null;
                }

                int count = uBound - lBound + 1;
                if (count <= 0)
                {
                    return null;
                }

                void* raw = null;
                if (SafeArrayAccessData(psa, &raw) < 0 || raw == null)
                {
                    return null;
                }

                try
                {
                    int* ints = (int*)raw;
                    ulong hash = 14695981039346656037UL;
                    for (int i = 0; i < count; i++)
                    {
                        hash ^= unchecked((uint)ints[i]);
                        hash *= 1099511628211UL;
                    }
                    return unchecked((long)hash);
                }
                finally
                {
                    _ = SafeArrayUnaccessData(psa);
                }
            }
            finally
            {
                _ = VariantClear(&v);
            }
        }

        private static bool TryGetCachedVariant(nint element, int propertyId, VARIANT* value)
        {
            // IUIAutomationElement::GetCachedPropertyValue = slot 12
            int hr = ((delegate* unmanaged[Stdcall]<nint, int, VARIANT*, int>)(*(void***)element)[12])(
                element, propertyId, value);
            return hr >= 0 && value->Vt != VtEmpty;
        }

        private static int QueryInterface(nint obj, Guid* iid, nint* result) =>
            ((delegate* unmanaged[Stdcall]<nint, Guid*, nint*, int>)(*(void***)obj)[0])(obj, iid, result);

        private static uint Release(nint obj) =>
            obj == 0 ? 0u : ((delegate* unmanaged[Stdcall]<nint, uint>)(*(void***)obj)[2])(obj);

        public void Dispose()
        {
            if (_cacheRequest != 0)
            {
                Release(_cacheRequest);
                _cacheRequest = 0;
            }
            if (_controlWalker != 0)
            {
                Release(_controlWalker);
                _controlWalker = 0;
            }
            if (_automation != 0)
            {
                Release(_automation);
                _automation = 0;
            }
        }
    }

    // Locked Wave-7C clickable ControlTypeId set (Button, CheckBox, Hyperlink, MenuItem, RadioButton, TabItem).
    private static bool IsDisabledClickableControlType(int controlTypeId) =>
        controlTypeId is 50000 or 50002 or 50005 or 50011 or 50013 or 50019;

    private readonly record struct CachedNode(
        ControlRole Role,
        int ControlTypeId,
        string Name,
        string AutomationId,
        string ClassName,
        ScreenRect Frame,
        bool IsEnabled,
        bool IsOffscreen,
        bool IsPassword,
        bool IsInvokeAvailable,
        bool IsValueAvailable,
        bool IsTextAvailable,
        bool IsScrollAvailable,
        long? RuntimeIdHash,
        int ProcessId,
        nint NativeWindowHandle);

    [StructLayout(LayoutKind.Explicit, Size = 16)]
    private struct VariantUnion
    {
        [FieldOffset(0)] public short BoolVal;
        [FieldOffset(0)] public int IntVal;
        [FieldOffset(0)] public nint PtrVal;
    }

    [StructLayout(LayoutKind.Sequential, Size = 24)]
    private struct VARIANT
    {
        public ushort Vt;
        public ushort Reserved1;
        public ushort Reserved2;
        public ushort Reserved3;
        public VariantUnion Data;
    }

    [LibraryImport("ole32.dll")]
    private static partial int CoInitializeEx(nint pvReserved, uint dwCoInit);

    [LibraryImport("ole32.dll")]
    private static partial void CoUninitialize();

    [LibraryImport("ole32.dll")]
    private static unsafe partial int CoCreateInstance(
        Guid* rclsid,
        nint pUnkOuter,
        uint dwClsContext,
        Guid* riid,
        nint* ppv);

    [LibraryImport("oleaut32.dll")]
    private static unsafe partial int VariantClear(VARIANT* pvarg);

    [LibraryImport("oleaut32.dll")]
    private static unsafe partial int SafeArrayGetLBound(nint psa, uint nDim, int* plLbound);

    [LibraryImport("oleaut32.dll")]
    private static unsafe partial int SafeArrayGetUBound(nint psa, uint nDim, int* plUbound);

    [LibraryImport("oleaut32.dll")]
    private static unsafe partial int SafeArrayAccessData(nint psa, void** ppvData);

    [LibraryImport("oleaut32.dll")]
    private static partial int SafeArrayUnaccessData(nint psa);

    [LibraryImport("user32.dll")]
    private static partial nint GetAncestor(nint hwnd, uint gaFlags);
}
