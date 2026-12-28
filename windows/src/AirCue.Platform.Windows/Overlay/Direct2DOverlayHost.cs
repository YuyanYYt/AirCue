using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Platform.Windows.Capture;

namespace AirCue.Platform.Windows.Overlay;

/// <summary>
/// Win32 layered, transparent, click-through, topmost, non-activating tool window overlay host
/// (<c>WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_NOREDIRECTIONBITMAP</c>)
/// protected with <c>WDA_EXCLUDEFROMCAPTURE</c> and rendered via Direct2D 1.1 + DXGI Composition SwapChain
/// + DirectComposition. Sleeps on <c>MsgWaitForMultipleObjects</c> at 0% CPU when idle and paces active
/// animations with <c>IDXGIOutput::WaitForVBlank</c>.
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public sealed unsafe partial class Direct2DOverlayHost : IDisposable
{
    private const uint WsPopup = 0x80000000;
    private const uint WsVisible = 0x10000000;

    private const uint WsExLayered = 0x00080000;
    private const uint WsExTransparent = 0x00000020;
    private const uint WsExTopMost = 0x00000008;
    private const uint WsExNoActivate = 0x08000000;
    private const uint WsExToolWindow = 0x00000080;
    private const uint WsExNoRedirectionBitmap = 0x00200000;

    private const uint SwpNoActivate = 0x0010;
    private const uint SwpNoZOrder = 0x0004;
    private const uint SwpShowWindow = 0x0040;
    private const int SwHide = 0;
    private const int SwShowNoActivate = 4;

    private const uint WmMouseActivate = 0x0021;
    private const uint WmNcHitTest = 0x0084;
    private const uint WmEraseBkgnd = 0x0014;
    private const uint WmQuit = 0x0012;
    private const nint HtTransparent = -1;
    private const nint MaNoActivate = 3;

    private const uint PmRemove = 0x0001;
    private const uint QsAllInput = 0x04FF;
    private const uint WaitObject0 = 0x00000000;

    private const uint D2D1FactoryTypeSingleThreaded = 0;
    private const uint D2D1DeviceContextOptionsNone = 0;
    private const uint D2D1BitmapOptionsTarget = 0x1;
    private const uint D2D1BitmapOptionsCannotDraw = 0x2;
    private const uint D2D1AlphaModePremultiplied = 1;
    private const uint DxgiFormatB8G8R8A8Unorm = 87;
    private const uint DxgiUsageRenderTargetOutput = 0x20;
    private const uint DxgiScalingStretch = 0;
    private const uint DxgiSwapEffectFlipSequential = 3;
    private const uint DWriteFactoryTypeShared = 0;

    private const int D2DErrRecreateTarget = unchecked((int)0x8899000C);
    private const int DxgiErrorDeviceRemoved = unchecked((int)0x887A0005);
    private const int DxgiErrorDeviceReset = unchecked((int)0x887A0007);

    private static readonly Guid IidIDXGIDevice = new("54ec77fa-1377-44e6-8c32-88fd5f44c84c");
    private static readonly Guid IidIDXGIFactory2 = new("50c83a1c-e072-4c48-87b0-3630fa36a6d0");
    private static readonly Guid IidIDXGISurface = new("cafcb56c-6ac3-4889-bf47-9e23bbd260ec");
    private static readonly Guid IidID2D1Factory1 = new("bb12d362-daee-4b9a-aa1d-14ba401cfa1f");
    private static readonly Guid IidIDCompositionDevice = new("C37EA93A-E7AA-450D-B16F-9746CB0407F3");
    private static readonly Guid IidIDWriteFactory = new("b859ee5a-d838-4b5b-a2e8-1adc7d93db48");

    private static readonly long StartTicks = Stopwatch.GetTimestamp();

    private static long _nextClassId;

    private readonly ILogSink _log;
    private readonly AnnotationRenderer _renderer;
    private readonly string _className;
    private readonly object _boundsLock = new();
    private readonly ManualResetEventSlim _readyEvent = new(false);
    private readonly nint _wakeEventHandle;
    private readonly List<OutputEntry> _dxgiOutputs = [];

    private Thread? _renderThread;
    private ScreenRect _targetBoundsPx;
    private ScreenRect _activeBoundsPx;
    private ScreenPoint _activeMonitorPointPx;
    private bool _boundsDirty;
    private bool _visibleRequested = true;
    private volatile bool _stopRequested;
    private volatile bool _isIdle = true;
    private volatile bool _excludedFromCapture;
    private nint _hwnd;
    private ushort _classAtom;
    private bool _disposed;

    // Graphics stack (owned exclusively by _renderThread).
    private nint _d3dDevice;
    private nint _d3dContext;
    private nint _d2dFactory;
    private nint _d2dDevice;
    private nint _d2dContext;
    private nint _dwriteFactory;
    private nint _swapChain;
    private nint _targetBitmap;
    private nint _dcompDevice;
    private nint _dcompTarget;
    private nint _dcompVisual;
    private int _swapWidth;
    private int _swapHeight;

    /// <summary>Initializes a new Direct2D + DirectComposition overlay host spanning <paramref name="initialBoundsPx"/>.</summary>
    public Direct2DOverlayHost(ScreenRect? initialBoundsPx = null, ILogSink? log = null)
    {
        _log = log ?? NullLogSink.Instance;
        _renderer = new AnnotationRenderer();
        long id = Interlocked.Increment(ref _nextClassId);
        _className = $"AirCue.Overlay.{Environment.ProcessId}.{id}";
        var bounds = initialBoundsPx is { IsEmpty: false } b
            ? b.Integral()
            : DisplayMetrics.GetVirtualDesktop().VirtualBoundsPx;
        _targetBoundsPx = bounds;
        _activeBoundsPx = bounds;
        _activeMonitorPointPx = bounds.Center;
        _wakeEventHandle = CreateEventW(0, 0, 0, 0);
    }

    /// <summary>Window handle of the overlay HWND once started.</summary>
    public nint WindowHandle => _hwnd;

    /// <summary>True if <c>WDA_EXCLUDEFROMCAPTURE</c> was applied successfully to the overlay HWND.</summary>
    public bool IsExcludedFromCapture => _excludedFromCapture;

    /// <summary>True when no animations are active and the render thread is sleeping at 0% CPU.</summary>
    public bool IsIdle => _isIdle;

    /// <summary>Starts the dedicated overlay window and Direct2D/DirectComposition render thread.</summary>
    public void Start()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        if (_renderThread is not null)
        {
            return;
        }

        _stopRequested = false;
        _readyEvent.Reset();
        _renderThread = new Thread(RenderLoop)
        {
            IsBackground = true,
            Name = "AirCue.Overlay.D2D",
        };
        _renderThread.Start();
        _readyEvent.Wait(TimeSpan.FromSeconds(5));
    }

    /// <summary>Updates the overlay bounding rectangle in virtual-screen physical pixels.</summary>
    public void UpdateBounds(ScreenRect boundsPx)
    {
        if (boundsPx.IsEmpty)
        {
            return;
        }

        lock (_boundsLock)
        {
            _targetBoundsPx = boundsPx.Integral();
            _boundsDirty = true;
        }
        _renderer.MarkDirty();
        SignalWake();
    }

    /// <summary>Shows the overlay without activating it.</summary>
    public void ShowOverlay()
    {
        _visibleRequested = true;
        if (_hwnd != 0)
        {
            _ = ShowWindow(_hwnd, SwShowNoActivate);
        }
        _renderer.MarkDirty();
        SignalWake();
    }

    /// <summary>Hides the overlay window.</summary>
    public void HideOverlay()
    {
        _visibleRequested = false;
        if (_hwnd != 0)
        {
            _ = ShowWindow(_hwnd, SwHide);
        }
        SignalWake();
    }

    /// <summary>Smoothly moves the virtual <c>AI</c> cursor to <paramref name="pointGlobalPx"/>.</summary>
    public void MoveCursor(ScreenPoint pointGlobalPx, bool visible = true, bool instant = false)
    {
        if (pointGlobalPx.IsFinite)
        {
            lock (_boundsLock)
            {
                _activeMonitorPointPx = pointGlobalPx;
            }
        }
        _renderer.Cursor.MoveTo(pointGlobalPx, NowSeconds(), visible, instant);
        _renderer.MarkDirty();
        SignalWake();
    }

    /// <summary>Shows or fades out the virtual <c>AI</c> cursor.</summary>
    public void SetCursorVisible(bool visible)
    {
        _renderer.Cursor.SetVisible(visible, NowSeconds());
        _renderer.MarkDirty();
        SignalWake();
    }

    /// <summary>Triggers an expanding click ripple at <paramref name="pointGlobalPx"/>.</summary>
    public void TriggerClickRipple(ScreenPoint pointGlobalPx)
    {
        if (pointGlobalPx.IsFinite)
        {
            lock (_boundsLock)
            {
                _activeMonitorPointPx = pointGlobalPx;
            }
        }
        _renderer.Cursor.TriggerClickRipple(pointGlobalPx, NowSeconds());
        _renderer.MarkDirty();
        SignalWake();
    }

    /// <summary>Adds an overlay annotation with 12-second auto-fade.</summary>
    public void AddAnnotation(AnnotationItem item)
    {
        if (!item.Rect.IsEmpty)
        {
            lock (_boundsLock)
            {
                _activeMonitorPointPx = item.Rect.Center;
            }
        }
        _renderer.AddAnnotation(item, DateTimeOffset.UtcNow);
        SignalWake();
    }

    /// <summary>Applies a parsed <see cref="DrawingPrimitive"/> command onto the overlay scene.</summary>
    public void ApplyDrawingPrimitive(DrawingPrimitive primitive)
    {
        ScreenRect bounds;
        lock (_boundsLock)
        {
            bounds = _targetBoundsPx;
        }
        _renderer.ApplyPrimitive(primitive, DateTimeOffset.UtcNow, bounds);
        SignalWake();
    }

    /// <summary>Enables or clears the translucent spotlight cutout around <paramref name="targetRectPx"/>.</summary>
    public void SetSpotlight(ScreenRect? targetRectPx, float dimAlpha = 0.42f)
    {
        _renderer.SetSpotlight(targetRectPx, dimAlpha);
        SignalWake();
    }

    /// <summary>Clears all active annotations, primitives, and spotlight masks.</summary>
    public void ClearAnnotations()
    {
        _renderer.ClearAll();
        SignalWake();
    }

    private void SignalWake()
    {
        if (_wakeEventHandle != 0)
        {
            _ = SetEvent(_wakeEventHandle);
        }
    }

    private static double NowSeconds() => Stopwatch.GetElapsedTime(StartTicks).TotalSeconds;

    private void RenderLoop()
    {
        try
        {
            if (!CreateOverlayWindow())
            {
                _log.Write(LogLevel.Error, nameof(Direct2DOverlayHost), "Failed to create Win32 overlay window.");
                return;
            }

            _excludedFromCapture = WindowEnumerator.TryExcludeWindowFromCapture(_hwnd, _log);
            if (!InitializeGraphics())
            {
                _log.Write(LogLevel.Error, nameof(Direct2DOverlayHost), "Failed to initialize Direct2D/DirectComposition overlay stack.");
                return;
            }
        }
        finally
        {
            _readyEvent.Set();
        }

        try
        {
            while (!_stopRequested)
            {
                PumpMessages();
                if (_stopRequested)
                {
                    break;
                }

                ApplyPendingResizeIfNeeded();

                var utcNow = DateTimeOffset.UtcNow;
                double monoNow = NowSeconds();
                uint waitMs = _renderer.GetWaitTimeoutMs(utcNow, monoNow);
                if (waitMs > 0)
                {
                    _isIdle = true;
                    // Sleep in kernel waiting on either Win32 messages, wake event, or next fade start: 0% CPU when idle.
                    nint evt = _wakeEventHandle;
                    uint wait = MsgWaitForMultipleObjects(evt != 0 ? 1u : 0u, evt != 0 ? &evt : null, 0, waitMs, QsAllInput);
                    if (wait == WaitObject0 && _stopRequested)
                    {
                        break;
                    }
                    continue;
                }

                _isIdle = false;
                WaitForVBlankOrFallback();
                RenderAndPresent(DateTimeOffset.UtcNow, NowSeconds());
            }
        }
        finally
        {
            ReleaseGraphics();
            DestroyOverlayWindow();
        }
    }

    private void RenderAndPresent(DateTimeOffset utcNow, double monoNow)
    {
        if (_d2dContext == 0 || _swapChain == 0 || _dcompDevice == 0 || _targetBitmap == 0)
        {
            if (!InitializeGraphics())
            {
                Thread.Sleep(50);
            }
            return;
        }

        // Render in 96-DPI physical virtual-desktop pixel coordinates so mixed-DPI monitors stay 1:1 aligned.
        SetDpi(_d2dContext, 96f, 96f);
        SetTarget(_d2dContext, _targetBitmap);

        BeginDraw(_d2dContext);
        Clear(_d2dContext, new AnnotationRenderer.D2D1_COLOR_F(0f, 0f, 0f, 0f));
        _ = _renderer.RenderFrame(
            _d2dContext,
            _activeBoundsPx,
            dpiScale: 1f,
            utcNow,
            monoNow,
            ResolveMonitorDpiScaleAt);
        int endHr = EndDraw(_d2dContext);

        if (endHr == D2DErrRecreateTarget)
        {
            _log.Write(LogLevel.Information, nameof(Direct2DOverlayHost), "Direct2D target lost; recreating graphics stack.");
            ReleaseGraphics();
            _ = InitializeGraphics();
            return;
        }

        int presentHr = SwapChainPresent(_swapChain, 0, 0);
        if (presentHr == DxgiErrorDeviceRemoved || presentHr == DxgiErrorDeviceReset)
        {
            _log.Write(LogLevel.Information, nameof(Direct2DOverlayHost), $"DXGI device lost (0x{presentHr:X8}); recreating graphics stack.");
            ReleaseGraphics();
            _ = InitializeGraphics();
            return;
        }

        _ = DCompCommit(_dcompDevice);
    }

    private static float ResolveMonitorDpiScaleAt(ScreenPoint pointGlobalPx)
    {
        nint hMon = DisplayMetrics.GetMonitorHandleAt(pointGlobalPx);
        if (hMon == 0)
        {
            return 1f;
        }
        var (_, dpiScale, _, _) = DisplayMetrics.DescribeMonitor(hMon);
        return dpiScale > 0 ? (float)dpiScale : 1f;
    }

    private void WaitForVBlankOrFallback()
    {
        nint output = SelectActiveDxgiOutput();
        if (output != 0)
        {
            // IDXGIOutput::WaitForVBlank = slot 10
            int hr = ((delegate* unmanaged[Stdcall]<nint, int>)(*(void***)output)[10])(output);
            if (hr >= 0)
            {
                return;
            }
        }
        Thread.Sleep(16);
    }

    private nint SelectActiveDxgiOutput()
    {
        if (_dxgiOutputs.Count == 0)
        {
            return 0;
        }

        ScreenPoint activePoint;
        lock (_boundsLock)
        {
            activePoint = _activeMonitorPointPx;
        }

        nint hMon = DisplayMetrics.GetMonitorHandleAt(activePoint);
        if (hMon != 0)
        {
            for (int i = 0; i < _dxgiOutputs.Count; i++)
            {
                if (_dxgiOutputs[i].HMonitor == hMon)
                {
                    return _dxgiOutputs[i].Output;
                }
            }
        }

        return _dxgiOutputs[0].Output;
    }

    private bool CreateOverlayWindow()
    {
        nint hInstance = GetModuleHandleW(null);

        fixed (char* clsPtr = _className)
        {
            var wc = new WNDCLASSEXW
            {
                CbSize = (uint)sizeof(WNDCLASSEXW),
                LpfnWndProc = &OverlayWndProc,
                HInstance = hInstance,
                LpszClassName = clsPtr,
            };
            _classAtom = RegisterClassExW(&wc);
            if (_classAtom == 0)
            {
                int err = Marshal.GetLastPInvokeError();
                if (err != 1410) // ERROR_CLASS_ALREADY_EXISTS
                {
                    return false;
                }
            }

            uint exStyle = WsExLayered
                           | WsExTransparent
                           | WsExTopMost
                           | WsExNoActivate
                           | WsExToolWindow
                           | WsExNoRedirectionBitmap;
            uint style = WsPopup | (_visibleRequested ? WsVisible : 0u);

            int x = (int)_activeBoundsPx.MinX;
            int y = (int)_activeBoundsPx.MinY;
            int w = Math.Max(1, (int)_activeBoundsPx.Width);
            int h = Math.Max(1, (int)_activeBoundsPx.Height);

            _hwnd = CreateWindowExW(exStyle, clsPtr, clsPtr, style, x, y, w, h, 0, 0, hInstance, 0);
            if (_hwnd == 0)
            {
                return false;
            }

            _ = SetWindowPos(_hwnd, new nint(-1), x, y, w, h, SwpNoActivate | (_visibleRequested ? SwpShowWindow : 0u));
            return true;
        }
    }

    private void DestroyOverlayWindow()
    {
        if (_hwnd != 0)
        {
            _ = DestroyWindow(_hwnd);
            _hwnd = 0;
        }
        if (_classAtom != 0)
        {
            fixed (char* clsPtr = _className)
            {
                _ = UnregisterClassW(clsPtr, GetModuleHandleW(null));
            }
            _classAtom = 0;
        }
    }

    private void ApplyPendingResizeIfNeeded()
    {
        ScreenRect next;
        lock (_boundsLock)
        {
            if (!_boundsDirty)
            {
                return;
            }
            _boundsDirty = false;
            next = _targetBoundsPx;
        }

        if (_hwnd == 0 || next.IsEmpty)
        {
            return;
        }

        _activeBoundsPx = next;
        int x = (int)next.MinX;
        int y = (int)next.MinY;
        int w = Math.Max(1, (int)next.Width);
        int h = Math.Max(1, (int)next.Height);
        _ = SetWindowPos(_hwnd, 0, x, y, w, h, SwpNoActivate | SwpNoZOrder);

        if (_swapChain != 0 && (_swapWidth != w || _swapHeight != h))
        {
            ReleaseSwapChainTarget();
            int hr = SwapChainResizeBuffers(_swapChain, 2, (uint)w, (uint)h, DxgiFormatB8G8R8A8Unorm, 0);
            if (hr >= 0)
            {
                _swapWidth = w;
                _swapHeight = h;
                _ = BindSwapChainTargetBitmap();
            }
            else
            {
                ReleaseGraphics();
                _ = InitializeGraphics();
            }
        }
    }

    private bool InitializeGraphics()
    {
        ReleaseGraphics();
        if (_hwnd == 0)
        {
            return false;
        }

        int d3dHr = DxgiDesktopFallback.CreateD3D11Device(out _d3dDevice, out _d3dContext);
        if (d3dHr < 0 || _d3dDevice == 0)
        {
            return false;
        }

        Guid dxgiDevIid = IidIDXGIDevice;
        nint dxgiDevice = 0;
        if (DxgiDesktopFallback.QueryInterface(_d3dDevice, &dxgiDevIid, &dxgiDevice) < 0 || dxgiDevice == 0)
        {
            ReleaseGraphics();
            return false;
        }

        try
        {
            nint adapter = 0;
            // IDXGIDevice::GetAdapter = slot 7
            if (((delegate* unmanaged[Stdcall]<nint, nint*, int>)(*(void***)dxgiDevice)[7])(dxgiDevice, &adapter) >= 0 && adapter != 0)
            {
                try
                {
                    // Cache all DXGI outputs with their HMONITOR for per-monitor WaitForVBlank pacing.
                    for (uint outputIndex = 0; outputIndex < 16; outputIndex++)
                    {
                        nint output = 0;
                        // IDXGIAdapter::EnumOutputs = slot 7
                        if (((delegate* unmanaged[Stdcall]<nint, uint, nint*, int>)(*(void***)adapter)[7])(adapter, outputIndex, &output) < 0 || output == 0)
                        {
                            break;
                        }

                        nint hMon = 0;
                        DXGI_OUTPUT_DESC outDesc = default;
                        // IDXGIOutput::GetDesc = slot 7
                        if (((delegate* unmanaged[Stdcall]<nint, DXGI_OUTPUT_DESC*, int>)(*(void***)output)[7])(output, &outDesc) >= 0)
                        {
                            hMon = outDesc.Monitor;
                        }
                        _dxgiOutputs.Add(new OutputEntry(hMon, output));
                    }

                    Guid factory2Iid = IidIDXGIFactory2;
                    nint dxgiFactory = 0;
                    // IDXGIObject::GetParent = slot 6
                    if (((delegate* unmanaged[Stdcall]<nint, Guid*, nint*, int>)(*(void***)adapter)[6])(adapter, &factory2Iid, &dxgiFactory) >= 0 && dxgiFactory != 0)
                    {
                        try
                        {
                            _swapWidth = Math.Max(1, (int)_activeBoundsPx.Width);
                            _swapHeight = Math.Max(1, (int)_activeBoundsPx.Height);
                            var desc = new DXGI_SWAP_CHAIN_DESC1
                            {
                                Width = (uint)_swapWidth,
                                Height = (uint)_swapHeight,
                                Format = DxgiFormatB8G8R8A8Unorm,
                                Stereo = 0,
                                SampleCount = 1,
                                SampleQuality = 0,
                                BufferUsage = DxgiUsageRenderTargetOutput,
                                BufferCount = 2,
                                Scaling = DxgiScalingStretch,
                                SwapEffect = DxgiSwapEffectFlipSequential,
                                AlphaMode = D2D1AlphaModePremultiplied,
                                Flags = 0,
                            };
                            nint swapChain = 0;
                            // IDXGIFactory2::CreateSwapChainForComposition = slot 24
                            if (((delegate* unmanaged[Stdcall]<nint, nint, DXGI_SWAP_CHAIN_DESC1*, nint, nint*, int>)(*(void***)dxgiFactory)[24])(
                                    dxgiFactory, _d3dDevice, &desc, 0, &swapChain) < 0)
                            {
                                ReleaseGraphics();
                                return false;
                            }
                            _swapChain = swapChain;
                        }
                        finally
                        {
                            DxgiDesktopFallback.Release(dxgiFactory);
                        }
                    }
                }
                finally
                {
                    DxgiDesktopFallback.Release(adapter);
                }
            }

            if (_swapChain == 0)
            {
                ReleaseGraphics();
                return false;
            }

            // Direct2D 1.1 factory -> device -> device context
            Guid d2dIid = IidID2D1Factory1;
            var opts = new D2D1_FACTORY_OPTIONS { DebugLevel = 0 };
            nint d2dFactory = 0;
            if (D2D1CreateFactory(D2D1FactoryTypeSingleThreaded, &d2dIid, &opts, &d2dFactory) < 0 || d2dFactory == 0)
            {
                ReleaseGraphics();
                return false;
            }
            _d2dFactory = d2dFactory;

            // ID2D1Factory1::CreateDevice = slot 17
            nint d2dDevice = 0;
            if (((delegate* unmanaged[Stdcall]<nint, nint, nint*, int>)(*(void***)_d2dFactory)[17])(_d2dFactory, dxgiDevice, &d2dDevice) < 0 || d2dDevice == 0)
            {
                ReleaseGraphics();
                return false;
            }
            _d2dDevice = d2dDevice;

            // ID2D1Device::CreateDeviceContext = slot 4
            nint d2dContext = 0;
            if (((delegate* unmanaged[Stdcall]<nint, uint, nint*, int>)(*(void***)_d2dDevice)[4])(_d2dDevice, D2D1DeviceContextOptionsNone, &d2dContext) < 0 || d2dContext == 0)
            {
                ReleaseGraphics();
                return false;
            }
            _d2dContext = d2dContext;

            Guid dwIid = IidIDWriteFactory;
            nint dwriteFactory = 0;
            _ = DWriteCreateFactory(DWriteFactoryTypeShared, &dwIid, &dwriteFactory);
            _dwriteFactory = dwriteFactory;

            if (!BindSwapChainTargetBitmap())
            {
                ReleaseGraphics();
                return false;
            }

            // DirectComposition device -> target -> visual bound to swap chain
            Guid dcompIid = IidIDCompositionDevice;
            nint dcompDevice = 0;
            if (DCompositionCreateDevice(dxgiDevice, &dcompIid, &dcompDevice) < 0 || dcompDevice == 0)
            {
                ReleaseGraphics();
                return false;
            }
            _dcompDevice = dcompDevice;

            // IDCompositionDevice: 6 CreateTargetForHwnd, 7 CreateVisual
            nint dcompTarget = 0;
            if (((delegate* unmanaged[Stdcall]<nint, nint, int, nint*, int>)(*(void***)_dcompDevice)[6])(_dcompDevice, _hwnd, 1, &dcompTarget) < 0 || dcompTarget == 0)
            {
                ReleaseGraphics();
                return false;
            }
            _dcompTarget = dcompTarget;

            nint dcompVisual = 0;
            if (((delegate* unmanaged[Stdcall]<nint, nint*, int>)(*(void***)_dcompDevice)[7])(_dcompDevice, &dcompVisual) < 0 || dcompVisual == 0)
            {
                ReleaseGraphics();
                return false;
            }
            _dcompVisual = dcompVisual;

            // IDCompositionVisual::SetContent = slot 15, IDCompositionTarget::SetRoot = slot 3
            if (((delegate* unmanaged[Stdcall]<nint, nint, int>)(*(void***)_dcompVisual)[15])(_dcompVisual, _swapChain) < 0
                || ((delegate* unmanaged[Stdcall]<nint, nint, int>)(*(void***)_dcompTarget)[3])(_dcompTarget, _dcompVisual) < 0
                || DCompCommit(_dcompDevice) < 0)
            {
                ReleaseGraphics();
                return false;
            }

            _renderer.EnsureDeviceResources(_d2dFactory, _d2dContext, _dwriteFactory);
            return true;
        }
        finally
        {
            DxgiDesktopFallback.Release(dxgiDevice);
        }
    }

    private bool BindSwapChainTargetBitmap()
    {
        if (_swapChain == 0 || _d2dContext == 0)
        {
            return false;
        }

        Guid surfaceIid = IidIDXGISurface;
        nint backBuffer = 0;
        // IDXGISwapChain::GetBuffer = slot 9
        if (((delegate* unmanaged[Stdcall]<nint, uint, Guid*, nint*, int>)(*(void***)_swapChain)[9])(
                _swapChain, 0, &surfaceIid, &backBuffer) < 0 || backBuffer == 0)
        {
            return false;
        }

        try
        {
            var props = new D2D1_BITMAP_PROPERTIES1
            {
                DxgiFormat = DxgiFormatB8G8R8A8Unorm,
                AlphaMode = D2D1AlphaModePremultiplied,
                DpiX = 96f,
                DpiY = 96f,
                BitmapOptions = D2D1BitmapOptionsTarget | D2D1BitmapOptionsCannotDraw,
                ColorContext = 0,
            };

            // ID2D1DeviceContext::CreateBitmapFromDxgiSurface = slot 62
            nint targetBitmap = 0;
            int hr = ((delegate* unmanaged[Stdcall]<nint, nint, D2D1_BITMAP_PROPERTIES1*, nint*, int>)(*(void***)_d2dContext)[62])(
                _d2dContext, backBuffer, &props, &targetBitmap);
            _targetBitmap = targetBitmap;
            return hr >= 0 && _targetBitmap != 0;
        }
        finally
        {
            DxgiDesktopFallback.Release(backBuffer);
        }
    }

    private void ReleaseSwapChainTarget()
    {
        if (_d2dContext != 0)
        {
            SetTarget(_d2dContext, 0);
        }
        if (_targetBitmap != 0)
        {
            DxgiDesktopFallback.Release(_targetBitmap);
            _targetBitmap = 0;
        }
    }

    private void ReleaseGraphics()
    {
        _renderer.ReleaseDeviceResources();
        ReleaseSwapChainTarget();

        if (_dcompVisual != 0) { DxgiDesktopFallback.Release(_dcompVisual); _dcompVisual = 0; }
        if (_dcompTarget != 0) { DxgiDesktopFallback.Release(_dcompTarget); _dcompTarget = 0; }
        if (_dcompDevice != 0) { DxgiDesktopFallback.Release(_dcompDevice); _dcompDevice = 0; }
        if (_swapChain != 0) { DxgiDesktopFallback.Release(_swapChain); _swapChain = 0; }
        if (_dwriteFactory != 0) { DxgiDesktopFallback.Release(_dwriteFactory); _dwriteFactory = 0; }
        if (_d2dContext != 0) { DxgiDesktopFallback.Release(_d2dContext); _d2dContext = 0; }
        if (_d2dDevice != 0) { DxgiDesktopFallback.Release(_d2dDevice); _d2dDevice = 0; }
        if (_d2dFactory != 0) { DxgiDesktopFallback.Release(_d2dFactory); _d2dFactory = 0; }
        for (int i = 0; i < _dxgiOutputs.Count; i++)
        {
            if (_dxgiOutputs[i].Output != 0)
            {
                DxgiDesktopFallback.Release(_dxgiOutputs[i].Output);
            }
        }
        _dxgiOutputs.Clear();
        if (_d3dContext != 0) { DxgiDesktopFallback.Release(_d3dContext); _d3dContext = 0; }
        if (_d3dDevice != 0) { DxgiDesktopFallback.Release(_d3dDevice); _d3dDevice = 0; }
    }

    private void PumpMessages()
    {
        MSG msg = default;
        while (PeekMessageW(&msg, 0, 0, 0, PmRemove) != 0)
        {
            if (msg.Message == WmQuit)
            {
                _stopRequested = true;
                return;
            }
            _ = TranslateMessage(&msg);
            _ = DispatchMessageW(&msg);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    private static nint OverlayWndProc(nint hwnd, uint msg, nuint wParam, nint lParam) => msg switch
    {
        WmNcHitTest => HtTransparent,
        WmMouseActivate => MaNoActivate,
        WmEraseBkgnd => 1,
        _ => DefWindowProcW(hwnd, msg, wParam, lParam),
    };

    private static void SetDpi(nint ctx, float dpiX, float dpiY) =>
        ((delegate* unmanaged[Stdcall]<nint, float, float, void>)(*(void***)ctx)[51])(ctx, dpiX, dpiY);

    private static void SetTarget(nint ctx, nint image) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, void>)(*(void***)ctx)[74])(ctx, image);

    private static void BeginDraw(nint ctx) =>
        ((delegate* unmanaged[Stdcall]<nint, void>)(*(void***)ctx)[48])(ctx);

    private static void Clear(nint ctx, AnnotationRenderer.D2D1_COLOR_F color) =>
        ((delegate* unmanaged[Stdcall]<nint, AnnotationRenderer.D2D1_COLOR_F*, void>)(*(void***)ctx)[47])(ctx, &color);

    private static int EndDraw(nint ctx)
    {
        ulong tag1 = 0;
        ulong tag2 = 0;
        return ((delegate* unmanaged[Stdcall]<nint, ulong*, ulong*, int>)(*(void***)ctx)[49])(ctx, &tag1, &tag2);
    }

    private static int SwapChainPresent(nint swapChain, uint syncInterval, uint flags) =>
        ((delegate* unmanaged[Stdcall]<nint, uint, uint, int>)(*(void***)swapChain)[8])(swapChain, syncInterval, flags);

    private static int SwapChainResizeBuffers(nint swapChain, uint bufferCount, uint width, uint height, uint format, uint flags) =>
        ((delegate* unmanaged[Stdcall]<nint, uint, uint, uint, uint, uint, int>)(*(void***)swapChain)[13])(
            swapChain, bufferCount, width, height, format, flags);

    private static int DCompCommit(nint dcompDevice) =>
        ((delegate* unmanaged[Stdcall]<nint, int>)(*(void***)dcompDevice)[3])(dcompDevice);

    /// <inheritdoc />
    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        _stopRequested = true;
        SignalWake();

        bool renderThreadExited = true;
        if (_renderThread is not null && _renderThread != Thread.CurrentThread)
        {
            renderThreadExited = _renderThread.Join(TimeSpan.FromSeconds(2));
        }

        if (renderThreadExited)
        {
            _renderer.Dispose();
            _readyEvent.Dispose();
            if (_wakeEventHandle != 0)
            {
                _ = CloseHandle(_wakeEventHandle);
            }
        }
        else
        {
            _log.Write(
                LogLevel.Warning,
                nameof(Direct2DOverlayHost),
                "Overlay render thread did not exit within 2s; deferring wake event and renderer disposal.");
        }
        GC.SuppressFinalize(this);
    }

    private readonly record struct OutputEntry(nint HMonitor, nint Output);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DXGI_OUTPUT_DESC
    {
        public fixed char DeviceName[32];
        public DisplayMetrics.RECT DesktopCoordinates;
        public int AttachedToDesktop;
        public uint Rotation;
        public nint Monitor;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WNDCLASSEXW
    {
        public uint CbSize;
        public uint Style;
        public delegate* unmanaged[Stdcall]<nint, uint, nuint, nint, nint> LpfnWndProc;
        public int CbClsExtra;
        public int CbWndExtra;
        public nint HInstance;
        public nint HIcon;
        public nint HCursor;
        public nint HbrBackground;
        public char* LpszMenuName;
        public char* LpszClassName;
        public nint HIconSm;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MSG
    {
        public nint HWnd;
        public uint Message;
        public nuint WParam;
        public nint LParam;
        public uint Time;
        public DisplayMetrics.POINT Pt;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DXGI_SWAP_CHAIN_DESC1
    {
        public uint Width;
        public uint Height;
        public uint Format;
        public int Stereo;
        public uint SampleCount;
        public uint SampleQuality;
        public uint BufferUsage;
        public uint BufferCount;
        public uint Scaling;
        public uint SwapEffect;
        public uint AlphaMode;
        public uint Flags;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct D2D1_FACTORY_OPTIONS
    {
        public uint DebugLevel;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct D2D1_BITMAP_PROPERTIES1
    {
        public uint DxgiFormat;
        public uint AlphaMode;
        public float DpiX;
        public float DpiY;
        public uint BitmapOptions;
        public nint ColorContext;
    }

    [LibraryImport("kernel32.dll")]
    private static partial nint GetModuleHandleW(char* lpModuleName);

    [LibraryImport("kernel32.dll")]
    private static partial nint CreateEventW(nint lpEventAttributes, int bManualReset, int bInitialState, nint lpName);

    [LibraryImport("kernel32.dll")]
    private static partial int SetEvent(nint hEvent);

    [LibraryImport("kernel32.dll")]
    private static partial int CloseHandle(nint hObject);

    [LibraryImport("user32.dll", SetLastError = true)]
    private static partial ushort RegisterClassExW(WNDCLASSEXW* lpwcx);

    [LibraryImport("user32.dll")]
    private static partial int UnregisterClassW(char* lpClassName, nint hInstance);

    [LibraryImport("user32.dll", SetLastError = true)]
    private static partial nint CreateWindowExW(
        uint dwExStyle,
        char* lpClassName,
        char* lpWindowName,
        uint dwStyle,
        int x,
        int y,
        int nWidth,
        int nHeight,
        nint hWndParent,
        nint hMenu,
        nint hInstance,
        nint lpParam);

    [LibraryImport("user32.dll")]
    private static partial int DestroyWindow(nint hWnd);

    [LibraryImport("user32.dll")]
    private static partial int ShowWindow(nint hWnd, int nCmdShow);

    [LibraryImport("user32.dll")]
    private static partial int SetWindowPos(nint hWnd, nint hWndInsertAfter, int x, int y, int cx, int cy, uint uFlags);

    [LibraryImport("user32.dll")]
    private static partial nint DefWindowProcW(nint hWnd, uint msg, nuint wParam, nint lParam);

    [LibraryImport("user32.dll")]
    private static partial int PeekMessageW(MSG* lpMsg, nint hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);

    [LibraryImport("user32.dll")]
    private static partial int TranslateMessage(MSG* lpMsg);

    [LibraryImport("user32.dll")]
    private static partial nint DispatchMessageW(MSG* lpMsg);

    [LibraryImport("user32.dll")]
    private static partial uint MsgWaitForMultipleObjects(uint nCount, nint* pHandles, int fWaitAll, uint dwMilliseconds, uint dwWakeMask);

    [LibraryImport("d2d1.dll")]
    private static partial int D2D1CreateFactory(uint factoryType, Guid* riid, D2D1_FACTORY_OPTIONS* factoryOptions, nint* ppIFactory);

    [LibraryImport("dcomp.dll")]
    private static partial int DCompositionCreateDevice(nint dxgiDevice, Guid* iid, nint* dcompositionDevice);

    [LibraryImport("dwrite.dll")]
    private static partial int DWriteCreateFactory(uint factoryType, Guid* iid, nint* factory);
}
