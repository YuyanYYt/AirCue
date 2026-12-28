using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;

namespace AirCue.Platform.Windows.Capture;

/// <summary>
/// Captured BGRA8 raw pixel buffer returned by WGC or DXGI Desktop Duplication backends.
/// </summary>
public sealed record CapturedBgraBuffer(
    byte[] BgraPixels,
    int Width,
    int Height,
    ScreenRect SourceBoundsPx,
    bool IsBlankOrProtected,
    string Backend);

/// <summary>
/// DXGI Desktop Duplication (<c>IDXGIOutput1::DuplicateOutput</c>) fallback capture engine.
/// Used automatically when Windows Graphics Capture is unavailable, denied, or times out.
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public sealed unsafe partial class DxgiDesktopFallback : IDisposable
{
    private const uint D3DDriverTypeHardware = 1;
    private const uint D3DDriverTypeWarp = 5;
    private const uint D3D11CreateDeviceBgraSupport = 0x20;
    private const uint D3D11SdkVersion = 7;
    private const uint D3D11UsageStaging = 3;
    private const uint D3D11CpuAccessRead = 0x20000;
    private const uint D3D11MapRead = 1;

    private const int DxgiErrorWaitTimeout = unchecked((int)0x887A0027);
    private const int DxgiErrorAccessLost = unchecked((int)0x887A0026);
    private const int DxgiErrorDeviceRemoved = unchecked((int)0x887A0005);
    private const int DxgiErrorDeviceReset = unchecked((int)0x887A0007);
    private const int EAccessDenied = unchecked((int)0x80070005);

    private static readonly Guid IidID3D11Texture2D = new("6f15aaf2-d208-4e89-9ab4-489535d34f9c");
    private static readonly Guid IidIDXGIDevice = new("54ec77fa-1377-44e6-8c32-88fd5f44c84c");
    private static readonly Guid IidIDXGIOutput1 = new("00cddea8-939b-4b83-a340-a685226666cc");

    private readonly object _lock = new();
    private readonly ILogSink _log;
    private nint _d3dDevice;
    private nint _d3dContext;
    private nint _duplication;
    private nint _stagingTexture;
    private string _duplicatedMonitorId = string.Empty;
    private ScreenRect _duplicatedBoundsPx = ScreenRect.Empty;
    private int _stagingWidth;
    private int _stagingHeight;
    private uint _stagingFormat;
    private bool _disposed;

    /// <summary>Initializes a new DXGI Desktop Duplication fallback instance.</summary>
    public DxgiDesktopFallback(ILogSink? log = null)
    {
        _log = log ?? NullLogSink.Instance;
    }

    /// <summary>
    /// Captures a full monitor or an ROI within that monitor in native 1:1 BGRA8 pixels.
    /// Fails closed (<see cref="CapturedBgraBuffer.IsBlankOrProtected"/> = <c>true</c>) on access denial
    /// or blank/protected desktop states.
    /// </summary>
    public CapturedBgraBuffer CaptureMonitor(string monitorId, ScreenRect? cropRegionVirtualPx = null, uint timeoutMs = 250)
    {
        lock (_lock)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);

            for (int attempt = 0; attempt < 2; attempt++)
            {
                if (!EnsureSession(monitorId, out int initHr))
                {
                    return FailedBuffer(cropRegionVirtualPx ?? ScreenRect.Empty, initHr);
                }

                nint desktopResource = 0;
                DXGI_OUTDUPL_FRAME_INFO frameInfo = default;
                int hr = AcquireNextFrame(_duplication, timeoutMs, &frameInfo, &desktopResource);
                if (hr == DxgiErrorAccessLost || hr == DxgiErrorDeviceRemoved || hr == DxgiErrorDeviceReset)
                {
                    _log.Write(LogLevel.Information, nameof(DxgiDesktopFallback), $"DXGI duplication lost (0x{hr:X8}); recreating session.");
                    ResetSession(includeDevice: hr != DxgiErrorAccessLost);
                    continue;
                }

                if (hr == EAccessDenied)
                {
                    _log.Write(LogLevel.Warning, nameof(DxgiDesktopFallback), "DXGI AcquireNextFrame denied (secure desktop or protected content).");
                    return FailedBuffer(cropRegionVirtualPx ?? _duplicatedBoundsPx, hr);
                }

                if (hr == DxgiErrorWaitTimeout)
                {
                    // Static desktop with no damage since last frame: retry once with longer timeout on first pass.
                    if (attempt == 0)
                    {
                        timeoutMs = 500;
                        continue;
                    }
                    return FailedBuffer(cropRegionVirtualPx ?? _duplicatedBoundsPx, hr);
                }

                if (hr < 0 || desktopResource == 0)
                {
                    _log.Write(LogLevel.Warning, nameof(DxgiDesktopFallback), $"DXGI AcquireNextFrame failed with HRESULT 0x{hr:X8}.");
                    return FailedBuffer(cropRegionVirtualPx ?? _duplicatedBoundsPx, hr);
                }

                try
                {
                    Guid texIid = IidID3D11Texture2D;
                    nint sourceTexture = 0;
                    int qiHr = QueryInterface(desktopResource, &texIid, &sourceTexture);
                    if (qiHr < 0 || sourceTexture == 0)
                    {
                        return FailedBuffer(cropRegionVirtualPx ?? _duplicatedBoundsPx, qiHr);
                    }

                    try
                    {
                        return CopyTextureToBuffer(
                            _d3dDevice,
                            _d3dContext,
                            sourceTexture,
                            _duplicatedBoundsPx,
                            cropRegionVirtualPx,
                            ref _stagingTexture,
                            ref _stagingWidth,
                            ref _stagingHeight,
                            ref _stagingFormat,
                            "dxgi");
                    }
                    finally
                    {
                        Release(sourceTexture);
                    }
                }
                finally
                {
                    Release(desktopResource);
                    _ = ReleaseFrame(_duplication);
                }
            }

            return FailedBuffer(cropRegionVirtualPx ?? _duplicatedBoundsPx, DxgiErrorAccessLost);
        }
    }

    /// <summary>
    /// Copies an <c>ID3D11Texture2D</c> (or a pixel-aligned sub-box) to a CPU-readable staging texture
    /// and returns tightly packed BGRA8 bytes. Shared by both WGC and DXGI backends.
    /// </summary>
    internal static CapturedBgraBuffer CopyTextureToBuffer(
        nint d3dDevice,
        nint d3dContext,
        nint sourceTexture,
        ScreenRect sourceBoundsPx,
        ScreenRect? cropRegionVirtualPx,
        ref nint stagingTexture,
        ref int stagingWidth,
        ref int stagingHeight,
        ref uint stagingFormat,
        string backendName)
    {
        D3D11_TEXTURE2D_DESC srcDesc = default;
        GetTexture2DDesc(sourceTexture, &srcDesc);

        int texW = unchecked((int)srcDesc.Width);
        int texH = unchecked((int)srcDesc.Height);
        if (texW <= 0 || texH <= 0)
        {
            return new CapturedBgraBuffer([], 0, 0, sourceBoundsPx, true, backendName);
        }

        int cropX = 0;
        int cropY = 0;
        int cropW = texW;
        int cropH = texH;
        ScreenRect effectiveBounds = sourceBoundsPx;

        if (cropRegionVirtualPx is ScreenRect roi && !roi.IsEmpty && !sourceBoundsPx.IsEmpty)
        {
            var clipped = sourceBoundsPx.Intersect(roi.Integral());
            if (clipped.IsEmpty)
            {
                return new CapturedBgraBuffer([], 0, 0, ScreenRect.Empty, true, backendName);
            }

            cropX = Math.Clamp((int)Math.Floor(clipped.MinX - sourceBoundsPx.MinX), 0, texW - 1);
            cropY = Math.Clamp((int)Math.Floor(clipped.MinY - sourceBoundsPx.MinY), 0, texH - 1);
            cropW = Math.Clamp((int)Math.Ceiling(clipped.Width), 1, texW - cropX);
            cropH = Math.Clamp((int)Math.Ceiling(clipped.Height), 1, texH - cropY);
            effectiveBounds = new ScreenRect(
                sourceBoundsPx.MinX + cropX,
                sourceBoundsPx.MinY + cropY,
                cropW,
                cropH);
        }

        if (stagingTexture == 0 || stagingWidth != cropW || stagingHeight != cropH || stagingFormat != srcDesc.Format)
        {
            if (stagingTexture != 0)
            {
                Release(stagingTexture);
                stagingTexture = 0;
            }

            var stageDesc = new D3D11_TEXTURE2D_DESC
            {
                Width = (uint)cropW,
                Height = (uint)cropH,
                MipLevels = 1,
                ArraySize = 1,
                Format = srcDesc.Format,
                SampleDescCount = 1,
                SampleDescQuality = 0,
                Usage = D3D11UsageStaging,
                BindFlags = 0,
                CPUAccessFlags = D3D11CpuAccessRead,
                MiscFlags = 0,
            };

            nint created = 0;
            int createHr = CreateTexture2D(d3dDevice, &stageDesc, 0, &created);
            if (createHr < 0 || created == 0)
            {
                return new CapturedBgraBuffer([], 0, 0, effectiveBounds, true, backendName);
            }

            stagingTexture = created;
            stagingWidth = cropW;
            stagingHeight = cropH;
            stagingFormat = srcDesc.Format;
        }

        if (cropX == 0 && cropY == 0 && cropW == texW && cropH == texH)
        {
            CopyResource(d3dContext, stagingTexture, sourceTexture);
        }
        else
        {
            var box = new D3D11_BOX
            {
                Left = (uint)cropX,
                Top = (uint)cropY,
                Front = 0,
                Right = (uint)(cropX + cropW),
                Bottom = (uint)(cropY + cropH),
                Back = 1,
            };
            CopySubresourceRegion(d3dContext, stagingTexture, 0, 0, 0, 0, sourceTexture, 0, &box);
        }

        D3D11_MAPPED_SUBRESOURCE mapped = default;
        int mapHr = MapSubresource(d3dContext, stagingTexture, 0, D3D11MapRead, 0, &mapped);
        if (mapHr < 0 || mapped.Data == 0)
        {
            return new CapturedBgraBuffer([], 0, 0, effectiveBounds, true, backendName);
        }

        byte[] bgra;
        try
        {
            int rowBytes = checked(cropW * 4);
            bgra = new byte[checked(rowBytes * cropH)];
            byte* srcBase = (byte*)mapped.Data;
            int pitch = unchecked((int)mapped.RowPitch);
            fixed (byte* dstBase = bgra)
            {
                for (int y = 0; y < cropH; y++)
                {
                    Buffer.MemoryCopy(
                        srcBase + ((long)y * pitch),
                        dstBase + ((long)y * rowBytes),
                        rowBytes,
                        rowBytes);
                }
            }
        }
        finally
        {
            UnmapSubresource(d3dContext, stagingTexture, 0);
        }

        return new CapturedBgraBuffer(bgra, cropW, cropH, effectiveBounds, false, backendName);
    }

    private bool EnsureSession(string monitorId, out int lastHr)
    {
        lastHr = 0;
        if (_duplication != 0 && string.Equals(_duplicatedMonitorId, monitorId, StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        ResetSession(includeDevice: _d3dDevice == 0);

        if (_d3dDevice == 0)
        {
            int hr = CreateD3D11Device(out _d3dDevice, out _d3dContext);
            if (hr < 0 || _d3dDevice == 0)
            {
                lastHr = hr;
                _log.Write(LogLevel.Warning, nameof(DxgiDesktopFallback), $"D3D11CreateDevice failed with HRESULT 0x{hr:X8}.");
                return false;
            }
        }

        Guid dxgiDeviceIid = IidIDXGIDevice;
        nint dxgiDevice = 0;
        lastHr = QueryInterface(_d3dDevice, &dxgiDeviceIid, &dxgiDevice);
        if (lastHr < 0 || dxgiDevice == 0)
        {
            return false;
        }

        try
        {
            nint adapter = 0;
            lastHr = GetAdapter(dxgiDevice, &adapter);
            if (lastHr < 0 || adapter == 0)
            {
                return false;
            }

            try
            {
                nint matchedOutput = 0;
                nint firstOutput = 0;
                ScreenRect matchedBounds = ScreenRect.Empty;
                ScreenRect firstBounds = ScreenRect.Empty;
                string matchedName = string.Empty;
                string firstName = string.Empty;

                for (uint i = 0; i < 16; i++)
                {
                    nint output = 0;
                    int enumHr = EnumOutputs(adapter, i, &output);
                    if (enumHr < 0 || output == 0)
                    {
                        break;
                    }

                    DXGI_OUTPUT_DESC desc = default;
                    int descHr = GetOutputDesc(output, &desc);
                    if (descHr < 0)
                    {
                        Release(output);
                        continue;
                    }

                    string outputName = ReadOutputDeviceName(ref desc);
                    ScreenRect bounds = desc.DesktopCoordinates.ToScreenRect();

                    if (firstOutput == 0)
                    {
                        firstOutput = output;
                        firstBounds = bounds;
                        firstName = outputName;
                    }
                    else if (!string.IsNullOrEmpty(monitorId)
                             && string.Equals(outputName, monitorId, StringComparison.OrdinalIgnoreCase))
                    {
                        matchedOutput = output;
                        matchedBounds = bounds;
                        matchedName = outputName;
                        break;
                    }
                    else
                    {
                        Release(output);
                    }

                    if (!string.IsNullOrEmpty(monitorId)
                        && string.Equals(firstName, monitorId, StringComparison.OrdinalIgnoreCase))
                    {
                        matchedOutput = firstOutput;
                        matchedBounds = firstBounds;
                        matchedName = firstName;
                        firstOutput = 0;
                        break;
                    }
                }

                nint targetOutput = matchedOutput != 0 ? matchedOutput : firstOutput;
                ScreenRect targetBounds = matchedOutput != 0 ? matchedBounds : firstBounds;
                string targetName = matchedOutput != 0 ? matchedName : firstName;

                if (matchedOutput != 0 && firstOutput != 0)
                {
                    Release(firstOutput);
                }

                if (targetOutput == 0)
                {
                    lastHr = unchecked((int)0x80070490); // ERROR_NOT_FOUND
                    return false;
                }

                try
                {
                    Guid output1Iid = IidIDXGIOutput1;
                    nint output1 = 0;
                    lastHr = QueryInterface(targetOutput, &output1Iid, &output1);
                    if (lastHr < 0 || output1 == 0)
                    {
                        return false;
                    }

                    try
                    {
                        nint dup = 0;
                        lastHr = DuplicateOutput(output1, _d3dDevice, &dup);
                        if (lastHr < 0 || dup == 0)
                        {
                            _log.Write(LogLevel.Warning, nameof(DxgiDesktopFallback), $"IDXGIOutput1::DuplicateOutput failed (0x{lastHr:X8}).");
                            return false;
                        }

                        _duplication = dup;
                        _duplicatedMonitorId = targetName;
                        _duplicatedBoundsPx = targetBounds;
                        return true;
                    }
                    finally
                    {
                        Release(output1);
                    }
                }
                finally
                {
                    Release(targetOutput);
                }
            }
            finally
            {
                Release(adapter);
            }
        }
        finally
        {
            Release(dxgiDevice);
        }
    }

    internal static int CreateD3D11Device(out nint device, out nint context)
    {
        nint dev = 0;
        nint ctx = 0;
        uint featureLevel = 0;
        int hr = D3D11CreateDevice(
            0, D3DDriverTypeHardware, 0, D3D11CreateDeviceBgraSupport, 0, 0, D3D11SdkVersion, &dev, &featureLevel, &ctx);
        if (hr < 0 || dev == 0)
        {
            hr = D3D11CreateDevice(
                0, D3DDriverTypeWarp, 0, D3D11CreateDeviceBgraSupport, 0, 0, D3D11SdkVersion, &dev, &featureLevel, &ctx);
        }

        device = dev;
        context = ctx;
        return hr;
    }

    private void ResetSession(bool includeDevice)
    {
        if (_stagingTexture != 0)
        {
            Release(_stagingTexture);
            _stagingTexture = 0;
            _stagingWidth = 0;
            _stagingHeight = 0;
            _stagingFormat = 0;
        }

        if (_duplication != 0)
        {
            Release(_duplication);
            _duplication = 0;
        }

        _duplicatedMonitorId = string.Empty;
        _duplicatedBoundsPx = ScreenRect.Empty;

        if (includeDevice)
        {
            if (_d3dContext != 0)
            {
                Release(_d3dContext);
                _d3dContext = 0;
            }

            if (_d3dDevice != 0)
            {
                Release(_d3dDevice);
                _d3dDevice = 0;
            }
        }
    }

    private static CapturedBgraBuffer FailedBuffer(ScreenRect bounds, int hr) =>
        new([], 0, 0, bounds, IsBlankOrProtected: true, $"dxgi(0x{hr:X8})");

    private static string ReadOutputDeviceName(ref DXGI_OUTPUT_DESC desc)
    {
        fixed (char* ptr = desc.DeviceName)
        {
            return MemoryMarshal.CreateReadOnlySpanFromNullTerminated(ptr).ToString();
        }
    }

    /// <inheritdoc />
    public void Dispose()
    {
        lock (_lock)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            ResetSession(includeDevice: true);
        }
        GC.SuppressFinalize(this);
    }

    // ---- COM vtable helpers (verified against Windows SDK d3d11.h / dxgi.h / dxgi1_2.h) ----

    internal static int QueryInterface(nint obj, Guid* iid, nint* result) =>
        ((delegate* unmanaged[Stdcall]<nint, Guid*, nint*, int>)(*(void***)obj)[0])(obj, iid, result);

    internal static uint Release(nint obj) =>
        obj == 0 ? 0u : ((delegate* unmanaged[Stdcall]<nint, uint>)(*(void***)obj)[2])(obj);

    private static int CreateTexture2D(nint device, D3D11_TEXTURE2D_DESC* desc, nint initialData, nint* texture) =>
        ((delegate* unmanaged[Stdcall]<nint, D3D11_TEXTURE2D_DESC*, nint, nint*, int>)(*(void***)device)[5])(device, desc, initialData, texture);

    private static void GetTexture2DDesc(nint texture, D3D11_TEXTURE2D_DESC* desc) =>
        ((delegate* unmanaged[Stdcall]<nint, D3D11_TEXTURE2D_DESC*, void>)(*(void***)texture)[10])(texture, desc);

    private static int MapSubresource(nint context, nint resource, uint subresource, uint mapType, uint mapFlags, D3D11_MAPPED_SUBRESOURCE* mapped) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, uint, uint, uint, D3D11_MAPPED_SUBRESOURCE*, int>)(*(void***)context)[14])(context, resource, subresource, mapType, mapFlags, mapped);

    private static void UnmapSubresource(nint context, nint resource, uint subresource) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, uint, void>)(*(void***)context)[15])(context, resource, subresource);

    private static void CopySubresourceRegion(
        nint context,
        nint dst,
        uint dstSub,
        uint dstX,
        uint dstY,
        uint dstZ,
        nint src,
        uint srcSub,
        D3D11_BOX* srcBox) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, uint, uint, uint, uint, nint, uint, D3D11_BOX*, void>)(*(void***)context)[46])(
            context, dst, dstSub, dstX, dstY, dstZ, src, srcSub, srcBox);

    private static void CopyResource(nint context, nint dst, nint src) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, nint, void>)(*(void***)context)[47])(context, dst, src);

    private static int GetAdapter(nint dxgiDevice, nint* adapter) =>
        ((delegate* unmanaged[Stdcall]<nint, nint*, int>)(*(void***)dxgiDevice)[7])(dxgiDevice, adapter);

    private static int EnumOutputs(nint adapter, uint outputIndex, nint* output) =>
        ((delegate* unmanaged[Stdcall]<nint, uint, nint*, int>)(*(void***)adapter)[7])(adapter, outputIndex, output);

    private static int GetOutputDesc(nint output, DXGI_OUTPUT_DESC* desc) =>
        ((delegate* unmanaged[Stdcall]<nint, DXGI_OUTPUT_DESC*, int>)(*(void***)output)[7])(output, desc);

    private static int DuplicateOutput(nint output1, nint device, nint* duplication) =>
        ((delegate* unmanaged[Stdcall]<nint, nint, nint*, int>)(*(void***)output1)[22])(output1, device, duplication);

    private static int AcquireNextFrame(nint duplication, uint timeoutMs, DXGI_OUTDUPL_FRAME_INFO* info, nint* desktopResource) =>
        ((delegate* unmanaged[Stdcall]<nint, uint, DXGI_OUTDUPL_FRAME_INFO*, nint*, int>)(*(void***)duplication)[8])(duplication, timeoutMs, info, desktopResource);

    private static int ReleaseFrame(nint duplication) =>
        ((delegate* unmanaged[Stdcall]<nint, int>)(*(void***)duplication)[14])(duplication);

    [StructLayout(LayoutKind.Sequential)]
    internal struct D3D11_TEXTURE2D_DESC
    {
        public uint Width;
        public uint Height;
        public uint MipLevels;
        public uint ArraySize;
        public uint Format;
        public uint SampleDescCount;
        public uint SampleDescQuality;
        public uint Usage;
        public uint BindFlags;
        public uint CPUAccessFlags;
        public uint MiscFlags;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct D3D11_BOX
    {
        public uint Left;
        public uint Top;
        public uint Front;
        public uint Right;
        public uint Bottom;
        public uint Back;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct D3D11_MAPPED_SUBRESOURCE
    {
        public nint Data;
        public uint RowPitch;
        public uint DepthPitch;
    }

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
    private struct DXGI_OUTDUPL_POINTER_POSITION
    {
        public int X;
        public int Y;
        public int Visible;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DXGI_OUTDUPL_FRAME_INFO
    {
        public long LastPresentTime;
        public long LastMouseUpdateTime;
        public uint AccumulatedFrames;
        public int RectsCoalesced;
        public int ProtectedContentMaskedOut;
        public DXGI_OUTDUPL_POINTER_POSITION PointerPosition;
        public uint TotalMetadataBufferSize;
        public uint PointerShapeBufferSize;
    }

    [LibraryImport("d3d11.dll")]
    private static partial int D3D11CreateDevice(
        nint pAdapter,
        uint driverType,
        nint software,
        uint flags,
        nint pFeatureLevels,
        uint featureLevels,
        uint sdkVersion,
        nint* ppDevice,
        uint* pFeatureLevel,
        nint* ppImmediateContext);
}
