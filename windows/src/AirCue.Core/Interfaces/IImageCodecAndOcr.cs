using AirCue.Core.Domain;

namespace AirCue.Core.Interfaces;

/// <summary>
/// OS abstraction #9: WIC/managed PNG/JPEG/RGBA codec, downsampled luma grids
/// (<c>320×200</c>/<c>160×120</c>/<c>88×48</c>), <c>32×12</c> header fingerprint,
/// and RapidOCR PP-OCRv4 ONNX (pinned SHA-256 weights + Authenticode check on <c>onnxruntime.dll</c>)
/// with <c>Windows.Media.Ocr</c> fallback.
/// </summary>
public interface IImageCodecAndOcr
{
    /// <summary>Encodes <paramref name="frame"/> to JPEG, optionally downscaling so the longest side ≤ <paramref name="maxDimension"/>.</summary>
    byte[] EncodeJpeg(PictureFrame frame, int maxDimension, double quality = 0.72);

    /// <summary>Encodes an RGBA8 buffer to PNG bytes.</summary>
    byte[] EncodePng(ReadOnlySpan<byte> rgbaPixels, int width, int height);

    /// <summary>Decodes PNG/JPEG bytes into tightly packed RGBA8 pixels.</summary>
    byte[] DecodeToRgba(ReadOnlySpan<byte> encodedBytes, out int width, out int height);

    /// <summary>
    /// Computes an 8-bit grayscale luma grid resized to <paramref name="targetWidth"/> × <paramref name="targetHeight"/>.
    /// </summary>
    byte[] ComputeLuma(
        ReadOnlySpan<byte> pixels,
        int width,
        int height,
        int targetWidth,
        int targetHeight,
        bool isBgra = false);

    /// <summary>Computes a quantized 32×12 <see cref="HeaderVisualFingerprint"/> for recipient-switch checks.</summary>
    HeaderVisualFingerprint? ComputeHeaderFingerprint(
        PictureFrame frame,
        ScreenRect? sampleRectPx = null);

    /// <summary>Crops a native 1:1 RGBA8 ROI rectangle from a pixel buffer.</summary>
    byte[] CropRgbaRoi(
        ReadOnlySpan<byte> pixels,
        int width,
        int height,
        ScreenRect roiPx,
        out int outWidth,
        out int outHeight,
        bool isBgra = false);

    /// <summary>Runs OCR on <paramref name="frame"/> (or an ROI subset) returning text boxes and confidence scores.</summary>
    Task<OcrResult> RecognizeTextAsync(
        PictureFrame frame,
        ScreenRect? roiPx = null,
        CancellationToken ct = default);
}
