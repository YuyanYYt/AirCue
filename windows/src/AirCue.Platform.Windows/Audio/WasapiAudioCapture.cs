using System.Runtime.InteropServices;
using System.Security.Cryptography;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Platform.Windows.Input;
using Microsoft.Win32;

namespace AirCue.Platform.Windows.Audio;

/// <summary>
/// Shared-mode Windows 11 WASAPI microphone capture (<c>IAudioClient</c> / <c>IAudioCaptureClient</c>)
/// delivering 32ms guaranteed even-byte mono PCM16 frames (resampled cleanly to the requested rate,
/// default 16kHz), bounded backpressure queueing, zero-frame preemption detection with exponential
/// backoff, Bluetooth HFP degradation heuristic, microphone privacy checks, and synchronous purge.
/// </summary>
public sealed class WasapiAudioCapture : IAudioCaptureAndGuard, IDisposable
{
    /// <summary>Target capture frame duration in milliseconds (32ms = 512 samples @ 16kHz).</summary>
    public const int FrameDurationMs = 32;

    /// <summary>Maximum number of queued 32ms frames (~2.05 seconds) before dropping oldest.</summary>
    public const int MaxQueuedFrames = 64;

    private const uint ClsctxAll = 23;
    private const uint StgmRead = 0;
    private const uint AudclntStreamFlagsEventCallback = 0x00040000;
    private const uint AudclntBufferFlagsSilent = 0x00000002;
    private const int AudclntEDeviceInvalidated = unchecked((int)0x88890004);
    private const int AudclntEResourcesInvalidated = unchecked((int)0x88890026);
    private const int RpcEChangedMode = unchecked((int)0x80010106);
    private const uint CoinitMultithreaded = 0x0;
    private const uint WaitObject0 = 0x0;
    private const int WaveFormatPcm = 1;
    private const int WaveFormatIeeeFloat = 3;
    private const int WaveFormatExtensible = 0xFFFE;
    private const int ConsecutiveZeroFramePreemptionThreshold = 15;

    private static readonly Guid ClsidMmDeviceEnumerator = new("BCDE0395-E52F-467C-8E3D-C4579291692E");
    private static readonly Guid IidIAudioClient = new("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2");
    private static readonly Guid IidIAudioCaptureClient = new("C8ADBD64-E71E-48A0-A4DE-185C395CD317");
    private static readonly Guid IidIAudioEndpointVolume = new("5CDF2C82-841E-4546-9722-0CF74078229A");
    private static readonly Guid KsdDataFormatSubtypePcm = new("00000001-0000-0010-8000-00AA00389B71");
    private static readonly Guid KsdDataFormatSubtypeIeeeFloat = new("00000003-0000-0010-8000-00AA00389B71");
    private static readonly PropertyKey PkeyDeviceFriendlyName = new(new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0"), 14);

    private readonly AudioGuard _guard;
    private readonly INanoClock _clock;
    private readonly ILogSink _log;
    private readonly string? _pinnedAsrModelPath;
    private readonly string? _pinnedAsrModelSha256Hex;

    private readonly Lock _lifecycleLock = new();
    private readonly Lock _queueLock = new();
    private readonly Queue<AudioFrameItem> _frameQueue = new(MaxQueuedFrames);
    private readonly AutoResetEvent _queueAvailable = new(false);
    private readonly Pcm16Resampler _resampler = new();

    private CancellationTokenSource? _captureCts;
    private Thread? _captureThread;
    private Thread? _dispatchThread;
    private Pcm16FrameCallback? _onFrame;
    private volatile bool _isCapturing;
    private volatile bool _speechActive;
    private int _sampleRateHz = 16000;
    private long _droppedBackpressureFrames;
    private bool _threadsExited = true;
    private bool _disposed;

    /// <summary>Updates whether assistant/user speech barge-in is currently active during capture suppression checks.</summary>
    public void SetSpeechActive(bool active) => _speechActive = active;

    /// <summary>Raised when consecutive zero-frame reads or device invalidation indicate preemption.</summary>
    public event Action<string>? PreemptionDetected;

    /// <summary>Raised when the active capture endpoint triggers the Bluetooth HFP degradation heuristic.</summary>
    public event Action<BluetoothHfpAssessment>? BluetoothHfpDetected;

    /// <inheritdoc />
    public event Action<AudioIntakeSuppressionReason>? SuppressionChanged
    {
        add => _guard.SuppressionChanged += value;
        remove => _guard.SuppressionChanged -= value;
    }

    /// <inheritdoc />
    public bool IsCapturing => _isCapturing;

    /// <inheritdoc />
    public int SampleRateHz => Volatile.Read(ref _sampleRateHz);

    /// <summary>Count of queued frames dropped due to downstream backpressure.</summary>
    public long DroppedBackpressureFrames => Interlocked.Read(ref _droppedBackpressureFrames);

    /// <summary>Initializes a new WASAPI shared-mode audio capture instance.</summary>
    public WasapiAudioCapture(
        PhysicalTypingGate? typingGate = null,
        Func<bool>? isSecureOrLocked = null,
        INanoClock? clock = null,
        ILogSink? log = null,
        string? pinnedAsrModelPath = null,
        string? pinnedAsrModelSha256Hex = null)
    {
        _clock = clock ?? SystemNanoClock.Shared;
        _log = log ?? NullLogSink.Instance;
        _pinnedAsrModelPath = pinnedAsrModelPath;
        _pinnedAsrModelSha256Hex = pinnedAsrModelSha256Hex;
        _guard = new AudioGuard(
            typingGate ?? new PhysicalTypingGate(clock: _clock),
            isSecureOrLocked,
            PurgeBufferedAudio);
    }

    /// <inheritdoc />
    public Task<MicPrivacyStatus> GetMicPrivacyStatusAsync(CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        return Task.Run(() =>
        {
            ct.ThrowIfCancellationRequested();
            bool hasAccess = CheckMicrophonePrivacyRegistry();
            bool isMuted = false;
            string? deviceName = null;
            BluetoothHfpAssessment hfp = BluetoothHfpAssessment.None;

            int coInit = NativeMethods.CoInitializeEx(nint.Zero, CoinitMultithreaded);
            bool uninit = coInit is 0 or 1;
            try
            {
                if (TryGetDefaultCaptureDevice(out IMMDevice? device) && device is not null)
                {
                    try
                    {
                        device.GetId(out string devId);
                        deviceName = ReadFriendlyName(device);
                        isMuted = ReadEndpointMute(device);

                        int nativeRate = 0;
                        int nativeChannels = 0;
                        if (TryActivateAudioClient(device, out IAudioClient? client) && client is not null)
                        {
                            try
                            {
                                if (client.GetMixFormat(out nint fmtPtr) == 0 && fmtPtr != nint.Zero)
                                {
                                    try
                                    {
                                        WaveFormatInfo fmt = WaveFormatInfo.Parse(fmtPtr);
                                        nativeRate = fmt.SampleRate;
                                        nativeChannels = fmt.Channels;
                                    }
                                    finally
                                    {
                                        Marshal.FreeCoTaskMem(fmtPtr);
                                    }
                                }
                            }
                            finally
                            {
                                Marshal.ReleaseComObject(client);
                            }
                        }

                        hfp = BluetoothHfpNotice.Evaluate(deviceName, devId, nativeRate, nativeChannels);
                    }
                    finally
                    {
                        Marshal.ReleaseComObject(device);
                    }
                }
            }
            catch (COMException ex)
            {
                _log.Write(LogLevel.Warning, nameof(WasapiAudioCapture), $"WASAPI mic status query failed (0x{ex.HResult:X8}).");
            }
            finally
            {
                if (uninit && coInit != RpcEChangedMode)
                {
                    NativeMethods.CoUninitialize();
                }
            }

            string? warning = !hasAccess
                ? "Windows 麦克风隐私权限已关闭，请在系统设置 -> 隐私和安全性 -> 麦克风中开启。"
                : hfp.IsBluetoothHfp
                    ? hfp.UserNotice
                    : isMuted
                        ? "当前默认麦克风处于静音状态。"
                        : null;

            return new MicPrivacyStatus(
                HasAccess: hasAccess,
                IsMuted: isMuted,
                IsBluetoothHfp: hfp.IsBluetoothHfp,
                DeviceName: deviceName,
                WarningMessage: warning);
        }, ct);
    }

    /// <inheritdoc />
    public AudioIntakeSuppressionReason EvaluateSuppression(bool speechActive) =>
        _guard.EvaluateSuppression(speechActive);

    /// <inheritdoc />
    public Task StartCaptureAsync(
        int targetSampleRateHz,
        Pcm16FrameCallback onFrame,
        CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(onFrame);
        if (targetSampleRateHz is < 8000 or > 48000)
        {
            throw new ArgumentOutOfRangeException(nameof(targetSampleRateHz), "Sample rate must be between 8000 and 48000 Hz.");
        }

        ct.ThrowIfCancellationRequested();
        lock (_lifecycleLock)
        {
            if (_isCapturing)
            {
                return Task.CompletedTask;
            }

            PurgeBufferedAudio();
            Volatile.Write(ref _sampleRateHz, targetSampleRateHz);
            _onFrame = onFrame;
            _captureCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            _isCapturing = true;

            CancellationToken loopToken = _captureCts.Token;
            _dispatchThread = new Thread(() => DispatchLoop(loopToken))
            {
                Name = "AirCue.WasapiDispatch",
                IsBackground = true,
            };
            _dispatchThread.Start();

            _captureThread = new Thread(() => CaptureLoop(targetSampleRateHz, loopToken))
            {
                Name = "AirCue.WasapiCaptureMTA",
                IsBackground = true,
                Priority = ThreadPriority.AboveNormal,
            };
            _captureThread.SetApartmentState(ApartmentState.MTA);
            _captureThread.Start();
        }

        return Task.CompletedTask;
    }

    /// <inheritdoc />
    public Task StopCaptureAsync(CancellationToken ct = default)
    {
        _ = ct;
        StopInternal();
        return Task.CompletedTask;
    }

    /// <inheritdoc />
    public void PurgeBufferedAudio()
    {
        lock (_queueLock)
        {
            while (_frameQueue.Count > 0)
            {
                AudioFrameItem item = _frameQueue.Dequeue();
                CryptographicOperations.ZeroMemory(item.Pcm16Bytes);
            }
            _resampler.Reset();
        }
    }

    /// <inheritdoc />
    public bool TryGetPinnedLocalAsrModel(out string? modelPath, out string? expectedSha256Hex)
    {
        if (!string.IsNullOrWhiteSpace(_pinnedAsrModelPath)
            && !string.IsNullOrWhiteSpace(_pinnedAsrModelSha256Hex)
            && _pinnedAsrModelSha256Hex.Length == 64
            && _pinnedAsrModelSha256Hex.All(Uri.IsHexDigit))
        {
            modelPath = _pinnedAsrModelPath;
            expectedSha256Hex = _pinnedAsrModelSha256Hex;
            return true;
        }

        modelPath = null;
        expectedSha256Hex = null;
        return false;
    }

    /// <inheritdoc />
    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        StopInternal();
        PurgeBufferedAudio();
        _disposed = true;
        if (_threadsExited)
        {
            _queueAvailable.Dispose();
        }
    }

    private void StopInternal()
    {
        CancellationTokenSource? cts;
        Thread? capture;
        Thread? dispatch;
        lock (_lifecycleLock)
        {
            cts = _captureCts;
            capture = _captureThread;
            dispatch = _dispatchThread;
            _captureCts = null;
            _captureThread = null;
            _dispatchThread = null;
            _isCapturing = false;
        }

        if (cts is not null)
        {
            cts.Cancel();
            _queueAvailable.Set();
        }

        bool captureExited = true;
        if (capture is not null && Thread.CurrentThread != capture)
        {
            captureExited = capture.Join(TimeSpan.FromSeconds(3));
        }

        bool dispatchExited = true;
        if (dispatch is not null && Thread.CurrentThread != dispatch)
        {
            dispatchExited = dispatch.Join(TimeSpan.FromSeconds(3));
        }

        _threadsExited = captureExited && dispatchExited;
        if (_threadsExited)
        {
            cts?.Dispose();
        }
        else
        {
            _log.Write(
                LogLevel.Warning,
                nameof(WasapiAudioCapture),
                $"WASAPI stop timed out (captureExited={captureExited}, dispatchExited={dispatchExited}); deferring CTS/WaitHandle disposal.");
        }
        PurgeBufferedAudio();
    }

    private void CaptureLoop(int targetSampleRateHz, CancellationToken ct)
    {
        int coInit = NativeMethods.CoInitializeEx(nint.Zero, CoinitMultithreaded);
        bool uninit = coInit is 0 or 1;
        int backoffMs = 100;

        try
        {
            while (!ct.IsCancellationRequested)
            {
                try
                {
                    bool preempted = RunSingleCaptureSession(targetSampleRateHz, ct);
                    if (ct.IsCancellationRequested)
                    {
                        break;
                    }

                    if (preempted)
                    {
                        EmitPreemptionWarning($"Zero-frame preemption or device invalidation detected; backing off {backoffMs}ms.");
                    }
                }
                catch (COMException ex) when (ex.HResult is AudclntEDeviceInvalidated or AudclntEResourcesInvalidated)
                {
                    EmitPreemptionWarning($"Audio endpoint invalidated (0x{ex.HResult:X8}); backing off {backoffMs}ms.");
                }
                catch (COMException ex)
                {
                    _log.Write(LogLevel.Warning, nameof(WasapiAudioCapture), $"WASAPI capture session failed (0x{ex.HResult:X8}); retrying in {backoffMs}ms.");
                }

                if (ct.WaitHandle.WaitOne(backoffMs))
                {
                    break;
                }
                backoffMs = Math.Min(backoffMs * 2, 3000);
            }
        }
        finally
        {
            _isCapturing = false;
            if (uninit && coInit != RpcEChangedMode)
            {
                NativeMethods.CoUninitialize();
            }
        }
    }

    private bool RunSingleCaptureSession(int targetSampleRateHz, CancellationToken ct)
    {
        if (!TryGetDefaultCaptureDevice(out IMMDevice? device) || device is null)
        {
            return true;
        }

        IAudioClient? client = null;
        IAudioCaptureClient? captureClient = null;
        nint mixFormatPtr = nint.Zero;
        using var sampleEvent = new AutoResetEvent(false);

        try
        {
            device.GetId(out string devId);
            string friendlyName = ReadFriendlyName(device);
            if (!TryActivateAudioClient(device, out client) || client is null)
            {
                return true;
            }

            int hr = client.GetMixFormat(out mixFormatPtr);
            if (hr != 0 || mixFormatPtr == nint.Zero)
            {
                return true;
            }

            WaveFormatInfo fmt = WaveFormatInfo.Parse(mixFormatPtr);
            BluetoothHfpAssessment hfp = BluetoothHfpNotice.Evaluate(friendlyName, devId, fmt.SampleRate, fmt.Channels);
            if (hfp.IsBluetoothHfp)
            {
                BluetoothHfpDetected?.Invoke(hfp);
            }

            // 100ms shared-mode ring buffer (3+ × 32ms target frames).
            const long bufferDurationHns = 1_000_000;
            hr = client.Initialize(
                AudioClientShareMode.Shared,
                AudclntStreamFlagsEventCallback,
                bufferDurationHns,
                0,
                mixFormatPtr,
                nint.Zero);
            if (hr != 0)
            {
                Marshal.ThrowExceptionForHR(hr);
            }

            hr = client.SetEventHandle(sampleEvent.SafeWaitHandle.DangerousGetHandle());
            if (hr != 0)
            {
                Marshal.ThrowExceptionForHR(hr);
            }

            Guid capIid = IidIAudioCaptureClient;
            hr = client.GetService(ref capIid, out object capObj);
            if (hr != 0)
            {
                Marshal.ThrowExceptionForHR(hr);
            }
            captureClient = (IAudioCaptureClient)capObj;

            // Exactly 32ms per emitted PCM16 frame (e.g. 512 mono samples = 1024 bytes at 16kHz).
            int chunkSamples = Math.Max(1, (targetSampleRateHz * FrameDurationMs) / 1000);
            int chunkBytes = chunkSamples * 2; // Always guaranteed even.
            byte[] pendingFrame = new byte[chunkBytes];
            int pendingOffset = 0;
            int consecutiveZeroReads = 0;
            byte[] scratch = [];
            WaitHandle[] waitHandles = [sampleEvent, ct.WaitHandle];

            hr = client.Start();
            if (hr != 0)
            {
                Marshal.ThrowExceptionForHR(hr);
            }

            try
            {
                while (!ct.IsCancellationRequested)
                {
                    int signaled = WaitHandle.WaitAny(waitHandles, 100);
                    if (signaled == 1 || ct.IsCancellationRequested)
                    {
                        return false;
                    }

                    bool readAny = false;
                    while (true)
                    {
                        hr = captureClient.GetNextPacketSize(out uint packetFrames);
                        if (hr == AudclntEDeviceInvalidated || hr == AudclntEResourcesInvalidated)
                        {
                            return true;
                        }
                        if (hr != 0 || packetFrames == 0)
                        {
                            break;
                        }

                        hr = captureClient.GetBuffer(
                            out nint dataPtr,
                            out uint numFrames,
                            out uint flags,
                            out _,
                            out _);
                        if (hr == AudclntEDeviceInvalidated || hr == AudclntEResourcesInvalidated)
                        {
                            return true;
                        }
                        if (hr != 0)
                        {
                            break;
                        }

                        try
                        {
                            if (numFrames > 0)
                            {
                                readAny = true;
                                consecutiveZeroReads = 0;
                                bool silent = (flags & AudclntBufferFlagsSilent) != 0 || dataPtr == nint.Zero;
                                int byteCount = (int)numFrames * fmt.BlockAlign;
                                if (scratch.Length < byteCount)
                                {
                                    scratch = new byte[byteCount];
                                }

                                if (silent)
                                {
                                    Array.Clear(scratch, 0, byteCount);
                                }
                                else
                                {
                                    Marshal.Copy(dataPtr, scratch, 0, byteCount);
                                }

                                byte[] resampled;
                                lock (_queueLock)
                                {
                                    resampled = _resampler.ResampleToMonoPcm16(
                                        scratch.AsSpan(0, byteCount),
                                        fmt,
                                        targetSampleRateHz);
                                }

                                int offset = 0;
                                while (offset < resampled.Length)
                                {
                                    int take = Math.Min(chunkBytes - pendingOffset, resampled.Length - offset);
                                    // Keep sample alignment even at all times.
                                    take &= ~1;
                                    if (take == 0)
                                    {
                                        break;
                                    }

                                    Buffer.BlockCopy(resampled, offset, pendingFrame, pendingOffset, take);
                                    pendingOffset += take;
                                    offset += take;

                                    if (pendingOffset == chunkBytes)
                                    {
                                        byte[] frameCopy = new byte[chunkBytes];
                                        Buffer.BlockCopy(pendingFrame, 0, frameCopy, 0, chunkBytes);
                                        EnqueueFrame(new AudioFrameItem(frameCopy, targetSampleRateHz, _clock.NowUptimeNs));
                                        pendingOffset = 0;
                                    }
                                }
                            }
                        }
                        finally
                        {
                            _ = captureClient.ReleaseBuffer(numFrames);
                        }
                    }

                    if (!readAny)
                    {
                        consecutiveZeroReads++;
                        if (consecutiveZeroReads >= ConsecutiveZeroFramePreemptionThreshold)
                        {
                            return true;
                        }
                    }
                }
            }
            finally
            {
                _ = client.Stop();
            }

            return false;
        }
        finally
        {
            if (mixFormatPtr != nint.Zero)
            {
                Marshal.FreeCoTaskMem(mixFormatPtr);
            }
            if (captureClient is not null)
            {
                Marshal.ReleaseComObject(captureClient);
            }
            if (client is not null)
            {
                Marshal.ReleaseComObject(client);
            }
            Marshal.ReleaseComObject(device);
        }
    }

    private void EnqueueFrame(AudioFrameItem item)
    {
        lock (_queueLock)
        {
            if (_frameQueue.Count >= MaxQueuedFrames)
            {
                AudioFrameItem dropped = _frameQueue.Dequeue();
                CryptographicOperations.ZeroMemory(dropped.Pcm16Bytes);
                Interlocked.Increment(ref _droppedBackpressureFrames);
            }
            _frameQueue.Enqueue(item);
        }
        _queueAvailable.Set();
    }

    private void DispatchLoop(CancellationToken ct)
    {
        WaitHandle[] waits = [_queueAvailable, ct.WaitHandle];
        while (!ct.IsCancellationRequested)
        {
            int idx = WaitHandle.WaitAny(waits, 100);
            if (idx == 1 || ct.IsCancellationRequested)
            {
                return;
            }

            while (!ct.IsCancellationRequested)
            {
                AudioFrameItem item;
                lock (_queueLock)
                {
                    if (_frameQueue.Count == 0)
                    {
                        break;
                    }
                    item = _frameQueue.Dequeue();
                }

                try
                {
                    AudioIntakeSuppressionReason suppression = _guard.EvaluateSuppression(speechActive: _speechActive);
                    if (suppression == AudioIntakeSuppressionReason.None && (item.Pcm16Bytes.Length & 1) == 0)
                    {
                        _onFrame?.Invoke(item.Pcm16Bytes, item.SampleRateHz, item.UptimeNs);
                    }
                }
                finally
                {
                    CryptographicOperations.ZeroMemory(item.Pcm16Bytes);
                }
            }
        }
    }

    private void EmitPreemptionWarning(string message)
    {
        _log.Write(LogLevel.Warning, nameof(WasapiAudioCapture), message);
        PreemptionDetected?.Invoke(message);
    }

    private static bool CheckMicrophonePrivacyRegistry()
    {
        string[] paths =
        [
            @"SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone",
            @"SOFTWARE\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone\NonPackaged",
        ];

        foreach (RegistryKey hive in new[] { Registry.LocalMachine, Registry.CurrentUser })
        {
            foreach (string path in paths)
            {
                try
                {
                    using RegistryKey? key = hive.OpenSubKey(path, writable: false);
                    if (key?.GetValue("Value") is string val && string.Equals(val, "Deny", StringComparison.OrdinalIgnoreCase))
                    {
                        return false;
                    }
                }
                catch (Exception ex) when (ex is UnauthorizedAccessException or System.Security.SecurityException or IOException)
                {
                    // Treat inaccessible keys as unknown rather than hard denial.
                }
            }
        }

        return true;
    }

    private static bool TryGetDefaultCaptureDevice(out IMMDevice? device)
    {
        device = null;
        Type? enumType = Type.GetTypeFromCLSID(ClsidMmDeviceEnumerator);
        if (enumType is null)
        {
            return false;
        }

        var enumerator = (IMMDeviceEnumerator?)Activator.CreateInstance(enumType);
        if (enumerator is null)
        {
            return false;
        }

        try
        {
            int hr = enumerator.GetDefaultAudioEndpoint(EDataFlow.Capture, ERole.Communications, out device);
            if (hr != 0 || device is null)
            {
                hr = enumerator.GetDefaultAudioEndpoint(EDataFlow.Capture, ERole.Console, out device);
            }
            return hr == 0 && device is not null;
        }
        finally
        {
            Marshal.ReleaseComObject(enumerator);
        }
    }

    private static bool TryActivateAudioClient(IMMDevice device, out IAudioClient? client)
    {
        client = null;
        Guid iid = IidIAudioClient;
        int hr = device.Activate(ref iid, ClsctxAll, nint.Zero, out object obj);
        if (hr == 0 && obj is IAudioClient ac)
        {
            client = ac;
            return true;
        }

        if (obj is not null && Marshal.IsComObject(obj))
        {
            Marshal.ReleaseComObject(obj);
        }
        return false;
    }

    private static bool ReadEndpointMute(IMMDevice device)
    {
        Guid iid = IidIAudioEndpointVolume;
        int hr = device.Activate(ref iid, ClsctxAll, nint.Zero, out object obj);
        if (obj is null)
        {
            return false;
        }

        try
        {
            if (hr == 0 && obj is IAudioEndpointVolume vol)
            {
                return vol.GetMute(out bool muted) == 0 && muted;
            }
            return false;
        }
        finally
        {
            if (Marshal.IsComObject(obj))
            {
                Marshal.ReleaseComObject(obj);
            }
        }
    }

    private static string ReadFriendlyName(IMMDevice device)
    {
        if (device.OpenPropertyStore(StgmRead, out IPropertyStore store) != 0)
        {
            return string.Empty;
        }

        try
        {
            PropertyKey key = PkeyDeviceFriendlyName;
            if (store.GetValue(ref key, out PropVariant pv) != 0)
            {
                return string.Empty;
            }

            try
            {
                // VT_LPWSTR == 31
                return pv.Vt == 31 && pv.Data != nint.Zero
                    ? (Marshal.PtrToStringUni(pv.Data) ?? string.Empty)
                    : string.Empty;
            }
            finally
            {
                _ = NativeMethods.PropVariantClear(ref pv);
            }
        }
        finally
        {
            Marshal.ReleaseComObject(store);
        }
    }

    private readonly record struct AudioFrameItem(byte[] Pcm16Bytes, int SampleRateHz, long UptimeNs);

    /// <summary>Parsed mix-format descriptor from <c>WAVEFORMATEX</c> / <c>WAVEFORMATEXTENSIBLE</c>.</summary>
    internal readonly record struct WaveFormatInfo(
        int SampleRate,
        int Channels,
        int BitsPerSample,
        int BlockAlign,
        bool IsFloat)
    {
        public static WaveFormatInfo Parse(nint ptr)
        {
            ushort formatTag = unchecked((ushort)Marshal.ReadInt16(ptr, 0));
            ushort channels = unchecked((ushort)Marshal.ReadInt16(ptr, 2));
            int sampleRate = Marshal.ReadInt32(ptr, 4);
            ushort blockAlign = unchecked((ushort)Marshal.ReadInt16(ptr, 12));
            ushort bits = unchecked((ushort)Marshal.ReadInt16(ptr, 14));
            bool isFloat = formatTag == WaveFormatIeeeFloat;

            if (formatTag == WaveFormatExtensible)
            {
                byte[] guidBytes = new byte[16];
                Marshal.Copy(ptr + 24, guidBytes, 0, 16);
                var subFormat = new Guid(guidBytes);
                isFloat = subFormat == KsdDataFormatSubtypeIeeeFloat;
                if (!isFloat && subFormat != KsdDataFormatSubtypePcm)
                {
                    isFloat = bits == 32;
                }
            }
            else if (formatTag == WaveFormatPcm)
            {
                isFloat = false;
            }

            return new WaveFormatInfo(
                Math.Max(1, sampleRate),
                Math.Max((int)1, channels),
                Math.Max((int)8, bits),
                Math.Max((int)1, blockAlign),
                isFloat);
        }
    }

    /// <summary>
    /// Stateful mono linear resampler guaranteeing even-byte little-endian PCM16 output.
    /// </summary>
    internal sealed class Pcm16Resampler
    {
        private double _phase;
        private float _lastSample;
        private bool _hasLastSample;

        public void Reset()
        {
            _phase = 0.0;
            _lastSample = 0.0f;
            _hasLastSample = false;
        }

        public byte[] ResampleToMonoPcm16(ReadOnlySpan<byte> rawBytes, WaveFormatInfo fmt, int targetRateHz)
        {
            int frameCount = rawBytes.Length / fmt.BlockAlign;
            if (frameCount <= 0)
            {
                return [];
            }

            float[] mono = new float[frameCount];
            for (int i = 0; i < frameCount; i++)
            {
                int frameOffset = i * fmt.BlockAlign;
                float sum = 0.0f;
                for (int ch = 0; ch < fmt.Channels; ch++)
                {
                    sum += ReadSample(rawBytes, frameOffset + ch * (fmt.BitsPerSample / 8), fmt);
                }
                mono[i] = sum / fmt.Channels;
            }

            if (fmt.SampleRate == targetRateHz)
            {
                byte[] direct = new byte[frameCount * 2];
                for (int i = 0; i < frameCount; i++)
                {
                    WritePcm16(direct, i * 2, mono[i]);
                }
                _lastSample = mono[^1];
                _hasLastSample = true;
                return direct;
            }

            double step = (double)fmt.SampleRate / targetRateHz;
            int estimated = Math.Max(1, (int)Math.Ceiling((frameCount - _phase) / step) + 1);
            var output = new List<short>(estimated);

            double pos = _phase;
            while (pos < frameCount)
            {
                int idx = (int)Math.Floor(pos);
                double frac = pos - idx;
                float s0 = idx < 0
                    ? (_hasLastSample ? _lastSample : mono[0])
                    : mono[idx];
                float s1 = (idx + 1 < frameCount) ? mono[idx + 1] : mono[^1];
                float sample = (float)(s0 + (s1 - s0) * frac);
                output.Add(ClampToInt16(sample));
                pos += step;
            }

            _phase = pos - frameCount;
            _lastSample = mono[^1];
            _hasLastSample = true;

            byte[] pcmBytes = new byte[output.Count * 2];
            for (int i = 0; i < output.Count; i++)
            {
                short v = output[i];
                pcmBytes[i * 2] = (byte)(v & 0xFF);
                pcmBytes[i * 2 + 1] = (byte)((v >> 8) & 0xFF);
            }
            return pcmBytes;
        }

        private static float ReadSample(ReadOnlySpan<byte> buf, int offset, WaveFormatInfo fmt)
        {
            if (fmt.IsFloat && fmt.BitsPerSample == 32 && offset + 4 <= buf.Length)
            {
                return BitConverter.ToSingle(buf.Slice(offset, 4));
            }
            if (fmt.BitsPerSample == 16 && offset + 2 <= buf.Length)
            {
                return BitConverter.ToInt16(buf.Slice(offset, 2)) / 32768.0f;
            }
            if (fmt.BitsPerSample == 32 && offset + 4 <= buf.Length)
            {
                return BitConverter.ToInt32(buf.Slice(offset, 4)) / 2147483648.0f;
            }
            if (fmt.BitsPerSample == 24 && offset + 3 <= buf.Length)
            {
                int raw = buf[offset] | (buf[offset + 1] << 8) | (buf[offset + 2] << 16);
                if ((raw & 0x800000) != 0)
                {
                    raw |= unchecked((int)0xFF000000);
                }
                return raw / 8388608.0f;
            }
            return 0.0f;
        }

        private static void WritePcm16(byte[] dst, int offset, float sample)
        {
            short v = ClampToInt16(sample);
            dst[offset] = (byte)(v & 0xFF);
            dst[offset + 1] = (byte)((v >> 8) & 0xFF);
        }

        private static short ClampToInt16(float sample)
        {
            if (!float.IsFinite(sample))
            {
                return 0;
            }
            float clamped = Math.Clamp(sample, -1.0f, 1.0f);
            return (short)Math.Round(clamped * 32767.0f, MidpointRounding.AwayFromZero);
        }
    }

    private enum EDataFlow : int
    {
        Render = 0,
        Capture = 1,
        All = 2,
    }

    private enum ERole : int
    {
        Console = 0,
        Multimedia = 1,
        Communications = 2,
    }

    private enum AudioClientShareMode : int
    {
        Shared = 0,
        Exclusive = 1,
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PropertyKey(Guid fmtid, uint pid)
    {
        public Guid Fmtid = fmtid;
        public uint Pid = pid;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PropVariant
    {
        public ushort Vt;
        public ushort Reserved1;
        public ushort Reserved2;
        public ushort Reserved3;
        public nint Data;
        public nint Data2;
    }

    [ComImport]
    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceEnumerator
    {
        [PreserveSig]
        int EnumAudioEndpoints(EDataFlow dataFlow, uint dwStateMask, out nint ppDevices);

        [PreserveSig]
        int GetDefaultAudioEndpoint(EDataFlow dataFlow, ERole role, out IMMDevice ppEndpoint);

        [PreserveSig]
        int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string pwstrId, out IMMDevice ppDevice);

        [PreserveSig]
        int RegisterEndpointNotificationCallback(nint pClient);

        [PreserveSig]
        int UnregisterEndpointNotificationCallback(nint pClient);
    }

    [ComImport]
    [Guid("D666063F-1587-4E43-81F1-B948E807363F")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDevice
    {
        [PreserveSig]
        int Activate(ref Guid iid, uint dwClsCtx, nint pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);

        [PreserveSig]
        int OpenPropertyStore(uint stgmAccess, out IPropertyStore ppProperties);

        [PreserveSig]
        int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);

        [PreserveSig]
        int GetState(out uint pdwState);
    }

    [ComImport]
    [Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IPropertyStore
    {
        [PreserveSig]
        int GetCount(out uint cProps);

        [PreserveSig]
        int GetAt(uint iProp, out PropertyKey pkey);

        [PreserveSig]
        int GetValue(ref PropertyKey key, out PropVariant pv);

        [PreserveSig]
        int SetValue(ref PropertyKey key, ref PropVariant propvar);

        [PreserveSig]
        int Commit();
    }

    [ComImport]
    [Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioClient
    {
        [PreserveSig]
        int Initialize(AudioClientShareMode shareMode, uint streamFlags, long hnsBufferDuration, long hnsPeriodicity, nint pFormat, nint audioSessionGuid);

        [PreserveSig]
        int GetBufferSize(out uint pNumBufferFrames);

        [PreserveSig]
        int GetStreamLatency(out long phnsLatency);

        [PreserveSig]
        int GetCurrentPadding(out uint pNumPaddingFrames);

        [PreserveSig]
        int IsFormatSupported(AudioClientShareMode shareMode, nint pFormat, out nint ppClosestMatch);

        [PreserveSig]
        int GetMixFormat(out nint ppDeviceFormat);

        [PreserveSig]
        int GetDevicePeriod(out long phnsDefaultDevicePeriod, out long phnsMinimumDevicePeriod);

        [PreserveSig]
        int Start();

        [PreserveSig]
        int Stop();

        [PreserveSig]
        int Reset();

        [PreserveSig]
        int SetEventHandle(nint eventHandle);

        [PreserveSig]
        int GetService(ref Guid riid, [MarshalAs(UnmanagedType.IUnknown)] out object ppv);
    }

    [ComImport]
    [Guid("C8ADBD64-E71E-48A0-A4DE-185C395CD317")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioCaptureClient
    {
        [PreserveSig]
        int GetBuffer(out nint ppData, out uint pNumFramesToRead, out uint pdwFlags, out ulong pu64DevicePosition, out ulong pu64QPCPosition);

        [PreserveSig]
        int ReleaseBuffer(uint numFramesRead);

        [PreserveSig]
        int GetNextPacketSize(out uint pNumFramesInNextPacket);
    }

    [ComImport]
    [Guid("5CDF2C82-841E-4546-9722-0CF74078229A")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioEndpointVolume
    {
        [PreserveSig]
        int RegisterControlChangeNotify(nint pNotify);

        [PreserveSig]
        int UnregisterControlChangeNotify(nint pNotify);

        [PreserveSig]
        int GetChannelCount(out uint pnChannelCount);

        [PreserveSig]
        int SetMasterVolumeLevel(float fLevelDB, ref Guid pguidEventContext);

        [PreserveSig]
        int SetMasterVolumeLevelScalar(float fLevel, ref Guid pguidEventContext);

        [PreserveSig]
        int GetMasterVolumeLevel(out float pfLevelDB);

        [PreserveSig]
        int GetMasterVolumeLevelScalar(out float pfLevel);

        [PreserveSig]
        int SetChannelVolumeLevel(uint nChannel, float fLevelDB, ref Guid pguidEventContext);

        [PreserveSig]
        int SetChannelVolumeLevelScalar(uint nChannel, float fLevel, ref Guid pguidEventContext);

        [PreserveSig]
        int GetChannelVolumeLevel(uint nChannel, out float pfLevelDB);

        [PreserveSig]
        int GetChannelVolumeLevelScalar(uint nChannel, out float pfLevel);

        [PreserveSig]
        int SetMute([MarshalAs(UnmanagedType.Bool)] bool bMute, ref Guid pguidEventContext);

        [PreserveSig]
        int GetMute([MarshalAs(UnmanagedType.Bool)] out bool pbMute);
    }

    private static class NativeMethods
    {
        [DllImport("ole32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern int CoInitializeEx(nint pvReserved, uint dwCoInit);

        [DllImport("ole32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern void CoUninitialize();

        [DllImport("ole32.dll", ExactSpelling = true)]
        [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
        public static extern int PropVariantClear(ref PropVariant pvar);
    }
}
