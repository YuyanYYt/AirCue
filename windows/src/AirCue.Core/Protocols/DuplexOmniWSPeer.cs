using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;

namespace AirCue.Core.Protocols;

/// <summary>
/// Internal WebSocket abstraction enabling deterministic fake-socket testing of
/// <see cref="DuplexOmniWSPeer"/> and <see cref="StreamingAsrClient"/>.
/// </summary>
internal interface IManagedWebSocket : IAsyncDisposable
{
    WebSocketState State { get; }
    void SetRequestHeader(string name, string value);
    Task ConnectAsync(Uri uri, CancellationToken ct);
    Task SendAsync(ReadOnlyMemory<byte> payload, WebSocketMessageType messageType, bool endOfMessage, CancellationToken ct);
    ValueTask<ValueWebSocketReceiveResult> ReceiveAsync(Memory<byte> buffer, CancellationToken ct);
    Task CloseAsync(WebSocketCloseStatus closeStatus, string? statusDescription, CancellationToken ct);
    void Abort();
}

/// <summary>
/// Production <see cref="ClientWebSocket"/> wrapper enforcing keep-alive pings and clean teardown.
/// </summary>
internal sealed class ClientWebSocketAdapter : IManagedWebSocket
{
    private readonly ClientWebSocket _socket = new();

    public ClientWebSocketAdapter(TimeSpan? keepAliveInterval = null)
    {
        _socket.Options.KeepAliveInterval = keepAliveInterval ?? TimeSpan.FromSeconds(15);
        _socket.Options.CollectHttpResponseDetails = true;
    }

    public WebSocketState State => _socket.State;

    public void SetRequestHeader(string name, string value) => _socket.Options.SetRequestHeader(name, value);

    public Task ConnectAsync(Uri uri, CancellationToken ct) => _socket.ConnectAsync(uri, ct);

    public Task SendAsync(ReadOnlyMemory<byte> payload, WebSocketMessageType messageType, bool endOfMessage, CancellationToken ct) =>
        _socket.SendAsync(payload, messageType, endOfMessage, ct).AsTask();

    public ValueTask<ValueWebSocketReceiveResult> ReceiveAsync(Memory<byte> buffer, CancellationToken ct) =>
        _socket.ReceiveAsync(buffer, ct);

    public Task CloseAsync(WebSocketCloseStatus closeStatus, string? statusDescription, CancellationToken ct) =>
        _socket.CloseAsync(closeStatus, statusDescription, ct);

    public void Abort() => _socket.Abort();

    public ValueTask DisposeAsync()
    {
        _socket.Dispose();
        return ValueTask.CompletedTask;
    }
}

/// <summary>
/// Full-duplex realtime WebSocket transport (<c>ClientWebSocket</c>) serving as Phase 1
/// peer implementation of <see cref="IWebRTCPeer"/> with:
/// <list type="bullet">
///   <item>URL-decoded query-secret validation (auth strictly via <c>Authorization</c> header).</item>
///   <item>Serialized single-writer bounded queues (control / audio / image).</item>
///   <item>Strict Audio-Before-Image invariant (40ms silent PCM16 preamble when needed).</item>
///   <item>WebSocket ping keep-alive + inbound stall detection.</item>
///   <item>Exponential reconnect backoff with jitter (aborts on auth failure or explicit close).</item>
///   <item>Clean close on mute (<c>CloseOnMute</c>) wiping pending audio queues immediately.</item>
///   <item>Monotonic connection-generation &amp; outbound/inbound sequence guards.</item>
/// </list>
/// </summary>
public sealed class DuplexOmniWSPeer : IWebRTCPeer
{
    /// <summary>40 ms @ 16 kHz mono PCM16 = 1,280 bytes (640 samples × 2 bytes/sample).</summary>
    public const int PcmChunkBytes = 1280;

    /// <summary>Maximum queued audio chunks before oldest audio is dropped.</summary>
    public const int MaxQueuedAudioChunks = 64;

    /// <summary>Maximum queued image frames before oldest image is dropped.</summary>
    public const int MaxQueuedImages = 4;

    /// <summary>Maximum raw image bytes accepted per frame (keeps base64 wire payload under 256 KiB).</summary>
    public const int MaxImageRawBytes = 120 * 1024;

    /// <summary>Maximum inbound WebSocket message payload size (2 MiB).</summary>
    public const int MaxInboundMessageBytes = 2 * 1024 * 1024;

    private static readonly string Silent40msPcm16Base64 = Convert.ToBase64String(new byte[PcmChunkBytes]);

    private enum OutboundKind { Control, Audio, Image }
    private sealed record OutboundEnvelope(OutboundKind Kind, ulong Generation, long Sequence, string JsonPayload);

    private readonly Func<IManagedWebSocket> _socketFactory;
    private readonly IImageCodecAndOcr? _codec;
    private readonly INanoClock _clock;
    private readonly ILogSink _log;
    private readonly bool _closeOnMute;
    private readonly int _maxReconnectAttempts;
    private readonly TimeSpan _pingInterval;

    private readonly object _lock = new();
    private readonly Queue<OutboundEnvelope> _controlQueue = new();
    private readonly Queue<OutboundEnvelope> _audioQueue = new();
    private readonly Queue<OutboundEnvelope> _imageQueue = new();
    private readonly SemaphoreSlim _sendSignal = new(0, int.MaxValue);

    private IManagedWebSocket? _activeSocket;
    private WebRtcConnectOptions? _lastOptions;
    private CancellationTokenSource? _sessionCts;
    private CancellationTokenSource? _senderCts;
    private CancellationTokenSource? _reconnectCts;
    private Task? _senderTask;
    private Task? _receiveTask;
    private Task? _pingTask;

    private ulong _connectionGeneration;
    private long _outboundSequence;
    private long _lastInboundSequence;
    private int _audioFramesSent;
    private bool _audioFrameQueued;
    private int _completedTurnCount;
    private bool _isSpeechOpen;
    private bool _isResponseInFlight;
    private bool _connected;
    private bool _micEnabled = true;
    private bool _explicitDisconnect;
    private bool _disposed;
    private string _sessionId = string.Empty;
    private DateTimeOffset? _lastInboundAt;
    private TaskCompletionSource<bool>? _sessionCreatedTcs;
    private TaskCompletionSource<bool>? _sessionUpdatedTcs;

    /// <inheritdoc />
    public bool IsAvailable => true;

    /// <inheritdoc />
    public bool IsConnected
    {
        get { lock (_lock) { return _connected && !_disposed; } }
    }

    /// <inheritdoc />
    public string TransportName => "duplex-ws";

    /// <summary>Active server-assigned session ID, if received.</summary>
    public string SessionId
    {
        get { lock (_lock) { return _sessionId; } }
    }

    /// <summary>Current monotonic connection generation (increments on every connect/reconnect).</summary>
    public ulong ConnectionGeneration
    {
        get { lock (_lock) { return _connectionGeneration; } }
    }

    /// <summary>Total PCM16 audio frames transmitted on the current connection generation.</summary>
    public int AudioFramesSent
    {
        get { lock (_lock) { return _audioFramesSent; } }
    }

    /// <summary>Current monotonic outbound sequence number.</summary>
    public long OutboundSequence
    {
        get { lock (_lock) { return _outboundSequence; } }
    }

    /// <summary>Highest inbound sequence number accepted on the current connection.</summary>
    public long LastInboundSequence
    {
        get { lock (_lock) { return _lastInboundSequence; } }
    }

    /// <summary>Completed model turns observed on the current connection generation.</summary>
    public int CompletedTurnCount
    {
        get { lock (_lock) { return _completedTurnCount; } }
    }

    /// <summary>True while server VAD reports open speech.</summary>
    public bool IsSpeechOpen
    {
        get { lock (_lock) { return _isSpeechOpen; } }
    }

    /// <summary>True while a model response is currently streaming.</summary>
    public bool IsResponseInFlight
    {
        get { lock (_lock) { return _isResponseInFlight; } }
    }

    /// <inheritdoc />
    public event Action<WebRtcPeerEvent>? EventReceived;

    /// <summary>Initializes a production <see cref="DuplexOmniWSPeer"/> backed by <see cref="ClientWebSocket"/>.</summary>
    public DuplexOmniWSPeer(
        IImageCodecAndOcr? codec = null,
        INanoClock? clock = null,
        ILogSink? log = null,
        bool closeOnMute = true,
        int maxReconnectAttempts = 5,
        TimeSpan? pingInterval = null)
        : this(() => new ClientWebSocketAdapter(pingInterval ?? TimeSpan.FromSeconds(15)), codec, clock, log, closeOnMute, maxReconnectAttempts, pingInterval)
    {
    }

    internal DuplexOmniWSPeer(
        Func<IManagedWebSocket> socketFactory,
        IImageCodecAndOcr? codec = null,
        INanoClock? clock = null,
        ILogSink? log = null,
        bool closeOnMute = true,
        int maxReconnectAttempts = 5,
        TimeSpan? pingInterval = null)
    {
        _socketFactory = socketFactory ?? throw new ArgumentNullException(nameof(socketFactory));
        _codec = codec;
        _clock = clock ?? SystemNanoClock.Shared;
        _log = log ?? NullLogSink.Instance;
        _closeOnMute = closeOnMute;
        _maxReconnectAttempts = Math.Clamp(maxReconnectAttempts, 0, 10);
        _pingInterval = pingInterval ?? TimeSpan.FromSeconds(20);
    }

    /// <inheritdoc />
    public bool ValidateEndpointNoQuerySecrets(Uri endpoint, out string? offendingParameter) =>
        !EndpointValidator.HasQuerySecret(endpoint, out offendingParameter);

    /// <inheritdoc />
    public async Task ConnectAsync(WebRtcConnectOptions options, CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        ArgumentNullException.ThrowIfNull(options);
        if (!ValidateEndpointNoQuerySecrets(options.SignalingEndpoint, out string? offending))
        {
            throw new DiveError($"请移除地址中的密钥参数（{offending}），改填 API 密钥栏。");
        }

        Uri wsUri = NormalizeWebSocketUri(options.SignalingEndpoint, options.Model);
        string apiKey = TextRedaction.Trimmed(options.ApiKey);
        if (!EndpointValidator.IsLocalHost(wsUri.Host) && (apiKey.Length == 0 || apiKey.Any(char.IsWhiteSpace)))
        {
            throw new DiveError("请提供有效的 Realtime WS API 密钥。");
        }

        lock (_lock)
        {
            _lastOptions = options with { SignalingEndpoint = wsUri };
            _explicitDisconnect = false;
            _micEnabled = true;
        }

        await OpenSocketGenerationAsync(wsUri, apiKey, ct).ConfigureAwait(false);
    }

    /// <summary>Waits for the server <c>session.created</c> event within <paramref name="timeout"/>.</summary>
    public async Task<bool> AwaitSessionCreatedAsync(TimeSpan? timeout = null, CancellationToken ct = default)
    {
        Task<bool>? task;
        lock (_lock)
        {
            if (!_connected || _sessionCreatedTcs is null) return false;
            task = _sessionCreatedTcs.Task;
        }
        try
        {
            return await task.WaitAsync(timeout ?? TimeSpan.FromSeconds(8), ct).ConfigureAwait(false);
        }
        catch (TimeoutException)
        {
            return false;
        }
    }

    /// <summary>Sends <c>session.update</c> (ensuring <c>input_audio_format: "pcm16"</c>) and waits for ACK.</summary>
    public async Task UpdateSessionAndAwaitAckAsync(
        IDictionary<string, object?> sessionConfig,
        TimeSpan? timeout = null,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(sessionConfig);
        var prepared = new Dictionary<string, object?>(sessionConfig, StringComparer.Ordinal);
        if (!prepared.ContainsKey("input_audio_format"))
        {
            prepared["input_audio_format"] = "pcm16";
        }

        TaskCompletionSource<bool> ackTcs;
        ulong gen;
        lock (_lock)
        {
            if (!_connected || _disposed)
            {
                throw new DiveError("Realtime WS 通道已关闭。");
            }
            ackTcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            _sessionUpdatedTcs = ackTcs;
            gen = _connectionGeneration;
        }

        string payload = StrictJson.SerializeCanonical(new Dictionary<string, object?>
        {
            ["type"] = "session.update",
            ["session"] = prepared,
        });
        EnqueueEnvelope(OutboundKind.Control, gen, payload);

        try
        {
            bool ok = await ackTcs.Task.WaitAsync(timeout ?? TimeSpan.FromSeconds(5), ct).ConfigureAwait(false);
            if (!ok) throw new DiveError("Realtime WS 等待 session.updated 失败。");
        }
        catch (TimeoutException)
        {
            throw new DiveError("Realtime WS 等待 session.updated 超时。");
        }
    }

    /// <summary>
    /// Enables or disables microphone streaming. When muting with <c>closeOnMute</c> enabled,
    /// clears pending audio buffers immediately and performs a clean WebSocket close handshake.
    /// </summary>
    public async Task SetMicEnabledAsync(bool enabled, CancellationToken ct = default)
    {
        bool shouldClose;
        CancellationTokenSource? reconnectCts = null;
        lock (_lock)
        {
            _micEnabled = enabled;
            if (!enabled)
            {
                _audioQueue.Clear();
                _isSpeechOpen = false;
                if (_closeOnMute)
                {
                    _explicitDisconnect = true;
                    reconnectCts = _reconnectCts;
                    _reconnectCts = null;
                }
                shouldClose = _closeOnMute && _connected;
            }
            else
            {
                shouldClose = false;
            }
        }
        if (reconnectCts is not null)
        {
            try { reconnectCts.Cancel(); } catch (ObjectDisposedException) { }
            reconnectCts.Dispose();
        }
        if (shouldClose)
        {
            await DisconnectAsync(ct).ConfigureAwait(false);
        }
    }

    /// <inheritdoc />
    public Task PushVideoFrameAsync(PictureFrame frame, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        ArgumentNullException.ThrowIfNull(frame);
        if (frame.IsBlankOrProtected)
        {
            return Task.CompletedTask;
        }

        byte[] jpeg = EncodeBoundedFrame(frame);
        string payload = StrictJson.SerializeCanonical(new Dictionary<string, object?>
        {
            ["type"] = "input_image_buffer.append",
            ["image"] = Convert.ToBase64String(jpeg),
        });

        lock (_lock)
        {
            if (!_connected || _disposed) return Task.CompletedTask;
            ulong gen = _connectionGeneration;
            // Enforce Audio-Before-Image invariant.
            if (_audioFramesSent == 0 && !_audioFrameQueued)
            {
                _audioFrameQueued = true;
                string preamble = StrictJson.SerializeCanonical(new Dictionary<string, object?>
                {
                    ["type"] = "input_audio_buffer.append",
                    ["audio"] = Silent40msPcm16Base64,
                });
                EnqueueLocked(OutboundKind.Audio, gen, preamble);
            }
            EnqueueLocked(OutboundKind.Image, gen, payload);
        }
        TryReleaseSendSignal();
        return Task.CompletedTask;
    }

    /// <inheritdoc />
    public Task PushPcm16AudioAsync(ReadOnlyMemory<byte> pcm16Bytes, int sampleRateHz, CancellationToken ct = default)
    {
        _ = sampleRateHz;
        ct.ThrowIfCancellationRequested();
        if (pcm16Bytes.IsEmpty)
        {
            return Task.CompletedTask;
        }
        if ((pcm16Bytes.Length & 1) != 0)
        {
            throw new ArgumentException("PCM16 byte length must be even.", nameof(pcm16Bytes));
        }

        string payload = StrictJson.SerializeCanonical(new Dictionary<string, object?>
        {
            ["type"] = "input_audio_buffer.append",
            ["audio"] = Convert.ToBase64String(pcm16Bytes.Span),
        });

        lock (_lock)
        {
            if (!_connected || _disposed || !_micEnabled) return Task.CompletedTask;
            _audioFrameQueued = true;
            EnqueueLocked(OutboundKind.Audio, _connectionGeneration, payload);
        }
        TryReleaseSendSignal();
        return Task.CompletedTask;
    }

    /// <inheritdoc />
    public Task SendDataMessageAsync(string jsonPayload, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        ArgumentException.ThrowIfNullOrWhiteSpace(jsonPayload);
        StrictJson.ValidateUtf8(Encoding.UTF8.GetBytes(jsonPayload), StrictJson.DefaultMaxModelReplyBytes);

        ulong gen;
        lock (_lock)
        {
            if (!_connected || _disposed)
            {
                throw new DiveError("Realtime WS 通道已关闭。");
            }
            gen = _connectionGeneration;
        }
        EnqueueEnvelope(OutboundKind.Control, gen, jsonPayload);
        return Task.CompletedTask;
    }

    /// <summary>Returns <c>true</c> when no inbound event has arrived within <paramref name="maxIdle"/>.</summary>
    public bool IsInboundStalled(TimeSpan maxIdle)
    {
        lock (_lock)
        {
            return _connected && _lastInboundAt is DateTimeOffset last && (_clock.UtcNow - last) >= maxIdle;
        }
    }

    /// <summary>Returns <c>true</c> when the connection is idle and eligible for clean rollover.</summary>
    public bool ShouldRolloverWhenIdle(int maxTurns = 12, TimeSpan? minIdle = null)
    {
        TimeSpan threshold = minIdle ?? TimeSpan.FromSeconds(3);
        lock (_lock)
        {
            return _connected
                && _completedTurnCount >= maxTurns
                && !_isSpeechOpen
                && !_isResponseInFlight
                && _audioQueue.Count == 0
                && _lastInboundAt is DateTimeOffset last
                && (_clock.UtcNow - last) >= threshold;
        }
    }

    /// <inheritdoc />
    public async Task DisconnectAsync(CancellationToken ct = default)
    {
        IManagedWebSocket? socket;
        CancellationTokenSource? cts;
        CancellationTokenSource? senderCts;
        CancellationTokenSource? reconnectCts;
        Task? sender;
        Task? receiver;
        Task? pinger;
        bool wasConnected;

        lock (_lock)
        {
            _explicitDisconnect = true;
            wasConnected = _connected;
            _connected = false;
            _isSpeechOpen = false;
            _isResponseInFlight = false;
            _audioQueue.Clear();
            _imageQueue.Clear();
            _controlQueue.Clear();
            _sessionCreatedTcs?.TrySetResult(false);
            _sessionUpdatedTcs?.TrySetResult(false);
            socket = _activeSocket;
            _activeSocket = null;
            cts = _sessionCts;
            _sessionCts = null;
            senderCts = _senderCts;
            _senderCts = null;
            reconnectCts = _reconnectCts;
            _reconnectCts = null;
            sender = _senderTask;
            _senderTask = null;
            receiver = _receiveTask;
            _receiveTask = null;
            pinger = _pingTask;
            _pingTask = null;
        }

        if (reconnectCts is not null)
        {
            try { reconnectCts.Cancel(); }
            catch (ObjectDisposedException) { }
            reconnectCts.Dispose();
        }

        // Stop enqueuing/sending first without cancelling the receive loop so CloseAsync completes RFC 6455 handshake (1000).
        if (senderCts is not null)
        {
            try { senderCts.Cancel(); }
            catch (ObjectDisposedException) { }
        }
        await WaitTaskQuietlyAsync(sender).ConfigureAwait(false);
        await WaitTaskQuietlyAsync(pinger).ConfigureAwait(false);

        if (socket is not null)
        {
            try
            {
                if (socket.State is WebSocketState.Open or WebSocketState.CloseReceived)
                {
                    using var closeCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    closeCts.CancelAfter(TimeSpan.FromSeconds(2));
                    await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "client_close", closeCts.Token).ConfigureAwait(false);
                }
            }
            catch (Exception ex) when (ex is WebSocketException or OperationCanceledException)
            {
                socket.Abort();
            }
            finally
            {
                // Cancel the receive-loop CTS only after CloseAsync finishes, times out, or throws.
                if (cts is not null)
                {
                    try { cts.Cancel(); }
                    catch (ObjectDisposedException) { }
                }
                await WaitTaskQuietlyAsync(receiver).ConfigureAwait(false);
                await socket.DisposeAsync().ConfigureAwait(false);
            }
        }
        else if (cts is not null)
        {
            try { cts.Cancel(); }
            catch (ObjectDisposedException) { }
            await WaitTaskQuietlyAsync(receiver).ConfigureAwait(false);
        }

        senderCts?.Dispose();
        cts?.Dispose();

        if (wasConnected)
        {
            EventReceived?.Invoke(new WebRtcPeerEvent.Disconnected("closed"));
        }
    }

    /// <inheritdoc />
    public async ValueTask DisposeAsync()
    {
        if (_disposed) return;
        _disposed = true;
        await DisconnectAsync().ConfigureAwait(false);
        _sendSignal.Dispose();
    }

    private async Task OpenSocketGenerationAsync(Uri wsUri, string apiKey, CancellationToken ct)
    {
        IManagedWebSocket socket = _socketFactory();
        if (apiKey.Length > 0)
        {
            socket.SetRequestHeader("Authorization", $"Bearer {apiKey}");
        }
        socket.SetRequestHeader("OpenAI-Beta", "realtime=v1");

        try
        {
            await socket.ConnectAsync(wsUri, ct).ConfigureAwait(false);
        }
        catch
        {
            await socket.DisposeAsync().ConfigureAwait(false);
            throw;
        }

        var sessionCts = new CancellationTokenSource();
        var senderCts = new CancellationTokenSource();
        ulong gen;
        bool abortedBeforeInstall = false;
        lock (_lock)
        {
            if (_disposed || _explicitDisconnect)
            {
                abortedBeforeInstall = true;
                gen = 0;
            }
            else
            {
                _connectionGeneration++;
                gen = _connectionGeneration;
                _activeSocket = socket;
                _sessionCts = sessionCts;
                _senderCts = senderCts;
                _connected = true;
                _audioFramesSent = 0;
                _audioFrameQueued = false;
                _lastInboundSequence = 0;
                _completedTurnCount = 0;
                _isSpeechOpen = false;
                _isResponseInFlight = false;
                _sessionId = string.Empty;
                _lastInboundAt = _clock.UtcNow;
                _sessionCreatedTcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                _sessionUpdatedTcs = null;

                _senderTask = Task.Run(() => RunSenderLoopAsync(socket, gen, senderCts.Token));
                _receiveTask = Task.Run(() => RunReceiveLoopAsync(socket, gen, sessionCts.Token));
                _pingTask = Task.Run(() => RunPingLoopAsync(socket, gen, senderCts.Token));
            }
        }
        if (abortedBeforeInstall)
        {
            senderCts.Dispose();
            sessionCts.Dispose();
            await socket.DisposeAsync().ConfigureAwait(false);
            throw new OperationCanceledException(ct);
        }

        EventReceived?.Invoke(new WebRtcPeerEvent.Connected());
    }

    private async Task RunSenderLoopAsync(IManagedWebSocket socket, ulong gen, CancellationToken ct)
    {
        try
        {
            while (!ct.IsCancellationRequested)
            {
                await _sendSignal.WaitAsync(ct).ConfigureAwait(false);
                while (!ct.IsCancellationRequested)
                {
                    OutboundEnvelope? env = DequeueNext(gen);
                    if (env is null) break;

                    byte[] bytes = Encoding.UTF8.GetBytes(env.JsonPayload);
                    await socket.SendAsync(bytes, WebSocketMessageType.Text, endOfMessage: true, ct).ConfigureAwait(false);
                    if (env.Kind == OutboundKind.Audio)
                    {
                        lock (_lock)
                        {
                            if (_connectionGeneration == gen) _audioFramesSent++;
                        }
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            // Normal shutdown.
        }
        catch (Exception ex) when (ex is WebSocketException or IOException)
        {
            await HandleUnexpectedDropAsync(gen, ex).ConfigureAwait(false);
        }
    }

    private async Task RunReceiveLoopAsync(IManagedWebSocket socket, ulong gen, CancellationToken ct)
    {
        byte[] chunk = new byte[16 * 1024];
        using var messageBuffer = new MemoryStream();
        try
        {
            while (!ct.IsCancellationRequested && socket.State == WebSocketState.Open)
            {
                messageBuffer.SetLength(0);
                ValueWebSocketReceiveResult result;
                do
                {
                    result = await socket.ReceiveAsync(chunk, ct).ConfigureAwait(false);
                    if (result.MessageType == WebSocketMessageType.Close)
                    {
                        await HandleUnexpectedDropAsync(gen, new WebSocketException("Server closed connection.")).ConfigureAwait(false);
                        return;
                    }
                    if (messageBuffer.Length + result.Count > MaxInboundMessageBytes)
                    {
                        throw new DiveError("Realtime WS 入站消息超过 2 MiB 上限。");
                    }
                    messageBuffer.Write(chunk, 0, result.Count);
                }
                while (!result.EndOfMessage);

                if (result.MessageType == WebSocketMessageType.Binary)
                {
                    byte[] audio = messageBuffer.ToArray();
                    if ((audio.Length & 1) == 0 && audio.Length > 0)
                    {
                        EventReceived?.Invoke(new WebRtcPeerEvent.AudioReceived(audio, 16000, _clock.NowUptimeNs));
                    }
                    continue;
                }

                HandleInboundJson(messageBuffer.ToArray(), gen);
            }
        }
        catch (OperationCanceledException)
        {
            // Normal shutdown.
        }
        catch (Exception ex) when (ex is WebSocketException or IOException or JsonException or DiveError)
        {
            await HandleUnexpectedDropAsync(gen, ex).ConfigureAwait(false);
        }
    }

    private async Task RunPingLoopAsync(IManagedWebSocket socket, ulong gen, CancellationToken ct)
    {
        try
        {
            while (!ct.IsCancellationRequested)
            {
                await _clock.DelayAsync(_pingInterval, ct).ConfigureAwait(false);
                bool active;
                lock (_lock)
                {
                    active = _connected && _connectionGeneration == gen && socket.State == WebSocketState.Open;
                }
                if (!active) return;

                string ping = StrictJson.SerializeCanonical(new Dictionary<string, object?>
                {
                    ["type"] = "ping",
                    ["ts"] = _clock.UtcNow.ToUnixTimeMilliseconds(),
                });
                EnqueueEnvelope(OutboundKind.Control, gen, ping);
            }
        }
        catch (OperationCanceledException)
        {
            // Normal shutdown.
        }
    }

    private void HandleInboundJson(ReadOnlySpan<byte> utf8, ulong gen)
    {
        using JsonDocument doc = StrictJson.ParseDocument(utf8, MaxInboundMessageBytes, maxDepth: 24);
        JsonElement root = doc.RootElement;
        if (root.ValueKind != JsonValueKind.Object)
        {
            return;
        }

        string eventType = root.TryGetProperty("type", out JsonElement typeEl) && typeEl.ValueKind == JsonValueKind.String
            ? typeEl.GetString() ?? string.Empty
            : string.Empty;

        // Monotonic inbound sequence guard (drops replayed/out-of-order sequenced packets).
        if (root.TryGetProperty("seq", out JsonElement seqEl) && seqEl.TryGetInt64(out long seq))
        {
            lock (_lock)
            {
                if (_connectionGeneration != gen || seq <= _lastInboundSequence)
                {
                    return;
                }
                _lastInboundSequence = seq;
            }
        }

        TaskCompletionSource<bool>? createdTcs = null;
        TaskCompletionSource<bool>? updatedTcs = null;
        bool notifySuccess = true;
        string? redactedError = null;

        lock (_lock)
        {
            if (_disposed || _connectionGeneration != gen) return;
            _lastInboundAt = _clock.UtcNow;

            switch (eventType)
            {
                case "session.created":
                    if (root.TryGetProperty("session", out JsonElement sCreated)
                        && sCreated.ValueKind == JsonValueKind.Object
                        && sCreated.TryGetProperty("id", out JsonElement idEl)
                        && idEl.ValueKind == JsonValueKind.String)
                    {
                        _sessionId = idEl.GetString() ?? string.Empty;
                    }
                    createdTcs = _sessionCreatedTcs;
                    break;
                case "session.updated":
                    updatedTcs = _sessionUpdatedTcs;
                    _sessionUpdatedTcs = null;
                    break;
                case "input_audio_buffer.speech_started":
                    _isSpeechOpen = true;
                    break;
                case "input_audio_buffer.speech_stopped":
                    _isSpeechOpen = false;
                    break;
                case "response.created":
                    _isResponseInFlight = true;
                    break;
                case "response.done":
                    _isResponseInFlight = false;
                    _completedTurnCount++;
                    break;
                case "error":
                    notifySuccess = false;
                    redactedError = ExtractErrorMessage(root);
                    createdTcs = _sessionCreatedTcs;
                    updatedTcs = _sessionUpdatedTcs;
                    _sessionUpdatedTcs = null;
                    break;
            }
        }

        createdTcs?.TrySetResult(notifySuccess);
        updatedTcs?.TrySetResult(notifySuccess);

        if (eventType == "conversation.item.input_audio_transcription.delta"
            && root.TryGetProperty("delta", out JsonElement dEl)
            && dEl.ValueKind == JsonValueKind.String)
        {
            EventReceived?.Invoke(new WebRtcPeerEvent.TranscriptDelta(dEl.GetString() ?? string.Empty, IsFinal: false));
        }
        else if (eventType == "conversation.item.input_audio_transcription.completed"
            && root.TryGetProperty("transcript", out JsonElement tEl)
            && tEl.ValueKind == JsonValueKind.String)
        {
            EventReceived?.Invoke(new WebRtcPeerEvent.TranscriptDelta(tEl.GetString() ?? string.Empty, IsFinal: true));
        }
        else if (redactedError is not null)
        {
            EventReceived?.Invoke(new WebRtcPeerEvent.Error(redactedError));
        }

        EventReceived?.Invoke(new WebRtcPeerEvent.DataMessage(Encoding.UTF8.GetString(utf8)));
    }

    private async Task HandleUnexpectedDropAsync(ulong gen, Exception error)
    {
        WebRtcConnectOptions? reconnectOpts;
        bool shouldReconnect;
        IManagedWebSocket? oldSocket;
        CancellationTokenSource? oldCts;
        CancellationTokenSource? oldSenderCts;

        lock (_lock)
        {
            if (_disposed || _explicitDisconnect || _connectionGeneration != gen)
            {
                return;
            }
            _connected = false;
            _isSpeechOpen = false;
            _isResponseInFlight = false;
            oldSocket = _activeSocket;
            _activeSocket = null;
            oldCts = _sessionCts;
            _sessionCts = null;
            oldSenderCts = _senderCts;
            _senderCts = null;
            reconnectOpts = _lastOptions;
            shouldReconnect = reconnectOpts is not null && _maxReconnectAttempts > 0;
        }

        try { oldSenderCts?.Cancel(); } catch (ObjectDisposedException) { }
        try { oldCts?.Cancel(); } catch (ObjectDisposedException) { }
        if (oldSocket is not null)
        {
            oldSocket.Abort();
            await oldSocket.DisposeAsync().ConfigureAwait(false);
        }
        oldSenderCts?.Dispose();
        oldCts?.Dispose();

        string safeReason = SecretRedactor.Redact(TextRedaction.Compact(error.Message, 120));
        EventReceived?.Invoke(new WebRtcPeerEvent.Disconnected(safeReason));

        if (!shouldReconnect || reconnectOpts is null || IsAuthFailure(error))
        {
            return;
        }

        await ReconnectWithBackoffAsync(reconnectOpts).ConfigureAwait(false);
    }

    private async Task ReconnectWithBackoffAsync(WebRtcConnectOptions opts)
    {
        CancellationTokenSource? reconnectCts = null;
        CancellationToken token;
        lock (_lock)
        {
            if (_disposed || _explicitDisconnect || _connected) return;
            _reconnectCts?.Cancel();
            _reconnectCts?.Dispose();
            reconnectCts = new CancellationTokenSource();
            _reconnectCts = reconnectCts;
            token = reconnectCts.Token;
        }
        try
        {
            for (int attempt = 1; attempt <= _maxReconnectAttempts; attempt++)
            {
                lock (_lock)
                {
                    if (_disposed || _explicitDisconnect || _connected) return;
                }

                double baseMs = Math.Min(15_000, 500 * Math.Pow(2, attempt - 1));
                int jitterMs = Random.Shared.Next(0, 250);
                TimeSpan delay = TimeSpan.FromMilliseconds(baseMs + jitterMs);
                try
                {
                    await _clock.DelayAsync(delay, token).ConfigureAwait(false);
                    lock (_lock)
                    {
                        if (_disposed || _explicitDisconnect || _connected) return;
                    }
                    await OpenSocketGenerationAsync(opts.SignalingEndpoint, opts.ApiKey, token).ConfigureAwait(false);
                    return;
                }
                catch (OperationCanceledException)
                {
                    return;
                }
                catch (Exception ex) when (ex is WebSocketException or HttpRequestException or IOException)
                {
                    if (IsAuthFailure(ex))
                    {
                        EventReceived?.Invoke(new WebRtcPeerEvent.Error($"Realtime WS 鉴权失败，已停止重连：{SecretRedactor.Redact(ex.Message)}"));
                        return;
                    }
                    if (_log.IsEnabled(LogLevel.Warning))
                    {
                        _log.Write(LogLevel.Warning, nameof(DuplexOmniWSPeer),
                            $"Reconnect attempt {attempt}/{_maxReconnectAttempts} failed: {SecretRedactor.Redact(ex.Message)}");
                    }
                }
            }
        }
        finally
        {
            bool disposeLocal = false;
            lock (_lock)
            {
                if (ReferenceEquals(_reconnectCts, reconnectCts))
                {
                    _reconnectCts = null;
                    disposeLocal = true;
                }
            }
            if (disposeLocal)
            {
                reconnectCts.Dispose();
            }
        }
    }

    private void EnqueueEnvelope(OutboundKind kind, ulong gen, string payload)
    {
        lock (_lock)
        {
            if (!_connected || _disposed || _connectionGeneration != gen) return;
            EnqueueLocked(kind, gen, payload);
        }
        TryReleaseSendSignal();
    }

    private void TryReleaseSendSignal()
    {
        try
        {
            if (!_disposed)
            {
                _sendSignal.Release();
            }
        }
        catch (ObjectDisposedException)
        {
        }
    }

    private void EnqueueLocked(OutboundKind kind, ulong gen, string payload)
    {
        long seq = ++_outboundSequence;
        var env = new OutboundEnvelope(kind, gen, seq, payload);
        switch (kind)
        {
            case OutboundKind.Control:
                _controlQueue.Enqueue(env);
                break;
            case OutboundKind.Audio:
                while (_audioQueue.Count >= MaxQueuedAudioChunks) _audioQueue.Dequeue();
                _audioQueue.Enqueue(env);
                break;
            case OutboundKind.Image:
                while (_imageQueue.Count >= MaxQueuedImages) _imageQueue.Dequeue();
                _imageQueue.Enqueue(env);
                break;
        }
    }

    private OutboundEnvelope? DequeueNext(ulong gen)
    {
        lock (_lock)
        {
            if (!_connected || _connectionGeneration != gen) return null;
            while (_controlQueue.Count > 0)
            {
                OutboundEnvelope env = _controlQueue.Dequeue();
                if (env.Generation == gen) return env;
            }
            while (_audioQueue.Count > 0)
            {
                OutboundEnvelope env = _audioQueue.Dequeue();
                if (env.Generation == gen) return env;
            }
            while (_imageQueue.Count > 0)
            {
                OutboundEnvelope env = _imageQueue.Dequeue();
                if (env.Generation == gen) return env;
            }
            return null;
        }
    }

    private byte[] EncodeBoundedFrame(PictureFrame frame)
    {
        if (frame.CachedJpeg is { Length: > 0 and <= MaxImageRawBytes } cached)
        {
            return cached;
        }
        if (_codec is not null)
        {
            double[] qualities = [0.70, 0.56, 0.42];
            int[] maxDims = [1024, 896, 768];
            for (int i = 0; i < qualities.Length; i++)
            {
                byte[] encoded = _codec.EncodeJpeg(frame, maxDims[i], qualities[i]);
                if (encoded.Length <= MaxImageRawBytes)
                {
                    return encoded;
                }
            }
        }
        byte[] fallback = frame.GetOrEncodeJpeg();
        if (fallback.Length > MaxImageRawBytes)
        {
            throw new DiveError($"视频帧压缩后仍超过 {MaxImageRawBytes} 字节上限，已丢弃。");
        }
        return fallback;
    }

    private static Uri NormalizeWebSocketUri(Uri endpoint, string model)
    {
        string scheme = endpoint.Scheme.ToLowerInvariant();
        if (scheme is "ws" or "wss")
        {
            if (scheme == "ws" && !EndpointValidator.IsLocalHost(endpoint.Host))
            {
                throw new DiveError("远程实时流地址必须使用 WSS。");
            }
            return endpoint;
        }
        return EndpointValidator.BuildRealtimeUri(endpoint.AbsoluteUri, model);
    }

    private static string ExtractErrorMessage(JsonElement root)
    {
        if (root.TryGetProperty("error", out JsonElement errObj)
            && errObj.ValueKind == JsonValueKind.Object
            && errObj.TryGetProperty("message", out JsonElement msgEl)
            && msgEl.ValueKind == JsonValueKind.String)
        {
            return SecretRedactor.Redact(TextRedaction.Compact(msgEl.GetString(), 120));
        }
        if (root.TryGetProperty("message", out JsonElement mEl) && mEl.ValueKind == JsonValueKind.String)
        {
            return SecretRedactor.Redact(TextRedaction.Compact(mEl.GetString(), 120));
        }
        return "Realtime WS 错误";
    }

    private static bool IsAuthFailure(Exception ex)
    {
        string msg = ex.Message;
        return msg.Contains("401", StringComparison.Ordinal) || msg.Contains("403", StringComparison.Ordinal);
    }

    private static async Task WaitTaskQuietlyAsync(Task? task)
    {
        if (task is null) return;
        try { await task.ConfigureAwait(false); }
        catch (Exception ex) when (ex is OperationCanceledException or WebSocketException or IOException) { }
    }
}
