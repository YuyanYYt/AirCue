using AirCue.Core.Domain;

namespace AirCue.Core.Interfaces;

/// <summary>Connection parameters for <see cref="IWebRTCPeer"/>.</summary>
public sealed record WebRtcConnectOptions(
    Uri SignalingEndpoint,
    string Model,
    string ApiKey,
    bool AllowScreenShare = false,
    int TargetSampleRateHz = 16000);

/// <summary>Events emitted by a realtime WebRTC or Duplex Omni WS peer.</summary>
public abstract record WebRtcPeerEvent
{
    /// <summary>Transport connected and ready.</summary>
    public sealed record Connected() : WebRtcPeerEvent;
    /// <summary>Transport disconnected.</summary>
    public sealed record Disconnected(string Reason) : WebRtcPeerEvent;
    /// <summary>Inbound PCM16 audio chunk from remote peer.</summary>
    public sealed record AudioReceived(byte[] Pcm16Bytes, int SampleRateHz, long UptimeNs) : WebRtcPeerEvent;
    /// <summary>Incremental or final speech transcript delta.</summary>
    public sealed record TranscriptDelta(string Text, bool IsFinal) : WebRtcPeerEvent;
    /// <summary>Control/tool JSON message from the data channel.</summary>
    public sealed record DataMessage(string JsonPayload) : WebRtcPeerEvent;
    /// <summary>Non-fatal or fatal transport error (redacted).</summary>
    public sealed record Error(string Message) : WebRtcPeerEvent;
}

/// <summary>
/// OS abstraction #8: realtime peer streaming video frames, even-byte PCM16 audio, and JSON data messages.
/// Phase 1 uses <c>DuplexOmniWSPeer</c> + <c>NullWebRTCPeer</c>; Phase 2 links <c>cptdive_webrtc.dll</c>.
/// </summary>
public interface IWebRTCPeer : IAsyncDisposable
{
    /// <summary>True when this peer backend is available on the current build/runtime.</summary>
    bool IsAvailable { get; }

    /// <summary>True when a realtime session is currently connected.</summary>
    bool IsConnected { get; }

    /// <summary>Human-readable transport identifier (e.g. <c>duplex-ws</c>, <c>null</c>, <c>native-webrtc</c>).</summary>
    string TransportName { get; }

    /// <summary>Raised on realtime session events.</summary>
    event Action<WebRtcPeerEvent>? EventReceived;

    /// <summary>
    /// Validates that <paramref name="endpoint"/> does not carry URL-decoded credential query parameters
    /// (<c>api_key</c>, <c>token</c>, <c>access_token</c>, <c>key</c>, <c>secret</c>, <c>authorization</c>, etc.).
    /// </summary>
    bool ValidateEndpointNoQuerySecrets(Uri endpoint, out string? offendingParameter);

    /// <summary>Establishes the realtime session.</summary>
    Task ConnectAsync(WebRtcConnectOptions options, CancellationToken ct = default);

    /// <summary>Pushes a captured video frame to the peer (only when consent is enabled).</summary>
    Task PushVideoFrameAsync(PictureFrame frame, CancellationToken ct = default);

    /// <summary>Pushes even-byte PCM16 audio to the peer.</summary>
    Task PushPcm16AudioAsync(ReadOnlyMemory<byte> pcm16Bytes, int sampleRateHz, CancellationToken ct = default);

    /// <summary>Sends a JSON payload over the peer data/control channel.</summary>
    Task SendDataMessageAsync(string jsonPayload, CancellationToken ct = default);

    /// <summary>Closes the active session and releases resources.</summary>
    Task DisconnectAsync(CancellationToken ct = default);
}
