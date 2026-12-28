using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Runtime.Versioning;
using System.Security.Cryptography;
using System.Text;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using Microsoft.ML.OnnxRuntime;
using Microsoft.ML.OnnxRuntime.Tensors;
using Windows.Globalization;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;
using OcrResult = AirCue.Core.Domain.OcrResult;

namespace AirCue.Platform.Windows.Accessibility;

/// <summary>
/// Configuration and integrity-pinning contract for the optional RapidOCR PP-OCRv4 ONNX pipeline.
/// All model weights must supply pinned SHA-256 hex digests; missing or mismatched hashes fail closed
/// to <see cref="Windows.Media.Ocr.OcrEngine"/>.
/// </summary>
public sealed record RapidOcrModelConfig(
    string DetectionModelPath,
    string DetectionModelSha256Hex,
    string RecognitionModelPath,
    string RecognitionModelSha256Hex,
    string KeysDictionaryPath,
    string? KeysDictionarySha256Hex = null,
    string? ClassifierModelPath = null,
    string? ClassifierModelSha256Hex = null,
    string? OnnxRuntimeDllPath = null,
    string? PreferredLanguageTag = null,
    int IntraOpThreads = 2,
    Func<string, bool>? VerifyAuthenticode = null);

/// <summary>
/// RapidOCR PP-OCRv4 ONNX inference engine with SHA-256 weight verification, Authenticode DLL gate,
/// real per-box CTC confidence scores, and graceful fallback to <c>Windows.Media.Ocr.OcrEngine</c>
/// (explicitly logging missing confidence scores and language pack availability).
/// </summary>
[SupportedOSPlatform("windows10.0.19041.0")]
public sealed partial class RapidOcrEngine : IDisposable
{
    private const float DetThreshold = 0.30f;
    private const float DetBoxUnclipRatio = 1.35f;
    private const int DetMaxSide = 960;
    private const int RecHeight = 48;
    private const int RecMaxWidth = 1280;
    private const int ClsHeight = 48;
    private const int ClsWidth = 192;

    private static readonly float[] DetMean = [0.485f, 0.456f, 0.406f];
    private static readonly float[] DetStd = [0.229f, 0.224f, 0.225f];
    private static readonly float[] HalfMeanStd = [0.5f, 0.5f, 0.5f];

    private readonly object _initLock = new();
    private readonly RapidOcrModelConfig? _config;
    private readonly ILogSink _log;

    private bool _initialized;
    private bool _onnxReady;
    private InferenceSession? _detSession;
    private InferenceSession? _recSession;
    private InferenceSession? _clsSession;
    private string[] _dictionary = [];
    private string _statusMessage = "Not initialized.";
    private bool _loggedWinOcrConfidenceGap;
    private bool _disposed;

    /// <summary>Initializes a new OCR engine using optional pinned PP-OCRv4 ONNX models.</summary>
    public RapidOcrEngine(RapidOcrModelConfig? config = null, ILogSink? log = null)
    {
        _config = config;
        _log = log ?? NullLogSink.Instance;
    }

    /// <summary>True when RapidOCR PP-OCRv4 ONNX sessions passed integrity checks and loaded.</summary>
    public bool IsRapidOcrActive
    {
        get
        {
            EnsureInitialized();
            return _onnxReady;
        }
    }

    /// <summary>Diagnostic message describing whether ONNX or <c>Windows.Media.Ocr</c> is active.</summary>
    public string StatusMessage
    {
        get
        {
            EnsureInitialized();
            return _statusMessage;
        }
    }

    /// <summary>Recognizes text in <paramref name="frame"/> (or an optional pixel ROI).</summary>
    public Task<OcrResult> RecognizeAsync(
        PictureFrame frame,
        ScreenRect? roiPx = null,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(frame);
        ObjectDisposedException.ThrowIf(_disposed, this);

        if (frame.IsBlankOrProtected || frame.PixelData.IsEmpty || frame.Width <= 0 || frame.Height <= 0)
        {
            return Task.FromResult(new OcrResult(string.Empty, [], "none", 0));
        }

        bool isBgra = string.Equals(frame.PixelFormat, "BGRA8", StringComparison.OrdinalIgnoreCase);
        return RecognizeAsync(frame.PixelData, frame.Width, frame.Height, isBgra, roiPx, ct);
    }

    /// <summary>Recognizes text in tightly packed RGBA8 or BGRA8 pixels (with optional ROI crop).</summary>
    public async Task<OcrResult> RecognizeAsync(
        ReadOnlyMemory<byte> pixels,
        int width,
        int height,
        bool isBgra = true,
        ScreenRect? roiPx = null,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ct.ThrowIfCancellationRequested();

        if (pixels.IsEmpty || width <= 0 || height <= 0 || pixels.Length < (long)width * height * 4)
        {
            return new OcrResult(string.Empty, [], "none", 0);
        }

        EnsureInitialized();
        var sw = Stopwatch.StartNew();

        byte[] bgra = CropToBgra(pixels.Span, width, height, isBgra, roiPx, out int cropX, out int cropY, out int cropW, out int cropH);
        if (bgra.Length == 0 || cropW <= 0 || cropH <= 0)
        {
            return new OcrResult(string.Empty, [], "none", sw.Elapsed.TotalMilliseconds);
        }

        if (_onnxReady && _detSession is not null && _recSession is not null)
        {
            try
            {
                var onnxResult = RunRapidOcr(bgra, cropW, cropH, cropX, cropY, sw, ct);
                return onnxResult;
            }
            catch (OnnxRuntimeException ex)
            {
                _log.Write(LogLevel.Warning, nameof(RapidOcrEngine), $"RapidOCR inference failed; falling back to Windows.Media.Ocr: {ex.Message}", ex);
            }
        }

        return await RunWindowsMediaOcrFallbackAsync(bgra, cropW, cropH, cropX, cropY, sw, ct).ConfigureAwait(false);
    }

    private void EnsureInitialized()
    {
        lock (_initLock)
        {
            if (_initialized || _disposed)
            {
                return;
            }

            _initialized = true;
            if (_config is null)
            {
                _statusMessage = "RapidOCR config not supplied; using Windows.Media.Ocr fallback.";
                _log.Write(LogLevel.Information, nameof(RapidOcrEngine), _statusMessage);
                return;
            }

            if (!string.IsNullOrWhiteSpace(_config.OnnxRuntimeDllPath))
            {
                if (!File.Exists(_config.OnnxRuntimeDllPath))
                {
                    _statusMessage = $"onnxruntime.dll not found at '{_config.OnnxRuntimeDllPath}'; falling back to Windows.Media.Ocr.";
                    _log.Write(LogLevel.Warning, nameof(RapidOcrEngine), _statusMessage);
                    return;
                }

                var verify = _config.VerifyAuthenticode ?? VerifyFileAuthenticode;
                if (!verify(_config.OnnxRuntimeDllPath))
                {
                    _statusMessage = "onnxruntime.dll failed Authenticode verification; refusing to load ONNX and falling back to Windows.Media.Ocr.";
                    _log.Write(LogLevel.Warning, nameof(RapidOcrEngine), _statusMessage);
                    return;
                }
            }

            if (!VerifyPinnedFile(_config.DetectionModelPath, _config.DetectionModelSha256Hex, "det")
                || !VerifyPinnedFile(_config.RecognitionModelPath, _config.RecognitionModelSha256Hex, "rec")
                || !File.Exists(_config.KeysDictionaryPath)
                || (!string.IsNullOrWhiteSpace(_config.KeysDictionarySha256Hex)
                    && !VerifyPinnedFile(_config.KeysDictionaryPath, _config.KeysDictionarySha256Hex, "keys")))
            {
                _statusMessage = "RapidOCR model/dictionary verification failed; falling back to Windows.Media.Ocr.";
                return;
            }

            try
            {
                var lines = File.ReadAllLines(_config.KeysDictionaryPath, Encoding.UTF8);
                // CTC index 0 is blank; PP-OCR dictionary entries start at index 1 and space is appended at end.
                var dict = new List<string>(lines.Length + 2) { string.Empty };
                dict.AddRange(lines);
                dict.Add(" ");
                _dictionary = dict.ToArray();

                using var options = new SessionOptions
                {
                    GraphOptimizationLevel = GraphOptimizationLevel.ORT_ENABLE_ALL,
                    IntraOpNumThreads = Math.Clamp(_config.IntraOpThreads, 1, 8),
                };

                _detSession = new InferenceSession(_config.DetectionModelPath, options);
                _recSession = new InferenceSession(_config.RecognitionModelPath, options);

                if (!string.IsNullOrWhiteSpace(_config.ClassifierModelPath)
                    && !string.IsNullOrWhiteSpace(_config.ClassifierModelSha256Hex)
                    && VerifyPinnedFile(_config.ClassifierModelPath, _config.ClassifierModelSha256Hex, "cls"))
                {
                    _clsSession = new InferenceSession(_config.ClassifierModelPath, options);
                }

                _onnxReady = true;
                _statusMessage = _clsSession is not null
                    ? "RapidOCR PP-OCRv4 (det+cls+rec) active with SHA-256 verified weights."
                    : "RapidOCR PP-OCRv4 (det+rec) active with SHA-256 verified weights.";
                _log.Write(LogLevel.Information, nameof(RapidOcrEngine), _statusMessage);
            }
            catch (Exception ex) when (ex is OnnxRuntimeException or IOException or DllNotFoundException or BadImageFormatException)
            {
                DisposeSessions();
                _onnxReady = false;
                _statusMessage = $"RapidOCR initialization failed ({ex.GetType().Name}); falling back to Windows.Media.Ocr.";
                _log.Write(LogLevel.Warning, nameof(RapidOcrEngine), _statusMessage, ex);
            }
        }
    }

    private bool VerifyPinnedFile(string path, string expectedSha256Hex, string role)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path))
        {
            _log.Write(LogLevel.Warning, nameof(RapidOcrEngine), $"RapidOCR {role} file missing: '{path}'.");
            return false;
        }

        if (string.IsNullOrWhiteSpace(expectedSha256Hex) || expectedSha256Hex.Length != 64)
        {
            _log.Write(LogLevel.Warning, nameof(RapidOcrEngine), $"RapidOCR {role} file lacks a valid pinned 64-hex SHA-256 digest.");
            return false;
        }

        try
        {
            byte[] expected = Convert.FromHexString(expectedSha256Hex);
            using var stream = File.OpenRead(path);
            byte[] actual = SHA256.HashData(stream);
            if (!CryptographicOperations.FixedTimeEquals(actual, expected))
            {
                _log.Write(LogLevel.Warning, nameof(RapidOcrEngine), $"RapidOCR {role} SHA-256 mismatch for '{path}'.");
                return false;
            }
            return true;
        }
        catch (FormatException)
        {
            _log.Write(LogLevel.Warning, nameof(RapidOcrEngine), $"RapidOCR {role} expected SHA-256 digest is not valid hex.");
            return false;
        }
        catch (IOException ex)
        {
            _log.Write(LogLevel.Warning, nameof(RapidOcrEngine), $"Failed reading RapidOCR {role} file '{path}': {ex.Message}", ex);
            return false;
        }
    }

    private OcrResult RunRapidOcr(
        byte[] bgra,
        int width,
        int height,
        int offsetX,
        int offsetY,
        Stopwatch sw,
        CancellationToken ct)
    {
        var boxes = DetectTextBoxes(bgra, width, height);
        if (boxes.Count == 0)
        {
            return new OcrResult(string.Empty, [], "RapidOCR-PP-OCRv4", sw.Elapsed.TotalMilliseconds);
        }

        var results = new List<OcrTextBox>(boxes.Count);
        var fullText = new StringBuilder();

        foreach (var box in boxes)
        {
            ct.ThrowIfCancellationRequested();
            byte[] patch = CropToBgra(bgra, width, height, isBgra: true, box, out _, out _, out int pw, out int ph);
            if (patch.Length == 0 || pw < 4 || ph < 4)
            {
                continue;
            }

            if (_clsSession is not null && IsUpsideDown180(patch, pw, ph))
            {
                patch = Rotate180Bgra(patch, pw, ph);
            }

            var (text, confidence) = RecognizeLine(patch, pw, ph);
            if (text.Length == 0)
            {
                continue;
            }

            var fullFrameRect = new ScreenRect(box.X + offsetX, box.Y + offsetY, box.Width, box.Height);
            results.Add(new OcrTextBox(text, fullFrameRect, confidence));
            if (fullText.Length > 0)
            {
                fullText.Append('\n');
            }
            fullText.Append(text);
        }

        return new OcrResult(fullText.ToString(), results, "RapidOCR-PP-OCRv4", sw.Elapsed.TotalMilliseconds);
    }

    private List<ScreenRect> DetectTextBoxes(byte[] bgra, int width, int height)
    {
        double scale = Math.Min(1.0, (double)DetMaxSide / Math.Max(width, height));
        int detW = Math.Max(32, ((int)Math.Round(width * scale) + 31) / 32 * 32);
        int detH = Math.Max(32, ((int)Math.Round(height * scale) + 31) / 32 * 32);

        var input = new DenseTensor<float>([1, 3, detH, detW]);
        FillResizedNormalizedChw(bgra, width, height, detW, detH, input, DetMean, DetStd, swapRb: true);

        string inputName = _detSession!.InputMetadata.Keys.First();
        using var outputs = _detSession.Run([NamedOnnxValue.CreateFromTensor(inputName, input)]);
        Tensor<float> probMap = outputs.First().AsTensor<float>();

        int mapH = probMap.Dimensions[2];
        int mapW = probMap.Dimensions[3];
        var visited = new bool[mapW * mapH];
        var stack = new Stack<int>(128);
        var rects = new List<ScreenRect>(16);

        double invScaleX = (double)width / mapW;
        double invScaleY = (double)height / mapH;

        for (int y = 0; y < mapH; y++)
        {
            for (int x = 0; x < mapW; x++)
            {
                int idx = y * mapW + x;
                if (visited[idx] || probMap[0, 0, y, x] < DetThreshold)
                {
                    continue;
                }

                int minX = x, maxX = x, minY = y, maxY = y, area = 0;
                visited[idx] = true;
                stack.Push(idx);

                while (stack.Count > 0)
                {
                    int cur = stack.Pop();
                    int cx = cur % mapW;
                    int cy = cur / mapW;
                    area++;
                    if (cx < minX) minX = cx;
                    if (cx > maxX) maxX = cx;
                    if (cy < minY) minY = cy;
                    if (cy > maxY) maxY = cy;

                    if (cx > 0) TryPush(cx - 1, cy);
                    if (cx + 1 < mapW) TryPush(cx + 1, cy);
                    if (cy > 0) TryPush(cx, cy - 1);
                    if (cy + 1 < mapH) TryPush(cx, cy + 1);
                }

                if (area < 6 || maxX - minX < 3 || maxY - minY < 2)
                {
                    continue;
                }

                double bw = (maxX - minX + 1) * invScaleX;
                double bh = (maxY - minY + 1) * invScaleY;
                double pad = Math.Min(bw, bh) * (DetBoxUnclipRatio - 1.0) * 0.5;
                double rx = Math.Max(0, minX * invScaleX - pad);
                double ry = Math.Max(0, minY * invScaleY - pad);
                double rw = Math.Min(width - rx, bw + pad * 2);
                double rh = Math.Min(height - ry, bh + pad * 2);
                if (rw >= 6 && rh >= 6)
                {
                    rects.Add(new ScreenRect(rx, ry, rw, rh));
                }
            }
        }

        rects.Sort(static (a, b) => Math.Abs(a.Y - b.Y) < 8 ? a.X.CompareTo(b.X) : a.Y.CompareTo(b.Y));
        return rects;

        void TryPush(int nx, int ny)
        {
            int nIdx = ny * mapW + nx;
            if (!visited[nIdx] && probMap[0, 0, ny, nx] >= DetThreshold)
            {
                visited[nIdx] = true;
                stack.Push(nIdx);
            }
        }
    }

    private bool IsUpsideDown180(byte[] patchBgra, int width, int height)
    {
        var input = new DenseTensor<float>([1, 3, ClsHeight, ClsWidth]);
        FillResizedNormalizedChw(patchBgra, width, height, ClsWidth, ClsHeight, input, HalfMeanStd, HalfMeanStd, swapRb: false);

        string inputName = _clsSession!.InputMetadata.Keys.First();
        using var outputs = _clsSession.Run([NamedOnnxValue.CreateFromTensor(inputName, input)]);
        Tensor<float> logits = outputs.First().AsTensor<float>();
        // Class index 1 corresponds to 180-degree rotated text in PP-OCRv4 cls.
        return logits.Dimensions.Length >= 2 && logits.Dimensions[1] >= 2 && logits[0, 1] > 0.90f;
    }

    private (string Text, double Confidence) RecognizeLine(byte[] patchBgra, int width, int height)
    {
        int recW = Math.Clamp((int)Math.Ceiling((double)width * RecHeight / Math.Max(1, height)), 16, RecMaxWidth);
        var input = new DenseTensor<float>([1, 3, RecHeight, recW]);
        FillResizedNormalizedChw(patchBgra, width, height, recW, RecHeight, input, HalfMeanStd, HalfMeanStd, swapRb: false);

        string inputName = _recSession!.InputMetadata.Keys.First();
        using var outputs = _recSession.Run([NamedOnnxValue.CreateFromTensor(inputName, input)]);
        Tensor<float> probs = outputs.First().AsTensor<float>();

        int timeSteps = probs.Dimensions[1];
        int numClasses = probs.Dimensions[2];
        var sb = new StringBuilder(timeSteps);
        int prevIndex = 0;
        double confSum = 0;
        int charCount = 0;

        for (int t = 0; t < timeSteps; t++)
        {
            int bestIdx = 0;
            float bestScore = probs[0, t, 0];
            for (int c = 1; c < numClasses; c++)
            {
                float s = probs[0, t, c];
                if (s > bestScore)
                {
                    bestScore = s;
                    bestIdx = c;
                }
            }

            if (bestIdx != 0 && bestIdx != prevIndex && bestIdx < _dictionary.Length)
            {
                sb.Append(_dictionary[bestIdx]);
                confSum += bestScore;
                charCount++;
            }

            prevIndex = bestIdx;
        }

        double confidence = charCount > 0 ? Math.Clamp(confSum / charCount, 0.0, 1.0) : 0.0;
        return (sb.ToString().Trim(), confidence);
    }

    private async Task<OcrResult> RunWindowsMediaOcrFallbackAsync(
        byte[] bgra,
        int width,
        int height,
        int offsetX,
        int offsetY,
        Stopwatch sw,
        CancellationToken ct)
    {
        OcrEngine? engine = CreateWindowsOcrEngine(out string langLog);
        if (engine is null)
        {
            _log.Write(
                LogLevel.Warning,
                nameof(RapidOcrEngine),
                $"Windows.Media.Ocr unavailable: {langLog}");
            return new OcrResult(string.Empty, [], "Windows.Media.Ocr (unavailable)", sw.Elapsed.TotalMilliseconds);
        }

        if (!_loggedWinOcrConfidenceGap)
        {
            _loggedWinOcrConfidenceGap = true;
            _log.Write(
                LogLevel.Warning,
                nameof(RapidOcrEngine),
                $"Using Windows.Media.Ocr fallback ({langLog}). Note: Windows.Media.Ocr does NOT expose per-line/word confidence scores; OcrTextBox.Confidence is set to double.NaN.");
        }

        using var bitmap = SoftwareBitmap.CreateCopyFromBuffer(
            bgra.AsBuffer(),
            BitmapPixelFormat.Bgra8,
            width,
            height,
            BitmapAlphaMode.Premultiplied);

        ct.ThrowIfCancellationRequested();
        var recognized = await engine.RecognizeAsync(bitmap).AsTask(ct).ConfigureAwait(false);
        var boxes = new List<OcrTextBox>(recognized.Lines.Count);
        foreach (var line in recognized.Lines)
        {
            double minX = double.PositiveInfinity;
            double minY = double.PositiveInfinity;
            double maxX = double.NegativeInfinity;
            double maxY = double.NegativeInfinity;

            foreach (var word in line.Words)
            {
                var r = word.BoundingRect;
                if (r.X < minX) minX = r.X;
                if (r.Y < minY) minY = r.Y;
                if (r.X + r.Width > maxX) maxX = r.X + r.Width;
                if (r.Y + r.Height > maxY) maxY = r.Y + r.Height;
            }

            ScreenRect bounds = double.IsFinite(minX) && maxX > minX && maxY > minY
                ? new ScreenRect(minX + offsetX, minY + offsetY, maxX - minX, maxY - minY)
                : new ScreenRect(offsetX, offsetY, width, height);

            // Windows.Media.Ocr does not report recognition confidence; record NaN explicitly.
            boxes.Add(new OcrTextBox(line.Text, bounds, double.NaN));
        }

        return new OcrResult(recognized.Text, boxes, "Windows.Media.Ocr (no-confidence)", sw.Elapsed.TotalMilliseconds);
    }

    private OcrEngine? CreateWindowsOcrEngine(out string status)
    {
        var installed = OcrEngine.AvailableRecognizerLanguages;
        int packCount = installed.Count;

        string? preferredTag = _config?.PreferredLanguageTag;
        if (!string.IsNullOrWhiteSpace(preferredTag))
        {
            var preferred = new Language(preferredTag);
            if (OcrEngine.IsLanguageSupported(preferred))
            {
                var created = OcrEngine.TryCreateFromLanguage(preferred);
                if (created is not null)
                {
                    status = $"language={preferred.LanguageTag}, installedPacks={packCount}";
                    return created;
                }
            }

            _log.Write(
                LogLevel.Warning,
                nameof(RapidOcrEngine),
                $"Preferred OCR language pack '{preferredTag}' is not installed (available packs: {packCount}). Falling back to user profile language.");
        }

        var profileEngine = OcrEngine.TryCreateFromUserProfileLanguages();
        if (profileEngine is not null)
        {
            status = $"language={profileEngine.RecognizerLanguage.LanguageTag}, installedPacks={packCount}";
            return profileEngine;
        }

        if (packCount > 0)
        {
            var fallback = OcrEngine.TryCreateFromLanguage(installed[0]);
            if (fallback is not null)
            {
                status = $"language={installed[0].LanguageTag} (fallback), installedPacks={packCount}";
                return fallback;
            }
        }

        status = "no OCR language packs installed (install via Windows Settings -> Time & language -> Language & region)";
        return null;
    }

    private static void FillResizedNormalizedChw(
        byte[] bgra,
        int srcW,
        int srcH,
        int dstW,
        int dstH,
        DenseTensor<float> tensor,
        float[] mean,
        float[] std,
        bool swapRb)
    {
        for (int y = 0; y < dstH; y++)
        {
            int sy = Math.Min(srcH - 1, y * srcH / dstH);
            int rowOff = sy * srcW * 4;
            for (int x = 0; x < dstW; x++)
            {
                int sx = Math.Min(srcW - 1, x * srcW / dstW);
                int idx = rowOff + sx * 4;
                float b = bgra[idx] / 255f;
                float g = bgra[idx + 1] / 255f;
                float r = bgra[idx + 2] / 255f;
                float c0 = swapRb ? r : b;
                float c2 = swapRb ? b : r;

                tensor[0, 0, y, x] = (c0 - mean[0]) / std[0];
                tensor[0, 1, y, x] = (g - mean[1]) / std[1];
                tensor[0, 2, y, x] = (c2 - mean[2]) / std[2];
            }
        }
    }

    private static byte[] Rotate180Bgra(byte[] src, int width, int height)
    {
        byte[] dst = new byte[src.Length];
        int pixels = width * height;
        for (int i = 0; i < pixels; i++)
        {
            int si = i * 4;
            int di = (pixels - 1 - i) * 4;
            dst[di] = src[si];
            dst[di + 1] = src[si + 1];
            dst[di + 2] = src[si + 2];
            dst[di + 3] = src[si + 3];
        }
        return dst;
    }

    private static byte[] CropToBgra(
        ReadOnlySpan<byte> pixels,
        int width,
        int height,
        bool isBgra,
        ScreenRect? roiPx,
        out int cropX,
        out int cropY,
        out int cropW,
        out int cropH)
    {
        cropX = 0;
        cropY = 0;
        cropW = width;
        cropH = height;

        if (roiPx is ScreenRect roi && !roi.IsEmpty)
        {
            cropX = Math.Clamp((int)Math.Floor(roi.MinX), 0, width - 1);
            cropY = Math.Clamp((int)Math.Floor(roi.MinY), 0, height - 1);
            cropW = Math.Clamp((int)Math.Ceiling(roi.MaxX) - cropX, 1, width - cropX);
            cropH = Math.Clamp((int)Math.Ceiling(roi.MaxY) - cropY, 1, height - cropY);
        }

        byte[] output = new byte[checked(cropW * cropH * 4)];
        int srcStride = width * 4;
        int dstStride = cropW * 4;

        for (int y = 0; y < cropH; y++)
        {
            int srcRow = (cropY + y) * srcStride + cropX * 4;
            int dstRow = y * dstStride;
            if (isBgra)
            {
                pixels.Slice(srcRow, dstStride).CopyTo(output.AsSpan(dstRow, dstStride));
            }
            else
            {
                for (int x = 0; x < cropW; x++)
                {
                    int si = srcRow + x * 4;
                    int di = dstRow + x * 4;
                    output[di] = pixels[si + 2];     // B
                    output[di + 1] = pixels[si + 1]; // G
                    output[di + 2] = pixels[si];     // R
                    output[di + 3] = pixels[si + 3]; // A
                }
            }
        }

        return output;
    }

    private static bool VerifyFileAuthenticode(string filePath)
    {
        // WINTRUST_ACTION_GENERIC_VERIFY_V2 = {00AAC56B-CD44-11d0-8CC2-00C04FC295EE}
        Guid actionId = new("00AAC56B-CD44-11d0-8CC2-00C04FC295EE");
        unsafe
        {
            fixed (char* pathPtr = filePath)
            {
                var fileInfo = new WINTRUST_FILE_INFO
                {
                    CbStruct = (uint)sizeof(WINTRUST_FILE_INFO),
                    PcwszFilePath = pathPtr,
                };

                var trustData = new WINTRUST_DATA
                {
                    CbStruct = (uint)sizeof(WINTRUST_DATA),
                    DwUIChoice = 2,          // WTD_UI_NONE
                    FdwRevocationChecks = 0, // WTD_REVOKE_NONE
                    DwUnionChoice = 1,       // WTD_CHOICE_FILE
                    PFile = &fileInfo,
                    DwStateAction = 0,       // WTD_STATEACTION_IGNORE
                    DwProvFlags = 0x00000080 // WTD_CACHE_ONLY_URL_RETRIEVAL
                };

                int status = WinVerifyTrust(new nint(-1), &actionId, &trustData);
                return status == 0;
            }
        }
    }

    private void DisposeSessions()
    {
        _clsSession?.Dispose();
        _clsSession = null;
        _recSession?.Dispose();
        _recSession = null;
        _detSession?.Dispose();
        _detSession = null;
    }

    /// <inheritdoc />
    public void Dispose()
    {
        lock (_initLock)
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;
            DisposeSessions();
        }
        GC.SuppressFinalize(this);
    }

    [StructLayout(LayoutKind.Sequential)]
    private unsafe struct WINTRUST_FILE_INFO
    {
        public uint CbStruct;
        public char* PcwszFilePath;
        public nint HFile;
        public Guid* PgKnownSubject;
    }

    [StructLayout(LayoutKind.Sequential)]
    private unsafe struct WINTRUST_DATA
    {
        public uint CbStruct;
        public nint PPolicyCallbackData;
        public nint PSIPClientData;
        public uint DwUIChoice;
        public uint FdwRevocationChecks;
        public uint DwUnionChoice;
        public WINTRUST_FILE_INFO* PFile;
        public uint DwStateAction;
        public nint HStateData;
        public char* PwszURLReference;
        public uint DwProvFlags;
        public uint DwUIContext;
        public nint PSignatureSettings;
    }

    [LibraryImport("wintrust.dll")]
    private static unsafe partial int WinVerifyTrust(nint hwnd, Guid* pgActionID, WINTRUST_DATA* pWVTData);
}
