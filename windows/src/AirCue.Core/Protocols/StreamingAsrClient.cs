using System.Buffers.Binary;
using System.IO.Compression;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;

namespace AirCue.Core.Protocols;

/// <summary>Word/utterance timing span emitted by streaming ASR providers.</summary>
public sealed record SpeechPart(string Text, int StartMs, int EndMs, bool IsFinal);

/// <summary>Normalized streaming speech recognition event mirroring macOS <c>SpeechPacket</c>.</summary>
public sealed record SpeechPacket(
    string Text,
    IReadOnlyList<SpeechPart> Parts,
    bool IsLast,
    int? SentenceId = null,
    bool SentenceEnded = false,
    bool SentenceIdIsTimestamp = false,
    bool? SpeechActivity = null);

/// <summary>Wire framing mode for <see cref="StreamingAsrClient"/>.</summary>
public enum AsrProtocolKind
{
    /// <summary>DashScope Qwen Audio 3.1 duplex WebSocket (<c>near_meeting_16k</c> VAD).</summary>
    DashScopeQwen,
    /// <summary>DashScope Fun-ASR duplex WebSocket.</summary>
    DashScopeFun,
    /// <summary>Volcengine / Doubao Ark streaming ASR 2.0 binary WebSocket framing.</summary>
    ArkBinary,
    /// <summary>OpenAI/DashScope Realtime WS (<c>input_audio_buffer.append</c> / <c>commit</c>).</summary>
    RealtimeWs,
}

/// <summary>Connection options for <see cref="StreamingAsrClient"/>.</summary>
public sealed record StreamingAsrOptions(
    AsrProtocolKind Protocol,
    string EndpointBaseUrl,
    string ApiKey,
    string Model = "",
    string? RealtimeUrlOverride = null,
    string TranscriptionModel = "",
    int QueueCapacity = 128,
    TimeSpan? EosFlushTimeout = null);

/// <summary>
/// Cloud WebSocket streaming ASR client supporting DashScope (Qwen Audio 3.1 / Fun-ASR),
/// Volcengine Ark binary framing (with safe 2 MiB gzip bomb-capped decompression), and
/// OpenAI/DashScope Realtime WS framing. Enforces even-byte PCM16, bounded drop-oldest
/// audio buffering, query-secret rejection, and guaranteed non-droppable EOS flushing.
/// </summary>
public sealed class StreamingAsrClient : IAsyncDisposable
{
    /// <summary>Maximum inbound WebSocket packet size (1 MiB).</summary>
    public const int MaxInboundPacketBytes = 1_048_576;

    /// <summary>Maximum decompressed Ark gzip payload size (2 MiB).</summary>
    public const int MaxDecompressedBytes = 2 * 1024 * 1024;

    private readonly StreamingAsrOptions _options;
    private readonly Func<IManagedWebSocket> _socketFactory;
    private readonly ILogSink _log;
    private readonly string _taskId = Guid.NewGuid().ToString("D").ToLowerInvariant();
    private Channel<byte[]> _audioQueue;
    private readonly object _stateLock = new();

    private IManagedWebSocket? _socket;
    private CancellationTokenSource? _cts;
    private Task? _senderTask;
    private bool _eosRequested;
    private volatile bool _stopSending;
    private TaskCompletionSource<bool>? _eosSentTcs;
    private bool _connected;
    private bool _disposed;
    private string _realtimeTranscript = string.Empty;
    private int _realtimeSentenceCounter = 1;
    private int _realtimeActiveSentenceId = 1;

    /// <summary>True when connected and ready to stream PCM16 frames.</summary>
    public bool IsConnected
    {
        get { lock (_stateLock) { return _connected && !_disposed; } }
    }

    private long _droppedChunks;

    /// <summary>Number of audio chunks dropped due to bounded-queue backpressure.</summary>
    public long DroppedChunks => Interlocked.Read(ref _droppedChunks);

    /// <summary>Initializes a production <see cref="StreamingAsrClient"/>.</summary>
    public StreamingAsrClient(StreamingAsrOptions options, ILogSink? log = null)
        : this(options, () => new ClientWebSocketAdapter(TimeSpan.FromSeconds(15)), log)
    {
    }

    internal StreamingAsrClient(
        StreamingAsrOptions options,
        Func<IManagedWebSocket> socketFactory,
        ILogSink? log = null)
    {
        _options = options ?? throw new ArgumentNullException(nameof(options));
        _socketFactory = socketFactory ?? throw new ArgumentNullException(nameof(socketFactory));
        _log = log ?? NullLogSink.Instance;

        _audioQueue = CreateAudioQueue(options.QueueCapacity);
    }

    private static Channel<byte[]> CreateAudioQueue(int queueCapacity)
    {
        int cap = Math.Clamp(queueCapacity, 8, 2048);
        return Channel.CreateBounded<byte[]>(new BoundedChannelOptions(cap)
        {
            SingleReader = true,
            SingleWriter = false,
            FullMode = BoundedChannelFullMode.DropOldest,
        });
    }

    /// <summary>Resolves the WebSocket URI and opens + handshakes the ASR session.</summary>
    public async Task ConnectAsync(CancellationToken ct = default)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        string apiKey = TextRedaction.Trimmed(_options.ApiKey);
        Uri uri = ResolveTargetUri(out bool requiresKey);
        if (EndpointValidator.HasQuerySecret(uri, out string? offending))
        {
            throw new DiveError($"请移除地址中的密钥参数（{offending}），改填 API 密钥栏。");
        }
        if (requiresKey && (apiKey.Length == 0 || apiKey.Any(char.IsWhiteSpace)))
        {
            throw new DiveError("语音识别连接配置无效，请检查 API 密钥。");
        }

        IManagedWebSocket socket = _socketFactory();
        ConfigureHeaders(socket, apiKey);

        try
        {
            await socket.ConnectAsync(uri, ct).ConfigureAwait(false);
            await SendHandshakeAsync(socket, ct).ConfigureAwait(false);
        }
        catch
        {
            await socket.DisposeAsync().ConfigureAwait(false);
            throw;
        }

        var cts = new CancellationTokenSource();
        Channel<byte[]> freshQueue = CreateAudioQueue(_options.QueueCapacity);
        lock (_stateLock)
        {
            if (_connected)
            {
                cts.Dispose();
                throw new InvalidOperationException("StreamingAsrClient is already connected; call CloseAsync first.");
            }
            _audioQueue = freshQueue;
            _socket = socket;
            _cts = cts;
            _connected = true;
            _eosRequested = false;
            _stopSending = false;
            _eosSentTcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            _senderTask = Task.Run(() => RunSenderLoopAsync(socket, freshQueue, cts.Token));
        }
    }

    /// <summary>
    /// Enqueues an even-byte mono 16 kHz PCM16 chunk into the bounded outbound queue.
    /// Rejects odd byte lengths and returns <c>false</c> after EOS or disconnect.
    /// </summary>
    public bool TryEnqueueAudio(ReadOnlySpan<byte> pcm16Bytes)
    {
        if (pcm16Bytes.IsEmpty)
        {
            return true;
        }
        if ((pcm16Bytes.Length & 1) != 0)
        {
            throw new ArgumentException("PCM16 byte length must be even.", nameof(pcm16Bytes));
        }
        Channel<byte[]> queue;
        lock (_stateLock)
        {
            if (!_connected || _disposed || _eosRequested) return false;
            queue = _audioQueue;
        }
        if (queue.Reader.Count >= Math.Clamp(_options.QueueCapacity, 8, 2048))
        {
            Interlocked.Increment(ref _droppedChunks);
        }
        return queue.Writer.TryWrite(pcm16Bytes.ToArray());
    }

    /// <summary>
    /// Signals end-of-stream, flushes all queued audio chunks in order, transmits the protocol
    /// finish/EOS packet, and waits for transmission completion within the flush timeout.
    /// </summary>
    public async Task FlushEosAsync(CancellationToken ct = default)
    {
        Task<bool>? eosSentTask;
        Channel<byte[]> queue;
        lock (_stateLock)
        {
            if (!_connected || _disposed) return;
            _eosRequested = true;
            queue = _audioQueue;
            eosSentTask = _eosSentTcs?.Task;
        }
        queue.Writer.TryComplete();

        if (eosSentTask is not null)
        {
            TimeSpan timeout = _options.EosFlushTimeout ?? TimeSpan.FromSeconds(5);
            try
            {
                await eosSentTask.WaitAsync(timeout, ct).ConfigureAwait(false);
            }
            catch (TimeoutException)
            {
                if (_log.IsEnabled(LogLevel.Warning))
                {
                    _log.Write(LogLevel.Warning, nameof(StreamingAsrClient), "EOS flush timed out.");
                }
            }
        }
    }

    /// <summary>Reads the next meaningful <see cref="SpeechPacket"/>, skipping heartbeats and non-transcript events.</summary>
    public async Task<SpeechPacket?> ReceiveAsync(CancellationToken ct = default)
    {
        IManagedWebSocket? socket;
        lock (_stateLock)
        {
            socket = _socket;
        }
        if (socket is null)
        {
            return null;
        }

        byte[] chunk = new byte[16 * 1024];
        using var buffer = new MemoryStream();
        while (!ct.IsCancellationRequested && socket.State == WebSocketState.Open)
        {
            buffer.SetLength(0);
            ValueWebSocketReceiveResult result;
            do
            {
                result = await socket.ReceiveAsync(chunk, ct).ConfigureAwait(false);
                if (result.MessageType == WebSocketMessageType.Close)
                {
                    return null;
                }
                if (buffer.Length + result.Count > MaxInboundPacketBytes)
                {
                    throw new DiveError("语音识别事件超出 1 MiB 限制。");
                }
                buffer.Write(chunk, 0, result.Count);
            }
            while (!result.EndOfMessage);

            byte[] payload = buffer.ToArray();
            SpeechPacket? packet = ParseInboundFrame(payload, result.MessageType);
            if (packet is not null)
            {
                return packet;
            }
        }
        return null;
    }

    /// <summary>Streams recognized packets asynchronously until EOS or cancellation.</summary>
    public async IAsyncEnumerable<SpeechPacket> ReadPacketsAsync(
        [System.Runtime.CompilerServices.EnumeratorCancellation] CancellationToken ct = default)
    {
        while (!ct.IsCancellationRequested)
        {
            SpeechPacket? packet = await ReceiveAsync(ct).ConfigureAwait(false);
            if (packet is null) yield break;
            yield return packet;
            if (packet.IsLast) yield break;
        }
    }

    /// <summary>Closes the WebSocket cleanly and disposes background resources.</summary>
    public async Task CloseAsync(CancellationToken ct = default)
    {
        IManagedWebSocket? socket;
        CancellationTokenSource? cts;
        Task? sender;
        Channel<byte[]> queue;
        lock (_stateLock)
        {
            if (!_connected && _socket is null) return;
            _connected = false;
            _eosRequested = true;
            _stopSending = true;
            socket = _socket;
            _socket = null;
            cts = _cts;
            _cts = null;
            sender = _senderTask;
            _senderTask = null;
            queue = _audioQueue;
            _eosSentTcs?.TrySetResult(false);
        }

        queue.Writer.TryComplete();
        if (sender is not null && !sender.IsCompleted)
        {
            // Give the sender loop a brief window to notice _stopSending without cancelling cts before CloseAsync.
            await Task.WhenAny(sender, Task.Delay(250, CancellationToken.None)).ConfigureAwait(false);
        }
        if (socket is not null)
        {
            try
            {
                if (socket.State is WebSocketState.Open or WebSocketState.CloseReceived)
                {
                    using var closeCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    closeCts.CancelAfter(TimeSpan.FromSeconds(2));
                    await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "asr_close", closeCts.Token).ConfigureAwait(false);
                }
            }
            catch (Exception ex) when (ex is WebSocketException or OperationCanceledException)
            {
                socket.Abort();
            }
            finally
            {
                if (cts is not null)
                {
                    try { cts.Cancel(); } catch (ObjectDisposedException) { }
                }
                await socket.DisposeAsync().ConfigureAwait(false);
            }
        }
        else if (cts is not null)
        {
            try { cts.Cancel(); } catch (ObjectDisposedException) { }
        }
        if (sender is not null)
        {
            try { await sender.ConfigureAwait(false); }
            catch (Exception ex) when (ex is OperationCanceledException or WebSocketException or IOException) { }
        }
        cts?.Dispose();
    }

    /// <inheritdoc />
    public async ValueTask DisposeAsync()
    {
        if (_disposed) return;
        _disposed = true;
        await CloseAsync().ConfigureAwait(false);
    }

    // -------------------------------------------------------------------------
    // Public pure framing helpers (unit-testable without sockets)
    // -------------------------------------------------------------------------

    /// <summary>Builds a DashScope duplex <c>run-task</c> or <c>finish-task</c> command JSON.</summary>
    public static string BuildDashScopeCommand(AsrProtocolKind protocol, string taskId, bool finish)
    {
        var header = new Dictionary<string, object?>
        {
            ["action"] = finish ? "finish-task" : "run-task",
            ["task_id"] = taskId,
            ["streaming"] = "duplex",
        };
        var payload = new Dictionary<string, object?>
        {
            ["input"] = new Dictionary<string, object?>(),
        };
        if (!finish)
        {
            var parameters = new Dictionary<string, object?>
            {
                ["format"] = "pcm",
                ["sample_rate"] = 16000,
                ["max_sentence_silence"] = 320,
                ["language_hints"] = new[] { "zh" },
                ["heartbeat"] = true,
            };
            if (protocol == AsrProtocolKind.DashScopeQwen)
            {
                parameters["vad_model"] = "near_meeting_16k";
            }
            payload["task_group"] = "audio";
            payload["task"] = "asr";
            payload["function"] = "recognition";
            payload["model"] = protocol == AsrProtocolKind.DashScopeQwen
                ? "qwen-audio-3.1-asr-flash-streaming"
                : "fun-asr-realtime";
            payload["parameters"] = parameters;
        }
        return StrictJson.SerializeCanonical(new Dictionary<string, object?>
        {
            ["header"] = header,
            ["payload"] = payload,
        });
    }

    /// <summary>Parses a DashScope duplex JSON event validating matching <paramref name="expectedTaskId"/>.</summary>
    public static (bool Started, bool Skipped, SpeechPacket? Packet) ParseDashScopeEvent(
        ReadOnlySpan<byte> utf8Json,
        string expectedTaskId)
    {
        using JsonDocument doc = StrictJson.ParseDocument(utf8Json, MaxInboundPacketBytes, maxDepth: 16);
        JsonElement root = doc.RootElement;
        if (root.ValueKind != JsonValueKind.Object
            || !root.TryGetProperty("header", out JsonElement header)
            || header.ValueKind != JsonValueKind.Object
            || !header.TryGetProperty("event", out JsonElement eventEl)
            || eventEl.ValueKind != JsonValueKind.String
            || !header.TryGetProperty("task_id", out JsonElement idEl)
            || !string.Equals(idEl.GetString(), expectedTaskId, StringComparison.Ordinal))
        {
            throw new DiveError("百炼识别事件格式错误或任务编号不匹配。");
        }

        string evt = eventEl.GetString() ?? string.Empty;
        switch (evt)
        {
            case "task-started":
                return (true, false, null);
            case "task-failed":
            {
                string rawCode = header.TryGetProperty("error_code", out JsonElement codeEl) && codeEl.ValueKind == JsonValueKind.String
                    ? codeEl.GetString() ?? string.Empty
                    : string.Empty;
                string safeCode = IsValidDashScopeErrorCode(rawCode) ? rawCode : "服务异常";
                throw new DiveError($"百炼语音识别失败（{safeCode}），请检查该模型权限和额度。");
            }
            case "task-finished":
                return (false, false, new SpeechPacket(string.Empty, [], IsLast: true));
            case "result-generated":
            {
                if (!root.TryGetProperty("payload", out JsonElement payload)
                    || payload.ValueKind != JsonValueKind.Object
                    || !payload.TryGetProperty("output", out JsonElement output)
                    || output.ValueKind != JsonValueKind.Object
                    || !output.TryGetProperty("sentence", out JsonElement sentence)
                    || sentence.ValueKind != JsonValueKind.Object)
                {
                    throw new DiveError("百炼识别事件格式错误或任务编号不匹配。");
                }
                if (sentence.TryGetProperty("heartbeat", out JsonElement hb) && hb.ValueKind == JsonValueKind.True)
                {
                    return (false, true, null);
                }
                string text = sentence.TryGetProperty("text", out JsonElement tEl) && tEl.ValueKind == JsonValueKind.String
                    ? tEl.GetString() ?? string.Empty
                    : string.Empty;
                if (TextRedaction.Trimmed(text).Length == 0)
                {
                    return (false, true, null);
                }

                int sidVal = 0;
                bool hasSentenceId = sentence.TryGetProperty("sentence_id", out JsonElement sidEl) && sidEl.TryGetInt32(out sidVal);
                int number;
                if (hasSentenceId)
                {
                    number = sidVal;
                }
                else if (sentence.TryGetProperty("begin_time", out JsonElement btEl) && btEl.TryGetInt32(out int bt))
                {
                    number = bt;
                }
                else
                {
                    throw new DiveError("百炼识别事件缺少有效句编号。");
                }
                if (number < 0) throw new DiveError("百炼识别事件句编号无效。");

                bool isFinal = (sentence.TryGetProperty("sentence_end", out JsonElement seEl) && seEl.ValueKind == JsonValueKind.True)
                    || (sentence.TryGetProperty("end_time", out JsonElement etEl) && etEl.ValueKind == JsonValueKind.Number);
                return (false, false, new SpeechPacket(text, [], IsLast: false, SentenceId: number, SentenceEnded: isFinal, SentenceIdIsTimestamp: !hasSentenceId));
            }
            default:
                return (false, true, null);
        }
    }

    /// <summary>Packs an Ark binary streaming ASR frame (4-byte header + big-endian length + payload).</summary>
    public static byte[] PackArkFrame(byte messageTypeAndFlags, ReadOnlySpan<byte> payload)
    {
        byte[] packet = new byte[8 + payload.Length];
        packet[0] = 0x11;
        packet[1] = messageTypeAndFlags;
        packet[2] = messageTypeAndFlags == 0x10 ? (byte)0x10 : (byte)0x00;
        packet[3] = 0x00;
        BinaryPrimitives.WriteUInt32BigEndian(packet.AsSpan(4, 4), (uint)payload.Length);
        payload.CopyTo(packet.AsSpan(8));
        return packet;
    }

    /// <summary>
    /// Unpacks a Volcengine Ark binary streaming ASR server response packet with safe
    /// 2 MiB gzip bomb-capped decompression.
    /// </summary>
    public static SpeechPacket UnpackArkFrame(ReadOnlySpan<byte> frame)
    {
        const string malformed = "火山语音响应不完整。";
        if (frame.Length < 8 || (frame[0] >> 4) != 1)
        {
            throw new DiveError(malformed);
        }

        int msgType = frame[1] >> 4;
        int flags = frame[1] & 0x0F;
        int offset = (frame[0] & 0x0F) * 4;
        if (offset < 4 || offset > frame.Length)
        {
            throw new DiveError(malformed);
        }

        static int ReadInt32Be(ReadOnlySpan<byte> data, ref int pos)
        {
            if (pos + 4 > data.Length) throw new DiveError(malformed);
            int val = BinaryPrimitives.ReadInt32BigEndian(data.Slice(pos, 4));
            pos += 4;
            return val;
        }

        if ((flags & 1) != 0) _ = ReadInt32Be(frame, ref offset);
        if ((flags & 4) != 0) _ = ReadInt32Be(frame, ref offset);

        if (msgType == 15)
        {
            int errCode = ReadInt32Be(frame, ref offset);
            throw new DiveError($"火山识别返回 {errCode}，请检查套餐权限和额度。");
        }
        if (msgType != 9)
        {
            throw new DiveError(malformed);
        }

        int payloadLen = ReadInt32Be(frame, ref offset);
        if (payloadLen <= 0 || payloadLen > MaxInboundPacketBytes || offset + payloadLen > frame.Length)
        {
            throw new DiveError(malformed);
        }

        ReadOnlySpan<byte> rawPayload = frame.Slice(offset, payloadLen);
        int compression = frame[2] & 0x0F;
        byte[] jsonBytes;
        if (compression == 1)
        {
            jsonBytes = SafeGunzip(rawPayload, MaxDecompressedBytes);
        }
        else if (compression == 0)
        {
            jsonBytes = rawPayload.ToArray();
        }
        else
        {
            throw new DiveError(malformed);
        }

        using JsonDocument doc = StrictJson.ParseDocument(jsonBytes, MaxDecompressedBytes, maxDepth: 16);
        JsonElement root = doc.RootElement;
        if (root.ValueKind != JsonValueKind.Object)
        {
            throw new DiveError(malformed);
        }

        if (root.TryGetProperty("code", out JsonElement codeEl) && codeEl.TryGetInt32(out int code)
            && code is not (0 or 1000 or 20_000_000))
        {
            throw new DiveError($"火山语音识别错误 {code}。");
        }

        JsonElement result = default;
        bool hasResult = false;
        if (root.TryGetProperty("result", out JsonElement resEl))
        {
            if (resEl.ValueKind == JsonValueKind.Object) { result = resEl; hasResult = true; }
            else if (resEl.ValueKind == JsonValueKind.Array && resEl.GetArrayLength() > 0 && resEl[0].ValueKind == JsonValueKind.Object)
            {
                result = resEl[0];
                hasResult = true;
            }
        }

        string text = string.Empty;
        var parts = new List<SpeechPart>();
        if (hasResult)
        {
            if (result.TryGetProperty("text", out JsonElement tEl) && tEl.ValueKind == JsonValueKind.String)
            {
                text = tEl.GetString() ?? string.Empty;
            }
            if (result.TryGetProperty("utterances", out JsonElement uttEl) && uttEl.ValueKind == JsonValueKind.Array)
            {
                foreach (JsonElement item in uttEl.EnumerateArray())
                {
                    if (item.ValueKind != JsonValueKind.Object) continue;
                    string uText = item.TryGetProperty("text", out JsonElement ut) && ut.ValueKind == JsonValueKind.String
                        ? ut.GetString() ?? string.Empty
                        : string.Empty;
                    if (TextRedaction.Trimmed(uText).Length == 0) continue;
                    int start = item.TryGetProperty("start_time", out JsonElement st) && st.TryGetInt32(out int sv) ? sv : -1;
                    int end = item.TryGetProperty("end_time", out JsonElement et) && et.TryGetInt32(out int ev) ? ev : -1;
                    bool definite = item.TryGetProperty("definite", out JsonElement df) && df.ValueKind == JsonValueKind.True;
                    parts.Add(new SpeechPart(uText, start, end, definite));
                }
            }
        }

        return new SpeechPacket(text, parts, IsLast: (flags & 2) != 0);
    }

    // -------------------------------------------------------------------------
    // Internal transport helpers
    // -------------------------------------------------------------------------

    private Uri ResolveTargetUri(out bool requiresKey)
    {
        switch (_options.Protocol)
        {
            case AsrProtocolKind.DashScopeQwen:
            case AsrProtocolKind.DashScopeFun:
                requiresKey = true;
                return EndpointValidator.GetDashScopeAsrUri(_options.EndpointBaseUrl);

            case AsrProtocolKind.ArkBinary:
                requiresKey = true;
                return new Uri(EndpointValidator.ArkPlanSpeechWebSocketUrl);

            case AsrProtocolKind.RealtimeWs:
            {
                string model = TextRedaction.Trimmed(_options.Model);
                if (model.Length == 0) throw new DiveError("请先填写实时语音模型名称。");
                Uri uri = EndpointValidator.BuildRealtimeUri(_options.EndpointBaseUrl, model, _options.RealtimeUrlOverride);
                requiresKey = !EndpointValidator.IsLocalHost(uri.Host);
                return uri;
            }

            default:
                throw new ArgumentOutOfRangeException(nameof(_options.Protocol));
        }
    }

    private void ConfigureHeaders(IManagedWebSocket socket, string apiKey)
    {
        if (_options.Protocol == AsrProtocolKind.ArkBinary)
        {
            string reqId = Guid.NewGuid().ToString("D");
            socket.SetRequestHeader("X-Api-Key", apiKey);
            socket.SetRequestHeader("X-Api-Resource-Id", "volc.seedasr.sauc.duration");
            socket.SetRequestHeader("X-Api-Request-Id", reqId);
            socket.SetRequestHeader("X-Api-Connect-Id", reqId);
            return;
        }
        if (apiKey.Length > 0)
        {
            socket.SetRequestHeader("Authorization", $"Bearer {apiKey}");
        }
        if (_options.Protocol == AsrProtocolKind.RealtimeWs)
        {
            socket.SetRequestHeader("OpenAI-Beta", "realtime=v1");
        }
    }

    private async Task SendHandshakeAsync(IManagedWebSocket socket, CancellationToken ct)
    {
        switch (_options.Protocol)
        {
            case AsrProtocolKind.DashScopeQwen:
            case AsrProtocolKind.DashScopeFun:
            {
                string cmd = BuildDashScopeCommand(_options.Protocol, _taskId, finish: false);
                await socket.SendAsync(Encoding.UTF8.GetBytes(cmd), WebSocketMessageType.Text, true, ct).ConfigureAwait(false);
                // Confirm server task-started event before opening streaming loop.
                byte[] chunk = new byte[8192];
                using var ms = new MemoryStream();
                ValueWebSocketReceiveResult r;
                do
                {
                    r = await socket.ReceiveAsync(chunk, ct).ConfigureAwait(false);
                    if (r.MessageType == WebSocketMessageType.Close || ms.Length + r.Count > MaxInboundPacketBytes)
                    {
                        throw new DiveError("百炼未确认语音任务。");
                    }
                    ms.Write(chunk, 0, r.Count);
                }
                while (!r.EndOfMessage);

                var (started, _, _) = ParseDashScopeEvent(ms.ToArray(), _taskId);
                if (!started) throw new DiveError("百炼未确认语音任务。");
                break;
            }
            case AsrProtocolKind.ArkBinary:
            {
                string meta = StrictJson.SerializeCanonical(new Dictionary<string, object?>
                {
                    ["user"] = new Dictionary<string, object?> { ["uid"] = "AirCue" },
                    ["audio"] = new Dictionary<string, object?>
                    {
                        ["format"] = "pcm",
                        ["codec"] = "raw",
                        ["rate"] = 16000,
                        ["bits"] = 16,
                        ["channel"] = 1,
                    },
                    ["request"] = new Dictionary<string, object?>
                    {
                        ["model_name"] = "bigmodel",
                        ["enable_itn"] = true,
                        ["enable_punc"] = true,
                        ["show_utterances"] = true,
                        ["enable_nonstream"] = true,
                        ["end_window_size"] = 320,
                        ["result_type"] = "full",
                    },
                });
                byte[] frame = PackArkFrame(0x10, Encoding.UTF8.GetBytes(meta));
                await socket.SendAsync(frame, WebSocketMessageType.Binary, true, ct).ConfigureAwait(false);
                break;
            }
            case AsrProtocolKind.RealtimeWs:
            {
                string txModel = TextRedaction.Trimmed(_options.TranscriptionModel);
                if (txModel.Length == 0)
                {
                    txModel = EndpointValidator.IsDashScopeEndpoint(_options.EndpointBaseUrl)
                        ? "gummy-realtime-v1"
                        : _options.Model.Trim();
                }
                string evt = StrictJson.SerializeCanonical(new Dictionary<string, object?>
                {
                    ["event_id"] = $"evt_{Guid.NewGuid().ToString("N")[..12]}",
                    ["type"] = "session.update",
                    ["session"] = new Dictionary<string, object?>
                    {
                        ["modalities"] = new[] { "text" },
                        ["instructions"] = "你是实时语音转写通道，只忠实识别用户语音。",
                        ["input_audio_format"] = "pcm16",
                        ["input_audio_transcription"] = new Dictionary<string, object?> { ["model"] = txModel },
                        ["turn_detection"] = new Dictionary<string, object?>
                        {
                            ["type"] = "server_vad",
                            ["threshold"] = 0.4,
                            ["prefix_padding_ms"] = 180,
                            ["silence_duration_ms"] = 300,
                        },
                    },
                });
                await socket.SendAsync(Encoding.UTF8.GetBytes(evt), WebSocketMessageType.Text, true, ct).ConfigureAwait(false);
                break;
            }
        }
    }

    private async Task RunSenderLoopAsync(IManagedWebSocket socket, Channel<byte[]> audioQueue, CancellationToken ct)
    {
        try
        {
            await foreach (byte[] pcm in audioQueue.Reader.ReadAllAsync(ct).ConfigureAwait(false))
            {
                if (_stopSending)
                {
                    lock (_stateLock) { _eosSentTcs?.TrySetResult(false); }
                    return;
                }
                await SendAudioChunkAsync(socket, pcm, isLast: false, ct).ConfigureAwait(false);
            }

            if (_stopSending)
            {
                lock (_stateLock) { _eosSentTcs?.TrySetResult(false); }
                return;
            }

            // Channel completed via FlushEosAsync -> transmit non-droppable EOS frame.
            await SendEosFrameAsync(socket, ct).ConfigureAwait(false);
            lock (_stateLock) { _eosSentTcs?.TrySetResult(true); }
        }
        catch (OperationCanceledException)
        {
            lock (_stateLock) { _eosSentTcs?.TrySetResult(false); }
        }
        catch (Exception ex) when (ex is WebSocketException or IOException)
        {
            lock (_stateLock) { _eosSentTcs?.TrySetResult(false); }
            if (_log.IsEnabled(LogLevel.Warning))
            {
                _log.Write(LogLevel.Warning, nameof(StreamingAsrClient),
                    $"ASR send loop ended: {SecretRedactor.Redact(ex.Message)}");
            }
        }
    }

    private Task SendAudioChunkAsync(IManagedWebSocket socket, byte[] pcm, bool isLast, CancellationToken ct) =>
        _options.Protocol switch
        {
            AsrProtocolKind.DashScopeQwen or AsrProtocolKind.DashScopeFun =>
                socket.SendAsync(pcm, WebSocketMessageType.Binary, true, ct),
            AsrProtocolKind.ArkBinary =>
                socket.SendAsync(PackArkFrame(isLast ? (byte)0x22 : (byte)0x20, pcm), WebSocketMessageType.Binary, true, ct),
            AsrProtocolKind.RealtimeWs =>
                socket.SendAsync(
                    Encoding.UTF8.GetBytes(StrictJson.SerializeCanonical(new Dictionary<string, object?>
                    {
                        ["type"] = "input_audio_buffer.append",
                        ["audio"] = Convert.ToBase64String(pcm),
                    })),
                    WebSocketMessageType.Text,
                    true,
                    ct),
            _ => Task.CompletedTask,
        };

    private Task SendEosFrameAsync(IManagedWebSocket socket, CancellationToken ct) =>
        _options.Protocol switch
        {
            AsrProtocolKind.DashScopeQwen or AsrProtocolKind.DashScopeFun =>
                socket.SendAsync(Encoding.UTF8.GetBytes(BuildDashScopeCommand(_options.Protocol, _taskId, finish: true)), WebSocketMessageType.Text, true, ct),
            AsrProtocolKind.ArkBinary =>
                socket.SendAsync(PackArkFrame(0x22, []), WebSocketMessageType.Binary, true, ct),
            AsrProtocolKind.RealtimeWs =>
                socket.SendAsync(Encoding.UTF8.GetBytes("{\"type\":\"input_audio_buffer.commit\"}"), WebSocketMessageType.Text, true, ct),
            _ => Task.CompletedTask,
        };

    private SpeechPacket? ParseInboundFrame(byte[] payload, WebSocketMessageType messageType) =>
        _options.Protocol switch
        {
            AsrProtocolKind.DashScopeQwen or AsrProtocolKind.DashScopeFun =>
                ParseDashScopeEvent(payload, _taskId).Packet,
            AsrProtocolKind.ArkBinary =>
                messageType == WebSocketMessageType.Binary
                    ? UnpackArkFrame(payload)
                    : throw new DiveError("火山语音未返回二进制数据。"),
            AsrProtocolKind.RealtimeWs =>
                ParseRealtimeWsEvent(payload),
            _ => null,
        };

    private SpeechPacket? ParseRealtimeWsEvent(ReadOnlySpan<byte> utf8)
    {
        using JsonDocument doc = StrictJson.ParseDocument(utf8, MaxInboundPacketBytes, maxDepth: 16);
        JsonElement root = doc.RootElement;
        if (root.ValueKind != JsonValueKind.Object
            || !root.TryGetProperty("type", out JsonElement typeEl)
            || typeEl.ValueKind != JsonValueKind.String)
        {
            return null;
        }

        string type = typeEl.GetString() ?? string.Empty;
        switch (type)
        {
            case "error":
            {
                string msg = root.TryGetProperty("error", out JsonElement errObj)
                    && errObj.ValueKind == JsonValueKind.Object
                    && errObj.TryGetProperty("message", out JsonElement mEl)
                    && mEl.ValueKind == JsonValueKind.String
                    ? mEl.GetString() ?? "自定义实时语音返回错误。"
                    : "自定义实时语音返回错误。";
                throw new DiveError(SecretRedactor.Redact(msg));
            }
            case "input_audio_buffer.speech_started":
            {
                int sid;
                lock (_stateLock)
                {
                    _realtimeTranscript = string.Empty;
                    _realtimeSentenceCounter++;
                    _realtimeActiveSentenceId = _realtimeSentenceCounter;
                    sid = _realtimeActiveSentenceId;
                }
                return new SpeechPacket(string.Empty, [], IsLast: false, SentenceId: sid, SpeechActivity: true);
            }
            case "input_audio_buffer.speech_stopped":
            {
                int sid;
                lock (_stateLock) { sid = _realtimeActiveSentenceId; }
                return new SpeechPacket(string.Empty, [], IsLast: false, SentenceId: sid, SpeechActivity: false);
            }
            case "conversation.item.input_audio_transcription.delta":
            {
                string delta = root.TryGetProperty("delta", out JsonElement dEl) && dEl.ValueKind == JsonValueKind.String
                    ? dEl.GetString() ?? string.Empty
                    : root.TryGetProperty("stash", out JsonElement stEl) && stEl.ValueKind == JsonValueKind.String
                        ? stEl.GetString() ?? string.Empty
                        : string.Empty;
                if (delta.Length == 0) return null;
                string text;
                int sid;
                lock (_stateLock)
                {
                    _realtimeTranscript += delta;
                    text = _realtimeTranscript;
                    sid = _realtimeActiveSentenceId;
                }
                return new SpeechPacket(text, [], IsLast: false, SentenceId: sid, SentenceEnded: false);
            }
            case "conversation.item.input_audio_transcription.completed":
            {
                string final = root.TryGetProperty("transcript", out JsonElement trEl) && trEl.ValueKind == JsonValueKind.String
                    ? TextRedaction.Trimmed(trEl.GetString())
                    : string.Empty;
                string resolved;
                int completedId;
                lock (_stateLock)
                {
                    resolved = final.Length > 0 ? final : _realtimeTranscript.Trim();
                    _realtimeTranscript = string.Empty;
                    completedId = _realtimeActiveSentenceId;
                    _realtimeSentenceCounter++;
                    _realtimeActiveSentenceId = _realtimeSentenceCounter;
                }
                return resolved.Length == 0
                    ? null
                    : new SpeechPacket(resolved, [], IsLast: false, SentenceId: completedId, SentenceEnded: true);
            }
            default:
                return null;
        }
    }

    private static bool IsValidDashScopeErrorCode(string value)
    {
        if (value.Length is < 1 or > 60) return false;
        for (int i = 0; i < value.Length; i++)
        {
            char c = value[i];
            if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c is '.' or '_'))
            {
                return false;
            }
        }
        return true;
    }

    private static byte[] SafeGunzip(ReadOnlySpan<byte> compressed, int maxBytes)
    {
        using var input = new MemoryStream(compressed.ToArray(), writable: false);
        using var gzip = new GZipStream(input, CompressionMode.Decompress);
        using var output = new MemoryStream();
        byte[] buffer = new byte[8192];
        int total = 0;
        while (true)
        {
            int read = gzip.Read(buffer, 0, buffer.Length);
            if (read == 0) break;
            total += read;
            if (total > maxBytes)
            {
                throw new DiveError("火山语音解压数据超过安全上限。");
            }
            output.Write(buffer, 0, read);
        }
        return output.ToArray();
    }
}
