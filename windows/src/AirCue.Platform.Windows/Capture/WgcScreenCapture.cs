using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Runtime.Versioning;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using Windows.Foundation.Metadata;
using Windows.Graphics.Capture;
using Windows.Graphics.DirectX;
using Windows.Graphics.DirectX.Direct3D11;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;
using WinRT;

namespace AirCue.Platform.Windows.Capture;

/// <summary>
/// Monitor-level screen capture implementing <see cref="IScreenCapture"/> using
/// Windows Graphics Capture <c>CreateForMonitor</c> (never <c>CreateForWindow</c>, so child popups,
/// context menus, and IME candidates are preserved) with automatic DXGI Desktop Duplication fallback.
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public sealed partial class WgcScreenCapture : IScreenCapture, IDisposable
{
    private const int SampleLumaWidth = 320;
    private const int SampleLumaHeight = 200;
    private const long MinExactProbeIntervalNs = 33_000_000L;

    private static readonly Guid IidIGraphicsCaptureItemInterop = new("3628E81B-3CAC-4C60-B7F4-23CE0E0C3356");
    private static readonly Guid IidIGraphicsCaptureItem = new("79C3F95B-31F7-4EC2-A464-632EF5D30760");
    private static readonly Guid IidIDirect3DDxgiInterfaceAccess = new("A9B3D012-3DF2-4EE3-B8D1-8695F457D3C1");
    private static readonly Guid IidID3D11Texture2D = new("6f15aaf2-d208-4e89-9ab4-489535d34f9c");
    private static readonly Guid IidIDXGIDevice = new("54ec77fa-1377-44e6-8c32-88fd5f44c84c");

    private readonly SemaphoreSlim _captureGate = new(1, 1);
    private readonly DxgiDesktopFallback _dxgiFallback;
    private readonly ScreenSharingHeuristic _sharingHeuristic;
    private readonly INanoClock _clock;
    private readonly ILogSink _log;
    private readonly Func<byte[], int, int, int?, byte[]>? _externalJpegEncoder;

    private nint _d3dDevice;
    private nint _d3dContext;
    private nint _stagingTexture;
    private int _stagingWidth;
    private int _stagingHeight;
    private uint _stagingFormat;
    private IDirect3DDevice? _winrtDevice;
    private long _lastProbeCompletedNs;
    private bool _disposed;

    /// <summary>Initializes a new monitor-level screen capture service.</summary>
    public WgcScreenCapture(
        INanoClock? clock = null,
        ILogSink? log = null,
        ScreenSharingHeuristic? sharingHeuristic = null,
        Func<byte[], int, int, int?, byte[]>? jpegEncoder = null)
    {
        _clock = clock ?? SystemNanoClock.Shared;
        _log = log ?? NullLogSink.Instance;
        _sharingHeuristic = sharingHeuristic ?? new ScreenSharingHeuristic();
        _dxgiFallback = new DxgiDesktopFallback(_log);
        _externalJpegEncoder = jpegEncoder;
    }

    /// <inheritdoc />
    public bool SupportsMonitorCapture => GraphicsCaptureSession.IsSupported();

    /// <inheritdoc />
    public Task<VirtualDesktopGeometry> GetVirtualDesktopAsync(CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        return Task.FromResult(DisplayMetrics.GetVirtualDesktop());
    }

    /// <inheritdoc />
    public async Task<PictureFrame> CaptureMonitorAsync(
        string monitorId,
        int? maxDimension = null,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ct.ThrowIfCancellationRequested();

        var desktop = DisplayMetrics.GetVirtualDesktop();
        var monitor = desktop.Monitors.FirstOrDefault(m =>
                          string.Equals(m.MonitorId, monitorId, StringComparison.OrdinalIgnoreCase))
                      ?? desktop.Primary;
        if (monitor is null)
        {
            return EmptyProtectedFrame(_clock.NowUptimeNs);
        }

        var buffer = await CaptureMonitorOrCropAsync(monitor.MonitorId, monitor.BoundsPx, cropRegionVirtualPx: null, ct)
            .ConfigureAwait(false);
        return BuildPictureFrame(buffer, maxDimension);
    }

    /// <inheritdoc />
    public async Task<PictureFrame> CaptureRegionAsync(
        ScreenRect regionPx,
        bool nativeOneToOne = true,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ct.ThrowIfCancellationRequested();

        var desktop = DisplayMetrics.GetVirtualDesktop();
        var clamped = DisplayMetrics.ClampRegionToVirtualDesktop(regionPx, desktop);
        if (clamped.IsEmpty)
        {
            return EmptyProtectedFrame(_clock.NowUptimeNs);
        }

        var monitor = desktop.MonitorAt(clamped.Center) ?? desktop.Primary;
        if (monitor is null)
        {
            return EmptyProtectedFrame(_clock.NowUptimeNs);
        }

        var buffer = await CaptureMonitorOrCropAsync(monitor.MonitorId, monitor.BoundsPx, clamped, ct)
            .ConfigureAwait(false);
        int? maxDim = nativeOneToOne ? null : 1600;
        return BuildPictureFrame(buffer, maxDim);
    }

    /// <inheritdoc />
    public async Task<PictureFrame> CaptureWindowAsync(
        WindowSnapshot window,
        int? maxDimension = null,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(window);
        ObjectDisposedException.ThrowIf(_disposed, this);
        ct.ThrowIfCancellationRequested();

        if (window.IsSecureDesktop || window.IsCloaked || WindowEnumerator.IsWindowCloaked((nint)window.WindowHandle))
        {
            return EmptyProtectedFrame(_clock.NowUptimeNs);
        }

        ScreenRect bounds = WindowEnumerator.GetExtendedFrameBounds((nint)window.WindowHandle);
        if (bounds.IsEmpty)
        {
            bounds = window.EffectiveBoundsPx;
        }

        if (bounds.IsEmpty)
        {
            return EmptyProtectedFrame(_clock.NowUptimeNs);
        }

        var desktop = DisplayMetrics.GetVirtualDesktop();
        var clamped = DisplayMetrics.ClampRegionToVirtualDesktop(bounds, desktop);
        if (clamped.IsEmpty)
        {
            return EmptyProtectedFrame(_clock.NowUptimeNs);
        }

        var monitor = (!string.IsNullOrEmpty(window.MonitorId)
                          ? desktop.Monitors.FirstOrDefault(m =>
                              string.Equals(m.MonitorId, window.MonitorId, StringComparison.OrdinalIgnoreCase))
                          : null)
                      ?? desktop.MonitorAt(clamped.Center)
                      ?? desktop.Primary;
        if (monitor is null)
        {
            return EmptyProtectedFrame(_clock.NowUptimeNs);
        }

        // Capture via monitor-level WGC CreateForMonitor (never CreateForWindow) and crop 1:1
        // so child popups, context menus, and IME candidate windows remain visible.
        var buffer = await CaptureMonitorOrCropAsync(monitor.MonitorId, monitor.BoundsPx, clamped, ct)
            .ConfigureAwait(false);
        return BuildPictureFrame(buffer, maxDimension);
    }

    /// <inheritdoc />
    public async Task<TimelineProbeFrame?> CaptureExactSizeProbeAsync(
        WindowSnapshot window,
        ScreenSize exactSize,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(window);
        ObjectDisposedException.ThrowIf(_disposed, this);
        ct.ThrowIfCancellationRequested();

        if (!exactSize.IsValid
            || window.IsSecureDesktop
            || window.IsCloaked
            || window.IsSelfProcess
            || WindowEnumerator.IsWindowCloaked((nint)window.WindowHandle))
        {
            return null;
        }

        int targetW = Math.Max(2, (int)Math.Round(exactSize.Width, MidpointRounding.AwayFromZero));
        int targetH = Math.Max(2, (int)Math.Round(exactSize.Height, MidpointRounding.AwayFromZero));

        var desktop = DisplayMetrics.GetVirtualDesktop();
        ScreenRect? cropRegion = null;
        ScreenRect fallbackBounds;
        ScreenGeometry? monitor;

        if (window.IsDesktop)
        {
            monitor = (!string.IsNullOrEmpty(window.MonitorId)
                          ? desktop.Monitors.FirstOrDefault(m =>
                              string.Equals(m.MonitorId, window.MonitorId, StringComparison.OrdinalIgnoreCase))
                          : null)
                      ?? desktop.Primary;
            if (monitor is null || monitor.BoundsPx.IsEmpty)
            {
                return null;
            }
            fallbackBounds = monitor.BoundsPx;
        }
        else
        {
            ScreenRect bounds = WindowEnumerator.GetExtendedFrameBounds((nint)window.WindowHandle);
            if (bounds.IsEmpty)
            {
                bounds = window.EffectiveBoundsPx;
            }
            if (bounds.IsEmpty)
            {
                return null;
            }

            ScreenRect clamped = DisplayMetrics.ClampRegionToVirtualDesktop(bounds, desktop);
            if (clamped.IsEmpty)
            {
                return null;
            }

            monitor = (!string.IsNullOrEmpty(window.MonitorId)
                          ? desktop.Monitors.FirstOrDefault(m =>
                              string.Equals(m.MonitorId, window.MonitorId, StringComparison.OrdinalIgnoreCase))
                          : null)
                      ?? desktop.MonitorAt(clamped.Center)
                      ?? desktop.Primary;
            if (monitor is null || monitor.BoundsPx.IsEmpty)
            {
                return null;
            }

            cropRegion = clamped;
            fallbackBounds = clamped;
        }

        try
        {
            CapturedBgraBuffer buffer;
            await _captureGate.WaitAsync(ct).ConfigureAwait(false);
            try
            {
                long lastNs = Volatile.Read(ref _lastProbeCompletedNs);
                long nowBeforeNs = _clock.NowUptimeNs;
                long elapsedNs = nowBeforeNs - lastNs;
                if (lastNs != 0 && elapsedNs >= 0 && elapsedNs < MinExactProbeIntervalNs)
                {
                    long waitTicks = (MinExactProbeIntervalNs - elapsedNs) / 100L;
                    if (waitTicks > 0)
                    {
                        await _clock.DelayAsync(TimeSpan.FromTicks(waitTicks), ct).ConfigureAwait(false);
                    }
                }

                // Zero persistent background sessions: open capture strictly on demand for this probe.
                buffer = await CaptureMonitorOrCropUnlockedAsync(monitor.MonitorId, monitor.BoundsPx, cropRegion, ct)
                    .ConfigureAwait(false);
            }
            finally
            {
                Volatile.Write(ref _lastProbeCompletedNs, _clock.NowUptimeNs);
                _captureGate.Release();
            }

            if (buffer.IsBlankOrProtected || buffer.BgraPixels.Length == 0 || buffer.Width <= 0 || buffer.Height <= 0)
            {
                return null;
            }

            byte[] pixels = (buffer.Width == targetW && buffer.Height == targetH)
                ? buffer.BgraPixels
                : ResampleBgraBilinear(buffer.BgraPixels, buffer.Width, buffer.Height, targetW, targetH);

            byte[] sampleLuma = ComputeLumaSample(pixels, targetW, targetH, SampleLumaWidth, SampleLumaHeight);
            if (!PictureFrame.HasContent(sampleLuma))
            {
                return null;
            }

            long capturedNs = _clock.NowUptimeNs;
            ScreenRect frameBoundsPx = !buffer.SourceBoundsPx.IsEmpty ? buffer.SourceBoundsPx : fallbackBounds;
            var frame = new PictureFrame(
                width: targetW,
                height: targetH,
                sampleLuma: sampleLuma,
                pixelData: pixels,
                pixelFormat: "BGRA8",
                capturedUptimeNs: capturedNs,
                isBlankOrProtected: false);
            return new TimelineProbeFrame(frame, frameBoundsPx);
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (COMException ex)
        {
            _log.Write(LogLevel.Warning, nameof(WgcScreenCapture), $"Exact-size probe COM failure (0x{ex.HResult:X8}).", ex);
            return null;
        }
        catch (UnauthorizedAccessException ex)
        {
            _log.Write(LogLevel.Warning, nameof(WgcScreenCapture), "Exact-size probe unauthorized; failing closed.", ex);
            return null;
        }
        catch (InvalidOperationException ex)
        {
            _log.Write(LogLevel.Warning, nameof(WgcScreenCapture), $"Exact-size probe failed: {ex.Message}", ex);
            return null;
        }
    }

    /// <inheritdoc />
    public Task<bool> IsScreenSharingActiveAsync(CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        return Task.FromResult(_sharingHeuristic.IsScreenSharingActive());
    }

    private async Task<CapturedBgraBuffer> CaptureMonitorOrCropAsync(
        string monitorId,
        ScreenRect monitorBoundsPx,
        ScreenRect? cropRegionVirtualPx,
        CancellationToken ct)
    {
        await _captureGate.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            return await CaptureMonitorOrCropUnlockedAsync(monitorId, monitorBoundsPx, cropRegionVirtualPx, ct)
                .ConfigureAwait(false);
        }
        finally
        {
            _captureGate.Release();
        }
    }

    private async Task<CapturedBgraBuffer> CaptureMonitorOrCropUnlockedAsync(
        string monitorId,
        ScreenRect monitorBoundsPx,
        ScreenRect? cropRegionVirtualPx,
        CancellationToken ct)
    {
        if (SupportsMonitorCapture)
        {
            var wgc = await TryCaptureViaWgcAsync(monitorId, monitorBoundsPx, cropRegionVirtualPx, ct)
                .ConfigureAwait(false);
            if (wgc is not null && !wgc.IsBlankOrProtected && wgc.BgraPixels.Length > 0)
            {
                return wgc;
            }
        }

        return _dxgiFallback.CaptureMonitor(monitorId, cropRegionVirtualPx);
    }

    private async Task<CapturedBgraBuffer?> TryCaptureViaWgcAsync(
        string monitorId,
        ScreenRect monitorBoundsPx,
        ScreenRect? cropRegionVirtualPx,
        CancellationToken ct)
    {
        nint hMonitor = DisplayMetrics.GetMonitorHandleById(monitorId);
        if (hMonitor == 0)
        {
            return null;
        }

        if (!EnsureWgcDevice())
        {
            return null;
        }

        GraphicsCaptureItem? item = null;
        Direct3D11CaptureFramePool? framePool = null;
        GraphicsCaptureSession? session = null;
        try
        {
            item = CreateCaptureItemForMonitor(hMonitor);
            if (item is null || item.Size.Width <= 0 || item.Size.Height <= 0)
            {
                return null;
            }

            framePool = Direct3D11CaptureFramePool.CreateFreeThreaded(
                _winrtDevice!,
                DirectXPixelFormat.B8G8R8A8UIntNormalized,
                2,
                item.Size);

            var frameTcs = new TaskCompletionSource<Direct3D11CaptureFrame>(
                TaskCreationOptions.RunContinuationsAsynchronously);

            void OnFrameArrived(Direct3D11CaptureFramePool sender, object args)
            {
                var frame = sender.TryGetNextFrame();
                if (frame is null)
                {
                    return;
                }

                if (!frameTcs.TrySetResult(frame))
                {
                    frame.Dispose();
                }
            }

            framePool.FrameArrived += OnFrameArrived;
            try
            {
                session = framePool.CreateCaptureSession(item);
                session.IsCursorCaptureEnabled = false;
                if (OperatingSystem.IsWindowsVersionAtLeast(10, 0, 20348)
                    && ApiInformation.IsPropertyPresent("Windows.Graphics.Capture.GraphicsCaptureSession", "IsBorderRequired"))
                {
                    try
                    {
                        session.IsBorderRequired = false;
                    }
                    catch (UnauthorizedAccessException)
                    {
                        // Borderless capture is optional when OS policy denies permission.
                    }
                }

                session.StartCapture();

                using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                timeoutCts.CancelAfter(TimeSpan.FromMilliseconds(500));
                using var registration = timeoutCts.Token.Register(
                    static state => ((TaskCompletionSource<Direct3D11CaptureFrame>)state!).TrySetCanceled(),
                    frameTcs);

                using Direct3D11CaptureFrame capturedFrame = await frameTcs.Task.ConfigureAwait(false);
                return ExtractFrameBuffer(capturedFrame, monitorBoundsPx, cropRegionVirtualPx);
            }
            finally
            {
                framePool.FrameArrived -= OnFrameArrived;
            }
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            _log.Write(LogLevel.Warning, nameof(WgcScreenCapture), $"WGC capture timed out for monitor '{monitorId}'; falling back to DXGI.");
            return null;
        }
        catch (COMException ex)
        {
            _log.Write(LogLevel.Warning, nameof(WgcScreenCapture), $"WGC capture COM failure (0x{ex.HResult:X8}) for '{monitorId}'; falling back to DXGI.", ex);
            ResetWgcDevice();
            return null;
        }
        catch (UnauthorizedAccessException ex)
        {
            _log.Write(LogLevel.Warning, nameof(WgcScreenCapture), $"WGC capture unauthorized for '{monitorId}'; falling back to DXGI.", ex);
            return null;
        }
        finally
        {
            session?.Dispose();
            framePool?.Dispose();
            _ = item;
        }
    }

    private unsafe CapturedBgraBuffer ExtractFrameBuffer(
        Direct3D11CaptureFrame frame,
        ScreenRect monitorBoundsPx,
        ScreenRect? cropRegionVirtualPx)
    {
        IDirect3DSurface surface = frame.Surface;
        nint surfaceAbi = MarshalInterface<IDirect3DSurface>.FromManaged(surface);
        if (surfaceAbi == 0)
        {
            return new CapturedBgraBuffer([], 0, 0, monitorBoundsPx, true, "wgc");
        }

        try
        {
            Guid accessIid = IidIDirect3DDxgiInterfaceAccess;
            nint accessPtr = 0;
            int qiHr = DxgiDesktopFallback.QueryInterface(surfaceAbi, &accessIid, &accessPtr);
            if (qiHr < 0 || accessPtr == 0)
            {
                return new CapturedBgraBuffer([], 0, 0, monitorBoundsPx, true, "wgc");
            }

            try
            {
                Guid texIid = IidID3D11Texture2D;
                nint texturePtr = 0;
                int getHr = ((delegate* unmanaged[Stdcall]<nint, Guid*, nint*, int>)(*(void***)accessPtr)[3])(
                    accessPtr, &texIid, &texturePtr);
                if (getHr < 0 || texturePtr == 0)
                {
                    return new CapturedBgraBuffer([], 0, 0, monitorBoundsPx, true, "wgc");
                }

                try
                {
                    return DxgiDesktopFallback.CopyTextureToBuffer(
                        _d3dDevice,
                        _d3dContext,
                        texturePtr,
                        monitorBoundsPx,
                        cropRegionVirtualPx,
                        ref _stagingTexture,
                        ref _stagingWidth,
                        ref _stagingHeight,
                        ref _stagingFormat,
                        "wgc");
                }
                finally
                {
                    DxgiDesktopFallback.Release(texturePtr);
                }
            }
            finally
            {
                DxgiDesktopFallback.Release(accessPtr);
            }
        }
        finally
        {
            DxgiDesktopFallback.Release(surfaceAbi);
        }
    }

    private static unsafe GraphicsCaptureItem? CreateCaptureItemForMonitor(nint hMonitor)
    {
        const string className = "Windows.Graphics.Capture.GraphicsCaptureItem";
        nint hstring = 0;
        fixed (char* namePtr = className)
        {
            int strHr = WindowsCreateString(namePtr, (uint)className.Length, &hstring);
            if (strHr < 0 || hstring == 0)
            {
                return null;
            }
        }

        try
        {
            Guid interopIid = IidIGraphicsCaptureItemInterop;
            nint interopPtr = 0;
            int factoryHr = RoGetActivationFactory(hstring, &interopIid, &interopPtr);
            if (factoryHr < 0 || interopPtr == 0)
            {
                return null;
            }

            try
            {
                Guid itemIid = IidIGraphicsCaptureItem;
                nint itemPtr = 0;
                // IGraphicsCaptureItemInterop: 0..2 IUnknown, 3 CreateForWindow (FORBIDDEN), 4 CreateForMonitor
                int createHr = ((delegate* unmanaged[Stdcall]<nint, nint, Guid*, nint*, int>)(*(void***)interopPtr)[4])(
                    interopPtr, hMonitor, &itemIid, &itemPtr);
                if (createHr < 0 || itemPtr == 0)
                {
                    return null;
                }

                try
                {
                    return GraphicsCaptureItem.FromAbi(itemPtr);
                }
                finally
                {
                    DxgiDesktopFallback.Release(itemPtr);
                }
            }
            finally
            {
                DxgiDesktopFallback.Release(interopPtr);
            }
        }
        finally
        {
            _ = WindowsDeleteString(hstring);
        }
    }

    private unsafe bool EnsureWgcDevice()
    {
        if (_d3dDevice != 0 && _winrtDevice is not null)
        {
            return true;
        }

        ResetWgcDevice();
        int hr = DxgiDesktopFallback.CreateD3D11Device(out _d3dDevice, out _d3dContext);
        if (hr < 0 || _d3dDevice == 0)
        {
            return false;
        }

        Guid dxgiIid = IidIDXGIDevice;
        nint dxgiDevice = 0;
        int qiHr = DxgiDesktopFallback.QueryInterface(_d3dDevice, &dxgiIid, &dxgiDevice);
        if (qiHr < 0 || dxgiDevice == 0)
        {
            ResetWgcDevice();
            return false;
        }

        try
        {
            nint inspectable = 0;
            int wrapHr = CreateDirect3D11DeviceFromDXGIDevice(dxgiDevice, &inspectable);
            if (wrapHr < 0 || inspectable == 0)
            {
                ResetWgcDevice();
                return false;
            }

            try
            {
                _winrtDevice = MarshalInterface<IDirect3DDevice>.FromAbi(inspectable);
                return _winrtDevice is not null;
            }
            finally
            {
                DxgiDesktopFallback.Release(inspectable);
            }
        }
        finally
        {
            DxgiDesktopFallback.Release(dxgiDevice);
        }
    }

    private void ResetWgcDevice()
    {
        if (_stagingTexture != 0)
        {
            DxgiDesktopFallback.Release(_stagingTexture);
            _stagingTexture = 0;
            _stagingWidth = 0;
            _stagingHeight = 0;
            _stagingFormat = 0;
        }

        if (_winrtDevice is IDisposable disposable)
        {
            disposable.Dispose();
        }
        _winrtDevice = null;

        if (_d3dContext != 0)
        {
            DxgiDesktopFallback.Release(_d3dContext);
            _d3dContext = 0;
        }

        if (_d3dDevice != 0)
        {
            DxgiDesktopFallback.Release(_d3dDevice);
            _d3dDevice = 0;
        }
    }

    private PictureFrame BuildPictureFrame(CapturedBgraBuffer buffer, int? maxDimension)
    {
        long nowNs = _clock.NowUptimeNs;
        if (buffer.IsBlankOrProtected || buffer.BgraPixels.Length == 0 || buffer.Width <= 0 || buffer.Height <= 0)
        {
            return EmptyProtectedFrame(nowNs);
        }

        byte[] sampleLuma = ComputeLumaSample(buffer.BgraPixels, buffer.Width, buffer.Height, SampleLumaWidth, SampleLumaHeight);
        bool isBlank = !PictureFrame.HasContent(sampleLuma);

        byte[] pixels = buffer.BgraPixels;
        int outW = buffer.Width;
        int outH = buffer.Height;

        if (maxDimension is int maxDim && maxDim > 0 && Math.Max(outW, outH) > maxDim)
        {
            double ratio = (double)maxDim / Math.Max(outW, outH);
            int targetW = Math.Max(1, (int)Math.Round(outW * ratio, MidpointRounding.AwayFromZero));
            int targetH = Math.Max(1, (int)Math.Round(outH * ratio, MidpointRounding.AwayFromZero));
            pixels = ResampleBgraBilinear(pixels, outW, outH, targetW, targetH);
            outW = targetW;
            outH = targetH;
        }

        var encoder = _externalJpegEncoder;
        return new PictureFrame(
            width: outW,
            height: outH,
            sampleLuma: sampleLuma,
            pixelData: pixels,
            pixelFormat: "BGRA8",
            capturedUptimeNs: nowNs,
            isBlankOrProtected: isBlank,
            jpegEncoder: () => encoder is not null
                ? encoder(pixels, outW, outH, null)
                : EncodeBgraToJpegViaWic(pixels, outW, outH, 0.72));
    }

    private static PictureFrame EmptyProtectedFrame(long uptimeNs) =>
        new(0, 0, new byte[SampleLumaWidth * SampleLumaHeight], ReadOnlyMemory<byte>.Empty, "BGRA8", uptimeNs, isBlankOrProtected: true);

    private static byte[] ComputeLumaSample(byte[] bgra, int width, int height, int dstW, int dstH)
    {
        var luma = new byte[dstW * dstH];
        int srcStride = width * 4;
        for (int y = 0; y < dstH; y++)
        {
            int sy = Math.Min(height - 1, y * height / dstH);
            int rowOff = sy * srcStride;
            int dstOff = y * dstW;
            for (int x = 0; x < dstW; x++)
            {
                int sx = Math.Min(width - 1, x * width / dstW);
                int idx = rowOff + (sx * 4);
                byte b = bgra[idx];
                byte g = bgra[idx + 1];
                byte r = bgra[idx + 2];
                luma[dstOff + x] = (byte)((r * 77 + g * 150 + b * 29) >> 8);
            }
        }
        return luma;
    }

    private static byte[] ResampleBgraBilinear(byte[] src, int srcW, int srcH, int dstW, int dstH)
    {
        if (srcW <= 0 || srcH <= 0 || dstW <= 0 || dstH <= 0 || src.Length < srcW * srcH * 4)
        {
            return [];
        }

        byte[] dst = new byte[checked(dstW * dstH * 4)];
        float xScale = (srcW > 1 && dstW > 1) ? (float)(srcW - 1) / (dstW - 1) : 0f;
        float yScale = (srcH > 1 && dstH > 1) ? (float)(srcH - 1) / (dstH - 1) : 0f;

        for (int y = 0; y < dstH; y++)
        {
            float fy = y * yScale;
            int y0 = (int)fy;
            int y1 = Math.Min(srcH - 1, y0 + 1);
            float wy = fy - y0;
            float invWy = 1f - wy;

            for (int x = 0; x < dstW; x++)
            {
                float fx = x * xScale;
                int x0 = (int)fx;
                int x1 = Math.Min(srcW - 1, x0 + 1);
                float wx = fx - x0;
                float invWx = 1f - wx;

                int i00 = (y0 * srcW + x0) * 4;
                int i10 = (y0 * srcW + x1) * 4;
                int i01 = (y1 * srcW + x0) * 4;
                int i11 = (y1 * srcW + x1) * 4;
                int di = (y * dstW + x) * 4;

                for (int c = 0; c < 4; c++)
                {
                    float top = src[i00 + c] * invWx + src[i10 + c] * wx;
                    float bot = src[i01 + c] * invWx + src[i11 + c] * wx;
                    dst[di + c] = (byte)Math.Clamp((int)Math.Round(top * invWy + bot * wy), 0, 255);
                }
            }
        }

        return dst;
    }

    private static byte[] EncodeBgraToJpegViaWic(byte[] bgra, int width, int height, double quality)
    {
        using var softwareBitmap = SoftwareBitmap.CreateCopyFromBuffer(
            bgra.AsBuffer(),
            BitmapPixelFormat.Bgra8,
            width,
            height,
            BitmapAlphaMode.Premultiplied);
        using var stream = new InMemoryRandomAccessStream();
        var props = new BitmapPropertySet
        {
            { "ImageQuality", new BitmapTypedValue((float)Math.Clamp(quality, 0.1, 1.0), global::Windows.Foundation.PropertyType.Single) },
        };
        var encoder = BitmapEncoder.CreateAsync(BitmapEncoder.JpegEncoderId, stream, props).AsTask().GetAwaiter().GetResult();
        encoder.SetSoftwareBitmap(softwareBitmap);
        encoder.FlushAsync().AsTask().GetAwaiter().GetResult();

        int byteCount = checked((int)stream.Size);
        byte[] output = new byte[byteCount];
        stream.Seek(0);
        using var reader = new DataReader(stream);
        reader.LoadAsync((uint)byteCount).AsTask().GetAwaiter().GetResult();
        reader.ReadBytes(output);
        return output;
    }

    /// <inheritdoc />
    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        _disposed = true;
        _captureGate.Dispose();
        ResetWgcDevice();
        _dxgiFallback.Dispose();
        GC.SuppressFinalize(this);
    }

    [LibraryImport("d3d11.dll")]
    private static unsafe partial int CreateDirect3D11DeviceFromDXGIDevice(nint dxgiDevice, nint* graphicsDevice);

    [LibraryImport("combase.dll")]
    private static unsafe partial int WindowsCreateString(char* sourceString, uint length, nint* hstring);

    [LibraryImport("combase.dll")]
    private static partial int WindowsDeleteString(nint hstring);

    [LibraryImport("combase.dll")]
    private static unsafe partial int RoGetActivationFactory(nint activatableClassId, Guid* iid, nint* factory);
}
