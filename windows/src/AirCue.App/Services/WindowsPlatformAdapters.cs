using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Runtime.Versioning;
using AirCue.App.Interop;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Memory;
using AirCue.Core.Protocols;
using AirCue.Core.Storage;
using AirCue.Platform.Windows.Accessibility;
using AirCue.Platform.Windows.Capture;
using AirCue.Platform.Windows.OsSystem;
using Windows.Foundation;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;

namespace AirCue.App.Services;

/// <summary>
/// Concrete <see cref="IAppWorkspace"/> implementation composing <see cref="WindowEnumerator"/>,
/// <see cref="WindowsAppCatalog"/>, and <see cref="DisplayMetrics"/> with self-window exclusion
/// and Win32 <c>TokenUIAccess</c> / <c>TokenElevation</c> inspection.
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public sealed partial class WindowsAppWorkspace : IAppWorkspace
{
    private const uint WmClose = 0x0010u;
    private const uint ProcessQueryLimitedInformation = 0x1000u;
    private const uint TokenQuery = 0x0008u;
    private const int TokenUiAccessClass = 26;

    private readonly WindowsAppCatalog _catalog;
    private readonly ILogSink _log;

    /// <summary>Initializes a new Windows workspace adapter.</summary>
    public WindowsAppWorkspace(WindowsAppCatalog catalog, ILogSink? log = null)
    {
        ArgumentNullException.ThrowIfNull(catalog);
        _catalog = catalog;
        _log = log ?? NullLogSink.Instance;
    }

    /// <inheritdoc />
    public int SelfProcessId => Environment.ProcessId;

    /// <inheritdoc />
    public bool IsSelfWindow(int processId, long windowHandle)
    {
        if (processId == SelfProcessId)
        {
            return true;
        }

        if (windowHandle != 0)
        {
            return WindowEnumerator.GetWindowProcessId(new nint(windowHandle)) == SelfProcessId;
        }

        return false;
    }

    /// <inheritdoc />
    public Task<IReadOnlyList<AppTarget>> DiscoverAppsAsync(CancellationToken ct = default) =>
        _catalog.DiscoverAppsAsync(ct);

    /// <inheritdoc />
    public Task<WindowSnapshot?> GetForegroundWindowAsync(CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        return Task.FromResult(WindowEnumerator.GetForegroundWindowSnapshot(includeSelf: false));
    }

    /// <inheritdoc />
    public Task<IReadOnlyList<WindowSnapshot>> EnumerateWindowsAsync(
        bool includeSelf = false,
        CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        return Task.FromResult(WindowEnumerator.EnumerateTopLevelWindows(includeSelf: includeSelf, includeCloaked: false));
    }

    /// <inheritdoc />
    public Task<WindowSnapshot?> GetWindowAsync(long windowHandle, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        return Task.FromResult(windowHandle == 0 ? null : WindowEnumerator.GetWindowSnapshot(new nint(windowHandle)));
    }

    /// <inheritdoc />
    public Task<bool> ActivateAppAsync(AppTarget target, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(target);
        ct.ThrowIfCancellationRequested();

        try
        {
            if (!string.IsNullOrWhiteSpace(target.ExecutablePath) && File.Exists(target.ExecutablePath))
            {
                using Process? proc = Process.Start(new ProcessStartInfo(target.ExecutablePath)
                {
                    UseShellExecute = true,
                });
                return Task.FromResult(proc is not null);
            }

            if (!string.IsNullOrWhiteSpace(target.Aumid) && IsSafeAumid(target.Aumid))
            {
                var startInfo = new ProcessStartInfo("explorer.exe")
                {
                    UseShellExecute = false,
                };
                startInfo.ArgumentList.Add($"shell:AppsFolder\\{target.Aumid}");
                using Process? proc = Process.Start(startInfo);
                return Task.FromResult(proc is not null);
            }

            return Task.FromResult(false);
        }
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or InvalidOperationException or IOException)
        {
            _log.Write(LogLevel.Warning, nameof(WindowsAppWorkspace), $"Failed to activate app '{target.Id}': {ex.Message}");
            return Task.FromResult(false);
        }
    }

    /// <inheritdoc />
    public Task<bool> ActivateWindowAsync(WindowSnapshot window, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(window);
        ct.ThrowIfCancellationRequested();

        if (window.WindowHandle == 0 || window.IsDesktop || IsSelfWindow(window.ProcessId, window.WindowHandle))
        {
            return Task.FromResult(false);
        }

        nint hwnd = new(window.WindowHandle);
        if (IsIconic(hwnd))
        {
            _ = ShowWindow(hwnd, 9); // SW_RESTORE
        }
        return Task.FromResult(WindowAffinityGuard.RestoreForegroundWindow(hwnd));
    }

    /// <inheritdoc />
    public Task<bool> CloseAsync(WindowSnapshot window, CloseTarget target, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(window);
        ct.ThrowIfCancellationRequested();

        if (target == CloseTarget.Tab
            || window.WindowHandle == 0
            || window.IsDesktop
            || IsSelfWindow(window.ProcessId, window.WindowHandle))
        {
            return Task.FromResult(false);
        }

        return Task.FromResult(PostMessageW(new nint(window.WindowHandle), WmClose, 0, 0));
    }

    /// <inheritdoc />
    public Task<ScreenRect?> GetTaskbarBoundsAsync(string monitorId, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        return Task.FromResult(DisplayMetrics.GetTaskbarBounds(monitorId));
    }

    /// <inheritdoc />
    public ElevationInspection InspectElevation(int processId, long windowHandle)
    {
        int targetPid = processId;
        if (targetPid <= 0 && windowHandle != 0)
        {
            targetPid = WindowEnumerator.GetWindowProcessId(new nint(windowHandle));
        }

        bool isSelf = IsSelfWindow(targetPid, windowHandle);
        var (targetElevated, targetIntegrity, targetError) = WindowEnumerator.InspectProcessToken(targetPid);
        if (isSelf)
        {
            bool hasUiAccess = QueryHasUiAccess(SelfProcessId);
            return new ElevationInspection(
                IsElevated: targetElevated,
                IntegrityLevel: targetIntegrity,
                RequiresUiAccess: !targetElevated && !hasUiAccess,
                IsSelfOrOwnedWindow: true,
                QueryError: targetError);
        }

        var (selfElevated, selfIntegrity, _) = WindowEnumerator.InspectProcessToken(SelfProcessId);
        bool selfHasUiAccess = QueryHasUiAccess(SelfProcessId);
        bool requiresUiAccess = !selfHasUiAccess
                                && ((targetElevated && !selfElevated)
                                    || (targetIntegrity != ProcessIntegrityLevel.Unknown
                                        && selfIntegrity != ProcessIntegrityLevel.Unknown
                                        && targetIntegrity > selfIntegrity));

        return new ElevationInspection(
            IsElevated: targetElevated,
            IntegrityLevel: targetIntegrity,
            RequiresUiAccess: requiresUiAccess,
            IsSelfOrOwnedWindow: false,
            QueryError: targetError);
    }

    private static bool IsSafeAumid(string aumid)
    {
        if (aumid.Length is 0 or > 256)
        {
            return false;
        }

        foreach (char ch in aumid)
        {
            if (char.IsControl(ch) || char.IsWhiteSpace(ch) || ch is '"' or '\'' or ';' or '&' or '|' or '<' or '>' or '^')
            {
                return false;
            }
        }
        return true;
    }

    private static unsafe bool QueryHasUiAccess(int processId)
    {
        if (processId <= 0)
        {
            return false;
        }

        nint hProcess = OpenProcess(ProcessQueryLimitedInformation, false, unchecked((uint)processId));
        if (hProcess == nint.Zero)
        {
            return false;
        }

        try
        {
            if (!OpenProcessToken(hProcess, TokenQuery, out nint hToken))
            {
                return false;
            }

            try
            {
                uint uiAccess = 0;
                uint returnLen = 0;
                return GetTokenInformation(hToken, TokenUiAccessClass, &uiAccess, sizeof(uint), &returnLen)
                       && uiAccess != 0;
            }
            finally
            {
                _ = CloseHandle(hToken);
            }
        }
        finally
        {
            _ = CloseHandle(hProcess);
        }
    }

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool IsIconic(nint hWnd);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool ShowWindow(nint hWnd, int nCmdShow);

    [LibraryImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool PostMessageW(nint hWnd, uint msg, nuint wParam, nint lParam);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    private static partial nint OpenProcess(uint dwDesiredAccess, [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle, uint dwProcessId);

    [LibraryImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool CloseHandle(nint hObject);

    [LibraryImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool OpenProcessToken(nint processHandle, uint desiredAccess, out nint tokenHandle);

    [LibraryImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static unsafe partial bool GetTokenInformation(
        nint tokenHandle,
        int tokenInformationClass,
        void* tokenInformation,
        uint tokenInformationLength,
        uint* returnLength);
}

/// <summary>
/// Concrete <see cref="IImageCodecAndOcr"/> backed by WIC (<c>Windows.Graphics.Imaging</c>),
/// managed BT.601 luma / header-fingerprint / ROI utilities, and <see cref="RapidOcrEngine"/>.
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public sealed class WicImageCodecAndOcr : IImageCodecAndOcr
{
    private const int HeaderFingerprintWidth = 32;
    private const int HeaderFingerprintHeight = 12;

    private readonly RapidOcrEngine _ocrEngine;
    private readonly ILogSink _log;

    /// <summary>Initializes a new WIC codec + OCR adapter.</summary>
    public WicImageCodecAndOcr(RapidOcrEngine ocrEngine, ILogSink? log = null)
    {
        ArgumentNullException.ThrowIfNull(ocrEngine);
        _ocrEngine = ocrEngine;
        _log = log ?? NullLogSink.Instance;
    }

    /// <inheritdoc />
    public byte[] EncodeJpeg(PictureFrame frame, int maxDimension, double quality = 0.72)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (frame.IsBlankOrProtected || frame.PixelData.IsEmpty || frame.Width <= 0 || frame.Height <= 0)
        {
            return [];
        }

        bool isBgra = string.Equals(frame.PixelFormat, "BGRA8", StringComparison.OrdinalIgnoreCase);
        byte[] pixels = frame.PixelData.ToArray();
        int width = frame.Width;
        int height = frame.Height;

        if (maxDimension > 0 && Math.Max(width, height) > maxDimension)
        {
            double scale = (double)maxDimension / Math.Max(width, height);
            int dstW = Math.Max(1, (int)Math.Round(width * scale));
            int dstH = Math.Max(1, (int)Math.Round(height * scale));
            pixels = DownscaleBilinear4(pixels, width, height, dstW, dstH);
            width = dstW;
            height = dstH;
        }

        BitmapPixelFormat pixelFormat = isBgra ? BitmapPixelFormat.Bgra8 : BitmapPixelFormat.Rgba8;
        using var softwareBitmap = SoftwareBitmap.CreateCopyFromBuffer(
            pixels.AsBuffer(),
            pixelFormat,
            width,
            height,
            BitmapAlphaMode.Premultiplied);
        using var stream = new InMemoryRandomAccessStream();
        var props = new BitmapPropertySet
        {
            { "ImageQuality", new BitmapTypedValue((float)Math.Clamp(quality, 0.1, 1.0), PropertyType.Single) },
        };
        var encoder = BitmapEncoder.CreateAsync(BitmapEncoder.JpegEncoderId, stream, props).AsTask().GetAwaiter().GetResult();
        encoder.SetSoftwareBitmap(softwareBitmap);
        encoder.FlushAsync().AsTask().GetAwaiter().GetResult();

        return ReadAllBytes(stream);
    }

    /// <inheritdoc />
    public byte[] EncodePng(ReadOnlySpan<byte> rgbaPixels, int width, int height)
    {
        if (width <= 0 || height <= 0 || rgbaPixels.Length < checked(width * height * 4))
        {
            return [];
        }

        byte[] copy = rgbaPixels[..(width * height * 4)].ToArray();
        using var softwareBitmap = SoftwareBitmap.CreateCopyFromBuffer(
            copy.AsBuffer(),
            BitmapPixelFormat.Rgba8,
            width,
            height,
            BitmapAlphaMode.Straight);
        using var stream = new InMemoryRandomAccessStream();
        var encoder = BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, stream).AsTask().GetAwaiter().GetResult();
        encoder.SetSoftwareBitmap(softwareBitmap);
        encoder.FlushAsync().AsTask().GetAwaiter().GetResult();

        return ReadAllBytes(stream);
    }

    /// <inheritdoc />
    public byte[] DecodeToRgba(ReadOnlySpan<byte> encodedBytes, out int width, out int height)
    {
        width = 0;
        height = 0;
        if (encodedBytes.IsEmpty)
        {
            return [];
        }

        using var stream = new InMemoryRandomAccessStream();
        using (var writer = new DataWriter(stream))
        {
            writer.WriteBytes(encodedBytes.ToArray());
            _ = writer.StoreAsync().AsTask().GetAwaiter().GetResult();
            _ = writer.DetachStream();
        }
        stream.Seek(0);

        var decoder = BitmapDecoder.CreateAsync(stream).AsTask().GetAwaiter().GetResult();
        using var bitmap = decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Rgba8, BitmapAlphaMode.Straight)
            .AsTask()
            .GetAwaiter()
            .GetResult();
        width = bitmap.PixelWidth;
        height = bitmap.PixelHeight;
        byte[] output = new byte[checked(width * height * 4)];
        bitmap.CopyToBuffer(output.AsBuffer());
        return output;
    }

    /// <inheritdoc />
    public byte[] ComputeLuma(
        ReadOnlySpan<byte> pixels,
        int width,
        int height,
        int targetWidth,
        int targetHeight,
        bool isBgra = false)
    {
        if (width <= 0 || height <= 0 || targetWidth <= 0 || targetHeight <= 0 || pixels.Length < width * height * 4)
        {
            return [];
        }

        byte[] luma = new byte[targetWidth * targetHeight];
        int srcStride = width * 4;
        for (int y = 0; y < targetHeight; y++)
        {
            int sy = Math.Min(height - 1, y * height / targetHeight);
            int rowOff = sy * srcStride;
            int dstOff = y * targetWidth;
            for (int x = 0; x < targetWidth; x++)
            {
                int sx = Math.Min(width - 1, x * width / targetWidth);
                int idx = rowOff + (sx * 4);
                byte r = isBgra ? pixels[idx + 2] : pixels[idx];
                byte g = pixels[idx + 1];
                byte b = isBgra ? pixels[idx] : pixels[idx + 2];
                luma[dstOff + x] = (byte)((r * 77 + g * 150 + b * 29) >> 8);
            }
        }
        return luma;
    }

    /// <inheritdoc />
    public HeaderVisualFingerprint? ComputeHeaderFingerprint(
        PictureFrame frame,
        ScreenRect? sampleRectPx = null)
    {
        ArgumentNullException.ThrowIfNull(frame);
        if (frame.IsBlankOrProtected || frame.PixelData.IsEmpty || frame.Width <= 0 || frame.Height <= 0)
        {
            return null;
        }

        var full = new ScreenRect(0, 0, frame.Width, frame.Height);
        var defaultRect = new ScreenRect(0, 0, frame.Width, Math.Clamp((int)Math.Round(frame.Height * 0.12), 1, Math.Min(frame.Height, 64)));
        var rect = (sampleRectPx is { IsEmpty: false } r ? r : defaultRect).Integral().Intersect(full);
        if (rect.IsEmpty)
        {
            return null;
        }

        bool isBgra = string.Equals(frame.PixelFormat, "BGRA8", StringComparison.OrdinalIgnoreCase);
        byte[] cropped = CropRgbaRoi(frame.PixelData.Span, frame.Width, frame.Height, rect, out int cw, out int ch, isBgra);
        if (cropped.Length == 0 || cw <= 0 || ch <= 0)
        {
            return null;
        }

        byte[] luma = ComputeLuma(cropped, cw, ch, HeaderFingerprintWidth, HeaderFingerprintHeight, isBgra: false);
        return luma.Length == HeaderFingerprintWidth * HeaderFingerprintHeight
            ? new HeaderVisualFingerprint(HeaderFingerprintWidth, HeaderFingerprintHeight, luma, rect)
            : null;
    }

    /// <inheritdoc />
    public byte[] CropRgbaRoi(
        ReadOnlySpan<byte> pixels,
        int width,
        int height,
        ScreenRect roiPx,
        out int outWidth,
        out int outHeight,
        bool isBgra = false)
    {
        outWidth = 0;
        outHeight = 0;
        if (width <= 0 || height <= 0 || roiPx.IsEmpty || pixels.Length < width * height * 4)
        {
            return [];
        }

        var clamped = roiPx.Integral().Intersect(new ScreenRect(0, 0, width, height));
        if (clamped.IsEmpty)
        {
            return [];
        }

        int x0 = (int)clamped.MinX;
        int y0 = (int)clamped.MinY;
        outWidth = (int)clamped.Width;
        outHeight = (int)clamped.Height;
        byte[] dst = new byte[checked(outWidth * outHeight * 4)];

        for (int y = 0; y < outHeight; y++)
        {
            int srcRow = (y0 + y) * width * 4 + (x0 * 4);
            int dstRow = y * outWidth * 4;
            if (!isBgra)
            {
                pixels.Slice(srcRow, outWidth * 4).CopyTo(dst.AsSpan(dstRow, outWidth * 4));
            }
            else
            {
                for (int x = 0; x < outWidth; x++)
                {
                    int si = srcRow + (x * 4);
                    int di = dstRow + (x * 4);
                    dst[di] = pixels[si + 2];
                    dst[di + 1] = pixels[si + 1];
                    dst[di + 2] = pixels[si];
                    dst[di + 3] = pixels[si + 3];
                }
            }
        }

        return dst;
    }

    /// <inheritdoc />
    public Task<OcrResult> RecognizeTextAsync(
        PictureFrame frame,
        ScreenRect? roiPx = null,
        CancellationToken ct = default)
    {
        try
        {
            return _ocrEngine.RecognizeAsync(frame, roiPx, ct);
        }
        catch (Exception ex) when (ex is InvalidOperationException or ObjectDisposedException)
        {
            _log.Write(LogLevel.Warning, nameof(WicImageCodecAndOcr), $"OCR dispatch failed: {ex.Message}");
            return Task.FromResult(new OcrResult(string.Empty, [], "error", 0));
        }
    }

    private static byte[] DownscaleBilinear4(byte[] src, int srcW, int srcH, int dstW, int dstH)
    {
        byte[] dst = new byte[dstW * dstH * 4];
        float xScale = (float)(srcW - 1) / Math.Max(1, dstW - 1);
        float yScale = (float)(srcH - 1) / Math.Max(1, dstH - 1);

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

    private static byte[] ReadAllBytes(InMemoryRandomAccessStream stream)
    {
        int byteCount = checked((int)stream.Size);
        if (byteCount == 0)
        {
            return [];
        }

        byte[] output = new byte[byteCount];
        stream.Seek(0);
        using var reader = new DataReader(stream);
        _ = reader.LoadAsync((uint)byteCount).AsTask().GetAwaiter().GetResult();
        reader.ReadBytes(output);
        return output;
    }
}

/// <summary>
/// Phase 1 placeholder <see cref="IWebRTCPeer"/> (<c>IsAvailable == false</c>).
/// Realtime voice sessions run over <c>DuplexOmniWSPeer</c>; Phase 2 will introduce native <c>cptdive_webrtc.dll</c>.
/// </summary>
public sealed class NullWebRTCPeer : IWebRTCPeer
{
    /// <inheritdoc />
    public bool IsAvailable => false;

    /// <inheritdoc />
    public bool IsConnected => false;

    /// <inheritdoc />
    public string TransportName => "null";

    /// <inheritdoc />
    public event global::System.Action<WebRtcPeerEvent>? EventReceived
    {
        add { }
        remove { }
    }

    /// <inheritdoc />
    public bool ValidateEndpointNoQuerySecrets(Uri endpoint, out string? offendingParameter)
    {
        if (endpoint is null)
        {
            offendingParameter = "endpoint";
            return false;
        }

        return !EndpointValidator.HasQuerySecret(endpoint, out offendingParameter);
    }

    /// <inheritdoc />
    public Task ConnectAsync(WebRtcConnectOptions options, CancellationToken ct = default) =>
        throw new NotSupportedException("Native WebRTC is unavailable in Phase 1; use DuplexOmniWSPeer.");

    /// <inheritdoc />
    public Task PushVideoFrameAsync(PictureFrame frame, CancellationToken ct = default) =>
        throw new NotSupportedException("Native WebRTC is unavailable in Phase 1; use DuplexOmniWSPeer.");

    /// <inheritdoc />
    public Task PushPcm16AudioAsync(ReadOnlyMemory<byte> pcm16Bytes, int sampleRateHz, CancellationToken ct = default) =>
        throw new NotSupportedException("Native WebRTC is unavailable in Phase 1; use DuplexOmniWSPeer.");

    /// <inheritdoc />
    public Task SendDataMessageAsync(string jsonPayload, CancellationToken ct = default) =>
        throw new NotSupportedException("Native WebRTC is unavailable in Phase 1; use DuplexOmniWSPeer.");

    /// <inheritdoc />
    public Task DisconnectAsync(CancellationToken ct = default) => Task.CompletedTask;

    /// <inheritdoc />
    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}

/// <summary>
/// Thin persistence adapter implementing <see cref="ILongTermMemoryPersistence"/> and
/// <see cref="IDualBrainPersistence"/> over <see cref="RunStore"/> CRUD APIs.
/// </summary>
public sealed class RunStorePersistenceAdapter : ILongTermMemoryPersistence, IDualBrainPersistence
{
    private readonly RunStore _store;

    /// <summary>Initializes a new persistence adapter over <paramref name="store"/>.</summary>
    public RunStorePersistenceAdapter(RunStore store)
    {
        ArgumentNullException.ThrowIfNull(store);
        _store = store;
    }

    /// <inheritdoc />
    public IReadOnlyList<MemoryRecord> ListMemories(int limit)
    {
        IReadOnlyList<StoredMemoryRecord> rows = _store.ListMemories(limit);
        if (rows.Count == 0)
        {
            return [];
        }

        var result = new List<MemoryRecord>(rows.Count);
        foreach (StoredMemoryRecord row in rows)
        {
            if (LongTermMemoryCategoryExtensions.TryFromWireName(row.Category, out LongTermMemoryCategory category))
            {
                result.Add(new MemoryRecord(row.Id, category, row.Content, row.Hits, row.UpdatedAt));
            }
        }
        return result;
    }

    /// <inheritdoc />
    public void UpsertMemory(MemoryRecord record)
    {
        ArgumentNullException.ThrowIfNull(record);
        _store.UpsertMemory(new StoredMemoryRecord(
            record.Id,
            record.Category.ToWireName(),
            record.Content,
            record.Hits,
            record.Updated));
    }

    /// <inheritdoc />
    public void DeleteMemory(string id) => _store.DeleteMemory(id);

    /// <inheritdoc />
    public void ClearMemories() => _store.ClearMemories();

    /// <inheritdoc />
    public void UpsertTask(TaskRecord task) => _store.UpsertTask(task);

    /// <inheritdoc />
    public void UpsertNote(NoteRecord note) => _store.UpsertNote(note);
}
