using System.Text.Json;
using System.Threading.Channels;
using AirCue.Core.Domain;
using AirCue.Core.Interfaces;
using AirCue.Core.Routing;
using AirCue.Core.Storage;
using CoreAction = AirCue.Core.Domain.Action;

namespace AirCue.Core.Live;

/// <summary>Negotiated realtime voice/vision session route.</summary>
public enum WebRtcRoute
{
    /// <summary>Screen sharing disabled by user consent.</summary>
    SharingOff,
    /// <summary>Audio-only session (no vision input).</summary>
    AudioOnly,
    /// <summary>Full tool-calling vision + audio live session.</summary>
    LiveTools,
    /// <summary>JSON-object fallback live session.</summary>
    LiveJson,
    /// <summary>Negotiated route could not verify vision support.</summary>
    Unknown,
}

/// <summary>Helper extensions for <see cref="WebRtcRoute"/>.</summary>
public static class WebRtcRouteExtensions
{
    /// <summary>True when vision + live decision routing is active.</summary>
    public static bool IsLive(this WebRtcRoute route) => route is WebRtcRoute.LiveTools or WebRtcRoute.LiveJson;
}

/// <summary>
/// Pre-connected realtime session reservation pool mirroring macOS <c>WebRTCReservationPool</c>.
/// Keeps at most one warm peer ready with TTL reaping so voice invocation starts quickly.
/// </summary>
public sealed class WebRtcReservationPool : IAsyncDisposable
{
    private sealed record Signature(
        string Endpoint,
        string Model,
        string? OverrideUrl,
        bool GuideMode,
        bool VoiceReply,
        bool ScreenAllowed,
        bool HasApps,
        LiveDirectPolicy DirectPolicy);

    /// <summary>Reserved ready peer paired with its negotiated route and memory summary.</summary>
    public sealed record ReadyPeer(IWebRTCPeer Peer, WebRtcRoute Route, string MemorySummary);

    private readonly object _gate = new();
    private readonly TimeSpan _ttl;
    private readonly INanoClock _clock;
    private ReadyPeer? _reserved;
    private Signature? _reservedSig;
    private DateTimeOffset _createdAt;
    private CancellationTokenSource? _reaperCts;

    /// <summary>Initializes the reservation pool with a configurable TTL (default 40s).</summary>
    public WebRtcReservationPool(TimeSpan? ttl = null, INanoClock? clock = null)
    {
        _ttl = ttl ?? TimeSpan.FromSeconds(40);
        _clock = clock ?? SystemNanoClock.Shared;
    }

    /// <summary>True when a healthy warm peer is currently reserved.</summary>
    public bool HasReserved
    {
        get { lock (_gate) return _reserved is not null && _reserved.Peer.IsConnected; }
    }

    /// <summary>Builds the realtime session update configuration payload.</summary>
    public static Dictionary<string, object?> BuildSessionConfig(
        bool guideMode,
        bool voiceReply,
        IReadOnlyList<string> apps,
        WebRtcRoute route = WebRtcRoute.SharingOff,
        string memorySummary = "",
        LiveDirectPolicy directPolicy = LiveDirectPolicy.Full)
    {
        var safeApps = apps
            .Select(TextRedaction.Trimmed)
            .Where(static a => a.Length is >= 1 and <= 80
                && string.Equals(a, TextRedaction.Redact(a), StringComparison.Ordinal)
                && !a.Contains('/')
                && !a.Contains('\\')
                && !a.Any(static c => char.IsControl(c) || c is '\r' or '\n'))
            .ToList();
        string appSummary = safeApps.Count == 0 ? string.Empty : TextRedaction.TruncateCharacters(string.Join('、', safeApps), 800);
        string safeMemory = route.IsLive()
            ? TextRedaction.Compact(TextRedaction.Redact(memorySummary), 640)
            : string.Empty;

        string instructions = route.IsLive()
            ? LiveDecision.BuildDirective(guideMode, route == WebRtcRoute.LiveJson, appSummary, safeMemory, directPolicy)
            : "你是全双工语音指令接收通道。仅回复「好」，不展开说明。";

        return new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["modalities"] = voiceReply ? new[] { "text", "audio" } : new[] { "text" },
            ["instructions"] = instructions,
            ["turn_detection"] = new Dictionary<string, object?>(StringComparer.Ordinal)
            {
                ["type"] = "server_vad",
                ["threshold"] = 0.52,
                ["prefix_padding_ms"] = 140,
                ["silence_duration_ms"] = 240,
            },
            ["tools"] = route == WebRtcRoute.LiveTools
                ? LiveDecision.BuildTools(guideMode, directPolicy)
                : Array.Empty<object>(),
        };
    }

    /// <summary>Stores a warm connected peer with automatic TTL expiration.</summary>
    public async Task ReserveAsync(
        IWebRTCPeer peer,
        string endpoint,
        string model,
        string? overrideUrl,
        bool guideMode,
        bool voiceReply,
        bool screenAllowed,
        bool hasApps,
        LiveDirectPolicy directPolicy,
        WebRtcRoute route,
        string memorySummary = "")
    {
        ArgumentNullException.ThrowIfNull(peer);
        ReadyPeer? previous;
        CancellationTokenSource reaper;
        var sig = new Signature(endpoint, model, overrideUrl, guideMode, voiceReply, screenAllowed, hasApps, directPolicy);
        lock (_gate)
        {
            previous = _reserved;
            _reaperCts?.Cancel();
            _reaperCts?.Dispose();
            reaper = new CancellationTokenSource();
            _reaperCts = reaper;
            _reserved = new ReadyPeer(peer, route, TextRedaction.Compact(TextRedaction.Redact(memorySummary), 640));
            _reservedSig = sig;
            _createdAt = _clock.UtcNow;
        }

        if (previous is not null)
        {
            await previous.Peer.DisconnectAsync().ConfigureAwait(false);
        }

        _ = Task.Run(async () =>
        {
            try
            {
                await _clock.DelayAsync(_ttl, reaper.Token).ConfigureAwait(false);
                await ExpireIfCurrentAsync(reaper).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
            }
        });
    }

    /// <summary>Claims the reserved peer if signature matches, healthy, and within TTL.</summary>
    public ReadyPeer? Claim(
        string endpoint,
        string model,
        string? overrideUrl,
        bool guideMode,
        bool voiceReply,
        bool screenAllowed,
        bool hasApps,
        LiveDirectPolicy directPolicy)
    {
        var sig = new Signature(endpoint, model, overrideUrl, guideMode, voiceReply, screenAllowed, hasApps, directPolicy);
        ReadyPeer? entry;
        Signature? entrySig;
        DateTimeOffset created;
        CancellationTokenSource? reaper;
        lock (_gate)
        {
            entry = _reserved;
            entrySig = _reservedSig;
            created = _createdAt;
            reaper = _reaperCts;
            _reserved = null;
            _reservedSig = null;
            _reaperCts = null;
        }

        reaper?.Cancel();
        reaper?.Dispose();
        if (entry is null) return null;

        if (Equals(entrySig, sig) && entry.Peer.IsConnected && (_clock.UtcNow - created) < _ttl)
        {
            return entry;
        }
        _ = entry.Peer.DisconnectAsync();
        return null;
    }

    /// <summary>Disposes and clears any reserved peer.</summary>
    public async Task ClearAsync()
    {
        ReadyPeer? entry;
        CancellationTokenSource? reaper;
        lock (_gate)
        {
            entry = _reserved;
            _reserved = null;
            _reservedSig = null;
            reaper = _reaperCts;
            _reaperCts = null;
        }
        reaper?.Cancel();
        reaper?.Dispose();
        if (entry is not null)
        {
            await entry.Peer.DisconnectAsync().ConfigureAwait(false);
        }
    }

    /// <inheritdoc />
    public async ValueTask DisposeAsync() => await ClearAsync().ConfigureAwait(false);

    private async Task ExpireIfCurrentAsync(CancellationTokenSource reaper)
    {
        ReadyPeer? toClose = null;
        lock (_gate)
        {
            if (_reaperCts != reaper) return;
            toClose = _reserved;
            _reserved = null;
            _reservedSig = null;
            _reaperCts = null;
        }
        reaper.Dispose();
        if (toClose is not null)
        {
            await toClose.Peer.DisconnectAsync().ConfigureAwait(false);
        }
    }
}

/// <summary>
/// Pure-C# duplex realtime session coordinator mirroring macOS <c>SkydiveRealtimeCoordinator</c>.
/// Coordinates <see cref="IWebRTCPeer"/>, <see cref="LiveTurnRouter"/>, <see cref="LiveToolReceipts"/>,
/// and <see cref="WebRtcReservationPool"/> with zero OS-specific dependencies.
/// </summary>
public sealed class SkydiveRealtimeCoordinator : IAsyncDisposable
{
    private readonly IPlatformPolicy _policy;
    private readonly IInputInjector? _inputInjector;
    private readonly INanoClock _clock;
    private readonly Dictionary<Guid, LiveRequest> _awaitingReceipt = [];
    private readonly object _gate = new();
    private readonly Channel<(IWebRTCPeer Peer, string Json)> _outboundChannel =
        Channel.CreateBounded<(IWebRTCPeer Peer, string Json)>(new BoundedChannelOptions(64)
        {
            SingleReader = true,
            SingleWriter = false,
            FullMode = BoundedChannelFullMode.DropOldest,
        });
    private readonly Task _outboundPumpTask;

    private IWebRTCPeer? _activePeer;
    private WebRtcRoute _route = WebRtcRoute.SharingOff;
    private bool _guideMode;
    private LiveDirectPolicy _directPolicy = LiveDirectPolicy.RouterOnly;
    private bool _capturePaused;
    private Guid? _pendingFollowUp;
    private CancellationTokenSource? _actionCts;

    /// <summary>Pre-connection warm peer pool.</summary>
    public WebRtcReservationPool Reservations { get; }

    /// <summary>Micro-pause safe turn router.</summary>
    public LiveTurnRouter TurnRouter { get; }

    /// <summary>Session-scoped tool acknowledgement tracker.</summary>
    public LiveToolReceipts ToolReceipts { get; } = new();

    /// <summary>Active steering revision incremented on typed steering.</summary>
    public int SteeringRevision { get; private set; }

    /// <summary>True when a peer transport is currently connected.</summary>
    public bool IsConnected { get { lock (_gate) return _activePeer?.IsConnected == true; } }

    /// <summary>Negotiated route for the current session.</summary>
    public WebRtcRoute CurrentRoute { get { lock (_gate) return _route; } }

    /// <summary>Raised with redacted transcript text.</summary>
    public System.Action<string>? OnHeard { get; set; }
    /// <summary>Raised when a new speech utterance starts.</summary>
    public System.Action? OnLiveSpeech { get; set; }
    /// <summary>Raised when speech ends.</summary>
    public System.Action? OnLiveSpeechEnd { get; set; }
    /// <summary>Raised when early preparation may start.</summary>
    public System.Action? OnLivePrepare { get; set; }
    /// <summary>Raised on streaming speech partial updates.</summary>
    public System.Action<int, string>? OnLiveEarlyPartial { get; set; }
    /// <summary>Raised when a safe reversible leading clause is detected.</summary>
    public System.Action<int, string, TimelineAnchor>? OnLiveEarlyClause { get; set; }
    /// <summary>Raised on confirmed semantic mouse-release speech (phrase, partial, hasTrailingSpeech).</summary>
    public System.Action<string, bool, bool>? OnLiveMouseRelease { get; set; }
    /// <summary>Raised when a turn settles.</summary>
    public System.Action? OnLiveSettled { get; set; }
    /// <summary>Raised on local barge-in stop phrase.</summary>
    public System.Action? OnLiveStop { get; set; }
    /// <summary>Raised when a policy-filtered <see cref="LiveRequest"/> is ready for execution.</summary>
    public System.Action<LiveRequest>? OnLiveRequest { get; set; }
    /// <summary>Raised with assistant subtitle text (redacted).</summary>
    public System.Action<string>? OnModelSubtitle { get; set; }
    /// <summary>Raised with short status banner text.</summary>
    public System.Action<string>? OnBanner { get; set; }
    /// <summary>Raised to cancel any pending review approval card.</summary>
    public System.Action? OnCancelApproval { get; set; }
    /// <summary>Telemetry callback.</summary>
    public System.Action<string, TimelineAnchor, string>? OnMetric { get; set; }

    /// <summary>True when cursor animations should be skipped because a mouse button is currently held.</summary>
    public bool ShouldSuppressCursorAnimation => _inputInjector?.HasHeldMouseButton == true;

    /// <summary>Initializes the coordinator.</summary>
    public SkydiveRealtimeCoordinator(
        IPlatformPolicy policy,
        IInputInjector? inputInjector = null,
        INanoClock? clock = null)
    {
        _policy = policy ?? throw new ArgumentNullException(nameof(policy));
        _inputInjector = inputInjector;
        _clock = clock ?? SystemNanoClock.Shared;
        Reservations = new WebRtcReservationPool(clock: _clock);
        TurnRouter = new LiveTurnRouter(_clock, _policy.Platform);
        _outboundPumpTask = Task.Run(RunOutboundPumpAsync);
        WireLiveRouter();
    }

    /// <summary>Resolves the effective direct-action policy for the given preferences and guide mode.</summary>
    public static LiveDirectPolicy ResolveDirectPolicy(Preferences prefs, bool guideMode)
    {
        ArgumentNullException.ThrowIfNull(prefs);
        if (guideMode || prefs.Strict)
        {
            return LiveDirectPolicy.RouterOnly;
        }
        return prefs.EffectiveGroundingModel.Length > 0
            ? LiveDirectPolicy.KeyboardSafe
            : LiveDirectPolicy.Full;
    }

    /// <summary>True when a key chord is blocked in <see cref="LiveDirectPolicy.KeyboardSafe"/> mode.</summary>
    public static bool IsBlockedKeyboardSafeChord(IReadOnlyList<string>? keys, PlatformMode platform = PlatformMode.Windows) =>
        !LiveOperation.IsKeyAllowedInKeyboardSafe(keys, platform);

    /// <summary>True when a WebRTC handshake error warrants falling back to Realtime WebSocket.</summary>
    public static bool ShouldFallbackToRealtimeWs(Exception error, string endpoint, string? overrideUrl)
    {
        if (error is OperationCanceledException)
        {
            return false;
        }
        string lower = error.Message.ToLowerInvariant();
        if (lower.Contains("401", StringComparison.Ordinal)
            || lower.Contains("403", StringComparison.Ordinal)
            || lower.Contains("unauthorized", StringComparison.Ordinal)
            || lower.Contains("invalid_api_key", StringComparison.Ordinal)
            || lower.Contains("api key", StringComparison.Ordinal))
        {
            return false;
        }
        if (endpoint.Contains("aliyuncs.com", StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }
        return TextRedaction.Trimmed(overrideUrl).Length > 0;
    }

    /// <summary>Returns a WS override URL if it does not point exclusively at a WebRTC SDP endpoint.</summary>
    public static string? ResolveRealtimeWsOverride(string? raw)
    {
        string trimmed = TextRedaction.Trimmed(raw);
        if (trimmed.Length == 0) return null;
        string lower = trimmed.ToLowerInvariant();
        if (lower.Contains("/webrtc/realtime", StringComparison.Ordinal)
            || lower.Contains("/realtime/calls", StringComparison.Ordinal))
        {
            return null;
        }
        return trimmed;
    }

    /// <summary>Attaches a connected peer (or claims a warm reserved peer) and configures the session.</summary>
    public async Task AttachPeerAsync(
        IWebRTCPeer peer,
        WebRtcConnectOptions options,
        Preferences prefs,
        bool guideMode,
        IReadOnlyList<string> appNames,
        string memorySummary = "",
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(peer);
        ArgumentNullException.ThrowIfNull(options);
        ArgumentNullException.ThrowIfNull(prefs);

        if (!peer.ValidateEndpointNoQuerySecrets(options.SignalingEndpoint, out string? offending))
        {
            throw new DiveError($"实时端点包含敏感查询参数（{offending}），已拒绝连接。");
        }

        await StopImmediatelyAsync(preserveReservation: true).ConfigureAwait(false);
        LiveDirectPolicy policy = ResolveDirectPolicy(prefs, guideMode);
        WebRtcRoute route = options.AllowScreenShare ? WebRtcRoute.LiveTools : WebRtcRoute.AudioOnly;

        lock (_gate)
        {
            _activePeer = peer;
            _guideMode = guideMode;
            _directPolicy = policy;
            _route = route;
            _capturePaused = false;
        }

        peer.EventReceived += HandlePeerEvent;
        if (!peer.IsConnected)
        {
            await peer.ConnectAsync(options, ct).ConfigureAwait(false);
        }

        Dictionary<string, object?> cfg = WebRtcReservationPool.BuildSessionConfig(
            guideMode,
            prefs.Narrate,
            appNames,
            route,
            memorySummary,
            policy);
        var updatePacket = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["type"] = "session.update",
            ["session"] = cfg,
        };
        await peer.SendDataMessageAsync(JsonSerializer.Serialize(updatePacket), ct).ConfigureAwait(false);
    }

    /// <summary>Sends a typed steering command verbatim, interrupting any running action.</summary>
    public void SendTextSteering(string rawText)
    {
        string text = TextRedaction.Trimmed(rawText);
        if (text.Length == 0 || !IsConnected)
        {
            return;
        }
        SteeringRevision++;
        InterruptLocalAction(sendCancel: true);
        OnBanner?.Invoke("已切换方向");
        OnHeard?.Invoke(TextRedaction.Redact(text));

        var itemPayload = new Dictionary<string, object?>(StringComparer.Ordinal)
        {
            ["type"] = "conversation.item.create",
            ["item"] = new Dictionary<string, object?>(StringComparer.Ordinal)
            {
                ["type"] = "message",
                ["role"] = "user",
                ["content"] = new[] { new Dictionary<string, object?> { ["type"] = "input_text", ["text"] = text } },
            },
        };
        try
        {
            SendTransportEvent(JsonSerializer.Serialize(itemPayload));
            SendTransportEvent("""{"type":"response.create"}""");
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or DiveError)
        {
            OnModelSubtitle?.Invoke(TextRedaction.Redact(ex.Message));
        }
    }

    /// <summary>Interrupts active action, approval card, held inputs, and optional server response.</summary>
    public void InterruptLocalAction(bool sendCancel = true)
    {
        OnCancelApproval?.Invoke();
        CancellationTokenSource? cts;
        lock (_gate)
        {
            cts = _actionCts;
            _actionCts = null;
        }
        cts?.Cancel();
        cts?.Dispose();
        if (_inputInjector is not null)
        {
            _ = _inputInjector.ReleaseAllAsync();
        }
        if (sendCancel && IsConnected)
        {
            try { SendTransportEvent("""{"type":"response.cancel"}"""); }
            catch (Exception ex) when (ex is IOException or InvalidOperationException or DiveError) { }
        }
    }

    /// <summary>Pauses or resumes outbound frame pushes.</summary>
    public void SetCapturePaused(bool paused)
    {
        lock (_gate) { _capturePaused = paused; }
        if (!paused)
        {
            FlushJobSummariesIfIdle();
        }
    }

    /// <summary>Pushes a live frame to the active peer when connected and unpaused.</summary>
    public bool PushLiveFrame(PictureFrame frame)
    {
        ArgumentNullException.ThrowIfNull(frame);
        IWebRTCPeer? peer;
        lock (_gate)
        {
            if (_activePeer is not { IsConnected: true } p || !_route.IsLive() || _capturePaused)
            {
                return false;
            }
            peer = p;
        }
        _ = peer.PushVideoFrameAsync(frame);
        return true;
    }

    /// <summary>True when <paramref name="request"/> is the active, unconsumed live turn owner.</summary>
    public bool OwnsLiveTurn(LiveRequest request)
    {
        lock (_gate)
        {
            return TurnRouter.IsCurrent(request)
                && _awaitingReceipt.TryGetValue(request.Id, out LiveRequest? existing)
                && existing.SameCallAs(request);
        }
    }

    /// <summary>Requests one speech-free follow-up decision after a real action completes.</summary>
    public async Task<LiveRequest?> NextDecisionAsync(
        LiveRequest request,
        string outcome,
        int steps,
        Func<LiveRequest, bool> claim,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(request);
        ArgumentNullException.ThrowIfNull(claim);

        if (!IsConnected || CurrentRoute != WebRtcRoute.LiveTools || !OwnsLiveTurn(request))
        {
            return null;
        }
        Dictionary<string, object?>? packet = request.BuildFeedbackPacket(outcome, steps);
        if (packet is null)
        {
            return null;
        }

        lock (_gate) { _pendingFollowUp = request.Id; }
        try
        {
            LiveRequest? next = await TurnRouter.NextAfterAsync(request, () =>
            {
                lock (_gate) { _awaitingReceipt.Remove(request.Id); }
                bool sent = ToolReceipts.Send(packet, request, "observed", TurnRouter.Epoch == request.Epoch, null, SendTransportEvent);
                if (!sent) throw new OperationCanceledException();
                SendTransportEvent("""{"type":"response.create"}""");
            }, ct).ConfigureAwait(false);

            if (next is null || !TurnRouter.IsCurrent(next))
            {
                return null;
            }
            lock (_gate) { _awaitingReceipt[request.Id] = next; }
            if (ct.IsCancellationRequested || !claim(next))
            {
                Complete(next, RunState.Stopped, "原任务已结束，未继续操作。", steps);
                return null;
            }
            if (next.Decision.Kind == LiveDecisionKind.Delegate)
            {
                AcceptQueued(next);
            }
            return next;
        }
        finally
        {
            bool shouldFlush;
            lock (_gate)
            {
                shouldFlush = _pendingFollowUp == request.Id;
                if (shouldFlush) _pendingFollowUp = null;
            }
            if (shouldFlush) FlushJobSummariesIfIdle();
        }
    }

    /// <summary>Transfers ownership of a running request to the background planner.</summary>
    public LiveRequest TakeOver(LiveRequest owner, string goal)
    {
        bool canAccept;
        lock (_gate)
        {
            canAccept = _awaitingReceipt.TryGetValue(owner.Id, out LiveRequest? pending)
                && pending.SameCallAs(owner)
                && TurnRouter.IsCurrent(owner)
                && owner.CallId is not null;
        }

        LiveRequest next = owner.Delegated(goal, keepCall: canAccept);
        if (canAccept)
        {
            lock (_gate) { _awaitingReceipt[owner.Id] = next; }
            AcceptQueued(next);
        }
        else
        {
            lock (_gate)
            {
                if (_awaitingReceipt.TryGetValue(owner.Id, out LiveRequest? pending) && pending.SameCallAs(owner))
                {
                    _awaitingReceipt.Remove(owner.Id);
                }
            }
            ToolReceipts.RegisterTakeover(next);
        }
        return next;
    }

    /// <summary>Emits an early <c>accepted</c> acknowledgement after a background task is enqueued.</summary>
    public void AcceptQueued(LiveRequest request)
    {
        LiveRequest? latest;
        lock (_gate)
        {
            if (_activePeer?.IsConnected != true || !_route.IsLive()
                || !_awaitingReceipt.TryGetValue(request.Id, out latest)
                || !latest.SameCallAs(request)
                || !latest.CanAcceptJob)
            {
                return;
            }
            _awaitingReceipt.Remove(request.Id);
        }
        try
        {
            ToolReceipts.Accept(latest, TurnRouter.IsCurrent(latest), SendTransportEvent);
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or DiveError)
        {
        }
    }

    /// <summary>Reports completion (or stages a background summary when already accepted).</summary>
    public void Complete(
        LiveRequest request,
        RunState state,
        string outcome,
        int steps,
        int? effects = null,
        int? inAppEffects = null)
    {
        if (!IsConnected || !CurrentRoute.IsLive())
        {
            return;
        }

        LiveRequest? latest;
        lock (_gate)
        {
            if (!_awaitingReceipt.TryGetValue(request.Id, out latest))
            {
                ToolReceipts.StageResult(request, state, outcome, steps, effects, inAppEffects);
                FlushJobSummariesIfIdle();
                return;
            }
            if (!latest.SameCallAs(request))
            {
                return;
            }
            _awaitingReceipt.Remove(request.Id);
        }

        Dictionary<string, object?>? packet = latest.BuildReceiptPacket(state, outcome, steps, background: false, effects, inAppEffects);
        if (packet is not null)
        {
            try
            {
                ToolReceipts.Send(packet, latest, state.ToString().ToLowerInvariant(), TurnRouter.IsCurrent(latest), null, SendTransportEvent);
            }
            catch (Exception ex) when (ex is IOException or InvalidOperationException or DiveError)
            {
            }
        }
        FlushJobSummariesIfIdle();
    }

    /// <summary>Stops the active peer synchronously from coordinator state and disconnects asynchronously.</summary>
    public async Task StopImmediatelyAsync(bool preserveReservation = true)
    {
        InterruptLocalAction(sendCancel: false);
        TurnRouter.Reset();
        ToolReceipts.Reset();

        IWebRTCPeer? closing;
        lock (_gate)
        {
            closing = _activePeer;
            _activePeer = null;
            _awaitingReceipt.Clear();
            _pendingFollowUp = null;
            _route = WebRtcRoute.SharingOff;
        }

        if (closing is not null)
        {
            closing.EventReceived -= HandlePeerEvent;
            await closing.DisconnectAsync().ConfigureAwait(false);
        }
        if (!preserveReservation)
        {
            await Reservations.ClearAsync().ConfigureAwait(false);
        }
    }

    /// <inheritdoc />
    public async ValueTask DisposeAsync()
    {
        await StopImmediatelyAsync(preserveReservation: false).ConfigureAwait(false);
        TurnRouter.Dispose();
        _outboundChannel.Writer.TryComplete();
        try
        {
            await _outboundPumpTask.ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
        }
    }

    private void WireLiveRouter()
    {
        TurnRouter.Reset();
        TurnRouter.OnHeard = text => OnHeard?.Invoke(text);
        TurnRouter.OnSpeech = () =>
        {
            lock (_gate)
            {
                int currentEpoch = TurnRouter.Epoch;
                foreach (Guid key in _awaitingReceipt.Where(kv => kv.Value.Epoch != currentEpoch).Select(static kv => kv.Key).ToList())
                {
                    _awaitingReceipt.Remove(key);
                }
            }
            OnLiveSpeech?.Invoke();
        };
        TurnRouter.OnRejectedFollowUp = req =>
        {
            if (!TurnRouter.IsCurrent(req)) return;
            lock (_gate) { _awaitingReceipt[req.Id] = req; }
            Complete(req, RunState.Question, "回看结果不明确，未执行该操作。", 0);
        };
        TurnRouter.OnSpeechEnd = () => OnLiveSpeechEnd?.Invoke();
        TurnRouter.OnPrepare = () => OnLivePrepare?.Invoke();
        TurnRouter.OnSpeechPartial = (epoch, partial) => OnLiveEarlyPartial?.Invoke(epoch, partial);
        TurnRouter.OnEarlyClause = (epoch, clause, anchor) => OnLiveEarlyClause?.Invoke(epoch, clause, anchor);
        TurnRouter.OnLiveMouseRelease = (phrase, partial, hasTrailingSpeech) => OnLiveMouseRelease?.Invoke(phrase, partial, hasTrailingSpeech);
        TurnRouter.OnSettled = () =>
        {
            FlushJobSummariesIfIdle();
            OnLiveSettled?.Invoke();
        };
        TurnRouter.OnStop = () => OnLiveStop?.Invoke();
        TurnRouter.OnCancelResponse = () =>
        {
            if (IsConnected)
            {
                try { SendTransportEvent("""{"type":"response.cancel"}"""); }
                catch (Exception ex) when (ex is IOException or InvalidOperationException or DiveError) { }
            }
        };
        TurnRouter.OnMissingSpeech = msg =>
        {
            OnModelSubtitle?.Invoke(msg);
            FlushJobSummariesIfIdle();
        };
        TurnRouter.OnMetric = (stage, anchor, msg) => OnMetric?.Invoke(stage, anchor, msg);
        TurnRouter.OnRequest = req =>
        {
            bool guide;
            LiveDirectPolicy policy;
            lock (_gate)
            {
                if (_activePeer?.IsConnected != true || !_route.IsLive()) return;
                guide = _guideMode;
                policy = _directPolicy;
            }

            string fallbackGoal = TextRedaction.Trimmed(req.Utterance).Length > 0 ? req.Utterance : req.Decision.Text;
            LiveRequest effective;
            if (req.Decision.Kind == LiveDecisionKind.Ignore)
            {
                effective = req;
            }
            else if (req.Decision.Operation?.Kind == ActionKind.Follow)
            {
                effective = req.Delegated(fallbackGoal, keepCall: true);
            }
            else if ((guide || policy == LiveDirectPolicy.RouterOnly) && req.Decision.IsDirect)
            {
                effective = req.Delegated(fallbackGoal, keepCall: true);
            }
            else if (policy == LiveDirectPolicy.KeyboardSafe)
            {
                effective = req.Decision.Kind switch
                {
                    LiveDecisionKind.Click => req.Delegated(fallbackGoal, keepCall: true),
                    LiveDecisionKind.Perform when req.Decision.Operation is CoreAction op
                        && op.Kind is ActionKind.Key or ActionKind.Text or ActionKind.Close or ActionKind.Activate
                        && (op.Kind != ActionKind.Key || !IsBlockedKeyboardSafeChord(op.Keys, _policy.Platform))
                        => req,
                    LiveDecisionKind.Perform => req.Delegated(fallbackGoal, keepCall: true),
                    _ => req,
                };
            }
            else
            {
                effective = req;
            }

            lock (_gate) { _awaitingReceipt[effective.Id] = effective; }
            OnLiveRequest?.Invoke(effective);
        };
    }

    private void HandlePeerEvent(WebRtcPeerEvent evt)
    {
        switch (evt)
        {
            case WebRtcPeerEvent.DataMessage data:
                try
                {
                    using var doc = JsonDocument.Parse(data.JsonPayload, new JsonDocumentOptions { MaxDepth = 24 });
                    ToolReceipts.Receive(doc.RootElement, TurnRouter.Epoch);
                    TurnRouter.Ingest(doc.RootElement);
                }
                catch (JsonException)
                {
                }
                break;

            case WebRtcPeerEvent.TranscriptDelta td:
                OnHeard?.Invoke(TextRedaction.Redact(td.Text));
                break;

            case WebRtcPeerEvent.Error err:
                OnModelSubtitle?.Invoke(TextRedaction.Redact(err.Message));
                break;

            case WebRtcPeerEvent.Disconnected d:
                OnBanner?.Invoke($"实时连接已断开：{TextRedaction.Compact(TextRedaction.Redact(d.Reason), 60)}");
                break;
        }
    }

    private void SendTransportEvent(string json)
    {
        IWebRTCPeer? peer;
        lock (_gate)
        {
            peer = _activePeer;
        }
        if (peer is null || !peer.IsConnected)
        {
            throw new DiveError("实时通道未连接。");
        }
        // Enqueue onto bounded single-reader pump without blocking the turn-router lock.
        if (!_outboundChannel.Writer.TryWrite((peer, json)))
        {
            throw new DiveError("实时发送队列已关闭。");
        }
    }

    private async Task RunOutboundPumpAsync()
    {
        try
        {
            await foreach (var (peer, json) in _outboundChannel.Reader.ReadAllAsync().ConfigureAwait(false))
            {
                bool active;
                lock (_gate)
                {
                    active = ReferenceEquals(_activePeer, peer) && peer.IsConnected;
                }
                if (!active)
                {
                    continue;
                }
                try
                {
                    await peer.SendDataMessageAsync(json).ConfigureAwait(false);
                }
                catch (Exception ex) when (ex is IOException or InvalidOperationException or DiveError or OperationCanceledException)
                {
                    OnModelSubtitle?.Invoke(TextRedaction.Redact(ex.Message));
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
    }

    private void FlushJobSummariesIfIdle()
    {
        bool idle;
        int epoch;
        lock (_gate)
        {
            if (_activePeer?.IsConnected != true || !_route.IsLive() || _capturePaused)
            {
                return;
            }
            epoch = TurnRouter.Epoch;
            idle = !TurnRouter.IsWaiting
                && _pendingFollowUp is null
                && !_awaitingReceipt.Values.Any(r => r.Epoch == epoch);
        }
        ToolReceipts.FlushJobSummaries(idle, epoch, SendTransportEvent);
    }
}
