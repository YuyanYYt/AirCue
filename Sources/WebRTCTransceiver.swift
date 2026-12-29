import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import LiveKitWebRTC

/// HTTP SDP Offer/Answer exchange client for DashScope Realtime WebRTC
/// (`POST https://{host}/api/v1/webrtc/realtime?model=qwen3.8-omni-flash-realtime`).
struct CallSdpExchangeClient: Sendable {
    static func exchange(offerSDP: String, url: URL, apiKey: String) async throws -> String {
        guard (!apiKey.isEmpty || Endpoint.isLocal(url.absoluteString)), !apiKey.contains(where: \.isWhitespace) else {
            throw DiveError("WebRTC 鉴权密钥无效。")
        }
        let conf = URLSessionConfiguration.ephemeral
        conf.timeoutIntervalForRequest = 14
        conf.timeoutIntervalForResource = 20
        conf.urlCache = nil
        conf.httpCookieStorage = nil
        conf.urlCredentialStorage = nil
        let session = URLSession(configuration: conf, delegate: StopRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        req.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
        req.setValue("application/sdp", forHTTPHeaderField: "Accept")
        req.httpBody = Data(offerSDP.utf8)

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw DiveError("Transceiver WebRTC 握手无响应。")
        }
        let body = String(decoding: data.prefix(65_536), as: UTF8.self)
        guard (200..<300).contains(http.statusCode) else {
            throw DiveError("Transceiver 拒绝了 WebRTC Offer (HTTP \(http.statusCode))：\(String(body.redacted.compact.prefix(180)))")
        }
        guard body.trimmed.hasPrefix("v=0") else {
            throw DiveError("Invalid WebRTC answer.")
        }
        return body
    }
}

/// Shared LiveKitWebRTC PeerConnectionFactory singleton with hardware VideoToolbox H.264 encoder/decoder.
enum WebRTCFactory {
    static let shared: LKRTCPeerConnectionFactory = {
        LKRTCInitializeSSL()
        let encoderFactory = LKRTCDefaultVideoEncoderFactory()
        let decoderFactory = LKRTCDefaultVideoDecoderFactory()
        return LKRTCPeerConnectionFactory(encoderFactory: encoderFactory, decoderFactory: decoderFactory)
    }()
}

/// Zero-copy NV12 ScreenCaptureKit -> LiveKitWebRTC H.264 video capturer.
/// Implements Skydive `LocalDisplayCapture`, `WarmupPicture`, and `FrameSubmissionFence`.
final class ScreenVideoCapturer: LKRTCVideoCapturer, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let captureQueue = DispatchQueue(label: "com.aircue.webrtc.screen", qos: .userInteractive)
    private let lock = NSLock()
    private weak var videoSource: LKRTCVideoSource?
    private var stream: SCStream?
    private var _displayBounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private var _displayID: CGDirectDisplayID = CGMainDisplayID()
    private var _paused = false
    private var _transmitting = false
    private var _onVideoTransmissionChanged: (@MainActor (Bool) -> Void)?
    private var latestPtsNs: Int64 = 0
    private var fenceWaiters: [(afterNs: Int64, id: UUID, cont: CheckedContinuation<Bool, Never>)] = []

    var displayBounds: CGRect { lock.withLock { _displayBounds } }
    var displayID: CGDirectDisplayID { lock.withLock { _displayID } }
    var onVideoTransmissionChanged: (@MainActor (Bool) -> Void)? {
        get { lock.withLock { _onVideoTransmissionChanged } }
        set { lock.withLock { _onVideoTransmissionChanged = newValue } }
    }

    private func notifyTransmission(_ active: Bool) {
        let handler: (@MainActor (Bool) -> Void)? = lock.withLock {
            guard _transmitting != active else { return nil }
            _transmitting = active
            return _onVideoTransmissionChanged
        }
        if let handler {
            Task { @MainActor in
                handler(active)
            }
        }
    }

    func notifyStopped() {
        notifyTransmission(false)
    }

    init(videoSource: LKRTCVideoSource) {
        self.videoSource = videoSource
        super.init(delegate: videoSource)
    }

    static func hostNowNs() -> Int64 {
        let t = CMTimeConvertScale(CMClockGetTime(CMClockGetHostTimeClock()), timescale: 1_000_000_000, method: .default)
        return max(0, t.value)
    }

    private static func activeMouseDisplayID() -> CGDirectDisplayID? {
        guard let mouse = CGEvent(source: nil)?.location else { return nil }
        var displayCount: UInt32 = 0
        var displayID: CGDirectDisplayID = 0
        let err = CGGetDisplaysWithPoint(mouse, 1, &displayID, &displayCount)
        return (err == .success && displayCount > 0) ? displayID : nil
    }

    func start(displayID targetID: CGDirectDisplayID? = nil,
               fps: Int = 6,
               maxLongEdge: Int = 1280,
               excludedWindowIDs: Set<CGWindowID> = []) async throws {
        await stop()
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        for delayMs in [120, 240, 400] where content.displays.isEmpty {
            try await Task.sleep(for: .milliseconds(delayMs))
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        }
        let activeDisplayID: CGDirectDisplayID? = targetID ?? Self.activeMouseDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == activeDisplayID }) ?? content.displays.first else {
            throw DiveError("未找到可采集的显示器。")
        }
        let ownPID = getpid()
        let excluded = content.windows.filter {
            $0.owningApplication?.processID == ownPID || excludedWindowIDs.contains($0.windowID)
        }
        let ownApps = await WindowFrames.ownApplications(in: content)
        let filter: SCContentFilter = !ownApps.isEmpty
            ? SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
            : SCContentFilter(display: display, excludingWindows: excluded)

        let scale = min(1.0, Double(maxLongEdge) / Double(max(display.width, display.height)))
        let outW = max(2, Int((Double(display.width) * scale / 2.0).rounded()) * 2)
        let outH = max(2, Int((Double(display.height) * scale / 2.0).rounded()) * 2)

        videoSource?.adaptOutputFormat(toWidth: Int32(outW), height: Int32(outH), fps: Int32(fps))

        let cfg = SCStreamConfiguration()
        cfg.width = outW
        cfg.height = outH
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, min(fps, 15))))
        cfg.queueDepth = 3
        cfg.showsCursor = false
        cfg.capturesAudio = false
        cfg.colorSpaceName = CGColorSpace.sRGB

        let newStream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await newStream.startCapture()

        lock.withLock {
            self.stream = newStream
            self._displayID = display.displayID
            self._displayBounds = display.frame
            self._paused = false
        }
        notifyTransmission(true)
    }

    func setPaused(_ value: Bool) {
        let hasActiveStream = lock.withLock { () -> Bool in
            _paused = value
            return stream != nil
        }
        if value {
            notifyTransmission(false)
        } else if hasActiveStream {
            notifyTransmission(true)
        }
    }

    /// Push a single black NV12 frame to warm up VideoToolbox H.264 encoder immediately.
    func pushWarmupFrame(width: Int = 1280, height: Int = 720) {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                  kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  attrs as CFDictionary, &pb) == kCVReturnSuccess, let pb else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        if let yPlane = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            memset(yPlane, 16, CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * CVPixelBufferGetHeightOfPlane(pb, 0))
        }
        if let uvPlane = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            memset(uvPlane, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * CVPixelBufferGetHeightOfPlane(pb, 1))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        let rtcBuf = LKRTCCVPixelBuffer(pixelBuffer: pb)
        let frame = LKRTCVideoFrame(buffer: rtcBuf, rotation: ._0, timeStampNs: Self.hostNowNs())
        delegate?.capturer(self, didCapture: frame)
    }

    /// True only if this frame was submitted locally. The media transport
    /// does not acknowledge model perception of an individual video frame.
    @discardableResult func pushCGImage(_ image: CGImage) -> Bool {
        guard let delegate, !lock.withLock({ _paused }),
              let pb = Self.makeNV12PixelBuffer(from: image) else { return false }
        let ts = Self.hostNowNs()
        lock.withLock { latestPtsNs = max(latestPtsNs, ts) }
        notifyTransmission(true)
        let rtcBuf = LKRTCCVPixelBuffer(pixelBuffer: pb)
        let frame = LKRTCVideoFrame(buffer: rtcBuf, rotation: ._0, timeStampNs: ts)
        delegate.capturer(self, didCapture: frame)
        return true
    }

    static func makeNV12PixelBuffer(from image: CGImage) -> CVPixelBuffer? {
        let w = max(2, (image.width / 2) * 2)
        let h = max(2, (image.height / 2) * 2)
        // Render CGImage to tightly packed BGRA first
        let bgraBytesPerRow = w * 4
        var bgra = [UInt8](repeating: 0, count: bgraBytesPerRow * h)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &bgra, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: bgraBytesPerRow, space: cs,
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                  kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  attrs as CFDictionary, &pb) == kCVReturnSuccess, let pb else {
            return nil
        }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)

        // BT.601 video-range RGB -> NV12 (fast integer arithmetic)
        for row in 0..<h {
            let srcRow = row * bgraBytesPerRow
            let yRow = row * yStride
            let uvRow = (row >> 1) * uvStride
            for col in 0..<w {
                let p = srcRow + col * 4
                let b = Int(bgra[p])
                let g = Int(bgra[p + 1])
                let r = Int(bgra[p + 2])
                let y = ((66 * r + 129 * g + 25 * b + 128) >> 8) + 16
                yBase[yRow + col] = UInt8(max(16, min(235, y)))
                if (row & 1) == 0 && (col & 1) == 0 {
                    let u = ((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128
                    let v = ((112 * r - 94 * g - 18 * b + 128) >> 8) + 128
                    uvBase[uvRow + col] = UInt8(max(16, min(240, u)))
                    uvBase[uvRow + col + 1] = UInt8(max(16, min(240, v)))
                }
            }
        }
        return pb
    }

    /// Skydive `FrameSubmissionFence`: wait until at least 1 complete post-action frame enters the video track.
    func awaitFreshFrame(afterNs thresholdNs: Int64, timeoutMs: Int = 320) async -> Bool {
        let waiterID = UUID()
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            self?.resolveFence(id: waiterID, satisfied: false)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { cont in
            let immediate = lock.withLock { () -> Bool in
                if latestPtsNs > thresholdNs { return true }
                fenceWaiters.append((thresholdNs, waiterID, cont))
                return false
            }
            if immediate { cont.resume(returning: true) }
        }
    }

    private func resolveFence(id: UUID, satisfied: Bool) {
        let cont = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard let idx = fenceWaiters.firstIndex(where: { $0.id == id }) else { return nil }
            return fenceWaiters.remove(at: idx).cont
        }
        cont?.resume(returning: satisfied)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              (info.first?[.status] as? Int) == SCFrameStatus.complete.rawValue,
              let pb = sb.imageBuffer else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let tsNs: Int64 = pts.isNumeric
            ? max(0, CMTimeConvertScale(pts, timescale: 1_000_000_000, method: .default).value)
            : Self.hostNowNs()

        let (isPaused, readyWaiters) = lock.withLock { () -> (Bool, [CheckedContinuation<Bool, Never>]) in
            latestPtsNs = max(latestPtsNs, tsNs)
            var hit: [CheckedContinuation<Bool, Never>] = []
            fenceWaiters.removeAll { w in
                if tsNs > w.afterNs { hit.append(w.cont); return true }
                return false
            }
            return (_paused, hit)
        }
        for c in readyWaiters { c.resume(returning: true) }
        guard !isPaused else { return }
        notifyTransmission(true)

        let rtcBuffer = LKRTCCVPixelBuffer(pixelBuffer: pb)
        let videoFrame = LKRTCVideoFrame(buffer: rtcBuffer, rotation: ._0, timeStampNs: tsNs)
        delegate?.capturer(self, didCapture: videoFrame)
    }

    func stop() async {
        let (oldStream, waiters) = lock.withLock { () -> (SCStream?, [CheckedContinuation<Bool, Never>]) in
            let s = stream
            stream = nil
            let w = fenceWaiters.map(\.cont)
            fenceWaiters.removeAll()
            return (s, w)
        }
        notifyTransmission(false)
        for w in waiters { w.resume(returning: false) }
        if let oldStream {
            try? oldStream.removeStreamOutput(self, type: .screen)
            try? await oldStream.stopCapture()
        }
    }
}

struct WebRTCStatsSnapshot: Sendable {
    let videoFramesEncoded: Int
    let keyFramesEncoded: Int
    let videoBytesSent: Int
    let audioBytesSent: Int
    let micAudioLevel: Double
}

/// 1:1 Skydive `TransceiverPeer` over LiveKitWebRTC.
/// Owns one `LKRTCPeerConnection` with Opus audio track (native AEC/NS/AGC + remote model voice),
/// VideoToolbox H.264 screen video track, and `"oai-events"` DataChannel.
final class SkydiveWebRTCPeer: NSObject, LKRTCPeerConnectionDelegate, LKRTCDataChannelDelegate, @unchecked Sendable {
    let model: String
    let endpoint: String
    let signalingURL: URL
    let capturer: ScreenVideoCapturer

    private let peerConnection: LKRTCPeerConnection
    private let localAudioTrack: LKRTCAudioTrack
    private let localVideoTrack: LKRTCVideoTrack
    private var remoteAudioTrack: LKRTCAudioTrack?
    private let dataChannel: LKRTCDataChannel
    private var serverDataChannel: LKRTCDataChannel?

    private let lock = NSLock()
    private var iceGatheringDone = false
    private var iceGatheringWaiters = [CheckedContinuation<Void, Never>]()
    private var dcOpen = false
    private var dcOpenWaiters = [CheckedContinuation<Bool, Never>]()
    private var sessionCreated = false
    private var inputVision: Bool?
    private var registeredFunctions: Set<String>?
    var declaredInputVision: Bool? { lock.withLock { inputVision } }
    var acknowledgedTools: Set<String>? { lock.withLock { registeredFunctions } }
    private var sessionCreatedWaiters = [CheckedContinuation<Bool, Never>]()
    private var sessionUpdateWaiter: CheckedContinuation<Void, Error>?
    private var closed = false
    private var _lastInboundEventAt: Date?
    private(set) var sessionID: String = ""
    private(set) var lastOfferSDP: String = ""
    private(set) var lastAnswerSDP: String = ""

    let events: AsyncStream<[String: Any]>
    private let eventsCont: AsyncStream<[String: Any]>.Continuation
    var onConnectionState: ((LKRTCPeerConnectionState) -> Void)?
    var onVideoTransmissionChanged: (@MainActor (Bool) -> Void)? {
        get { capturer.onVideoTransmissionChanged }
        set { capturer.onVideoTransmissionChanged = newValue }
    }

    var lastInboundEventAt: Date? {
        lock.withLock { _lastInboundEventAt }
    }

    func isInboundStalled(maxIdleSeconds: TimeInterval = 45, now: Date = Date()) -> Bool {
        lock.withLock {
            guard !closed, let last = _lastInboundEventAt else { return false }
            return now.timeIntervalSince(last) >= maxIdleSeconds
        }
    }

    func recordInboundEventForTesting(at date: Date = Date()) {
        lock.withLock { _lastInboundEventAt = date }
    }

    var isHealthy: Bool {
        lock.withLock {
            !closed && dcOpen && dataChannel.readyState == .open &&
            (peerConnection.connectionState == .connected || peerConnection.connectionState == .connecting)
        }
    }

    init(endpoint: String, model: String, realtimeURLOverride: String? = nil,
         videoDirection: LKRTCRtpTransceiverDirection = .sendOnly,
         maxBitrateBps: Int = 3_500_000, maxFps: Int = 10) throws {
        self.endpoint = endpoint
        self.model = model.trimmed
        self.signalingURL = try Endpoint.webrtcURL(baseURL: endpoint, model: self.model, override: realtimeURLOverride)

        let pipe = AsyncStream<[String: Any]>.makeStream(bufferingPolicy: .unbounded)
        self.events = pipe.stream
        self.eventsCont = pipe.continuation

        let factory = WebRTCFactory.shared
        let config = LKRTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.continualGatheringPolicy = .gatherOnce
        // DashScope WebRTC handles NAT traversal server-side; omitting external Google STUN avoids 2.8s timeouts in CN.
        config.iceServers = []

        let pcConstraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: config, constraints: pcConstraints, delegate: nil) else {
            throw DiveError("无法初始化 LiveKitWebRTC PeerConnection。")
        }
        self.peerConnection = pc

        // 1. Audio track (m=audio, Opus, .sendRecv, native AEC + NS + AGC + speaker echo isolation)
        let audioConstraints = LKRTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: [
                "googEchoCancellation": "true",
                "googAutoGainControl": "true",
                "googNoiseSuppression": "true",
                "googHighpassFilter": "true"
            ]
        )
        let audioSource = factory.audioSource(with: audioConstraints)
        let audioTrack = factory.audioTrack(with: audioSource, trackId: "aircue-mic0")
        audioTrack.isEnabled = false
        self.localAudioTrack = audioTrack

        let audioInit = LKRTCRtpTransceiverInit()
        audioInit.direction = .sendRecv
        audioInit.streamIds = ["aircue-stream0"]
        _ = pc.addTransceiver(with: audioTrack, init: audioInit)

        // 2. Video track (m=video, H.264 hardware VideoToolbox preferred)
        let videoSource = factory.videoSource(forScreenCast: true)
        let cap = ScreenVideoCapturer(videoSource: videoSource)
        let videoTrack = factory.videoTrack(with: videoSource, trackId: "aircue-screen0")
        self.capturer = cap
        self.localVideoTrack = videoTrack

        let videoInit = LKRTCRtpTransceiverInit()
        videoInit.direction = videoDirection
        videoInit.streamIds = ["aircue-stream0"]
        if let videoTransceiver = pc.addTransceiver(with: videoTrack, init: videoInit) {
            let caps = factory.rtpSenderCapabilities(forKind: kLKRTCMediaStreamTrackKindVideo)
            let h264First = caps.codecs.sorted { a, b in
                let aH264 = a.name.uppercased() == "H264"
                let bH264 = b.name.uppercased() == "H264"
                if aH264 != bH264 { return aH264 }
                let aCB = a.parameters["profile-level-id"]?.lowercased().hasPrefix("42e0") == true
                let bCB = b.parameters["profile-level-id"]?.lowercased().hasPrefix("42e0") == true
                return aCB && !bCB
            }
            if !h264First.isEmpty {
                try? videoTransceiver.setCodecPreferences(h264First, error: ())
            }
            let params = videoTransceiver.sender.parameters
            if let enc = params.encodings.first {
                enc.maxBitrateBps = NSNumber(value: maxBitrateBps)
                enc.maxFramerate = NSNumber(value: maxFps)
                enc.scaleResolutionDownBy = NSNumber(value: 1.0)
            }
            params.degradationPreference = NSNumber(value: LKRTCDegradationPreference.maintainResolution.rawValue)
            videoTransceiver.sender.parameters = params
        }

        // 3. DataChannel ("oai-events") for Realtime JSON control & tool events
        let dcConfig = LKRTCDataChannelConfiguration()
        dcConfig.isOrdered = true
        guard let dc = pc.dataChannel(forLabel: "oai-events", configuration: dcConfig) else {
            pc.close()
            throw DiveError("无法创建 WebRTC oai-events 数据通道。")
        }
        self.dataChannel = dc

        super.init()
        pc.delegate = self
        dc.delegate = self
    }

    deinit {
        close()
    }

    func setMicEnabled(_ enabled: Bool) {
        localAudioTrack.isEnabled = enabled
    }

    func setSpeakerEnabled(_ enabled: Bool) {
        lock.withLock { remoteAudioTrack }?.isEnabled = enabled
    }

    /// Perform full non-trickle ICE + SDP Offer/Answer exchange with DashScope and wait for DataChannel open.
    func connect(apiKey: String) async throws {
        try Task.checkCancellation()
        let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let offer = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<LKRTCSessionDescription, Error>) in
            peerConnection.offer(for: constraints) { sdp, error in
                if let error { cont.resume(throwing: error) }
                else if let sdp { cont.resume(returning: sdp) }
                else { cont.resume(throwing: DiveError("Missing the local WebRTC offer.")) }
            }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            peerConnection.setLocalDescription(offer) { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            }
        }

        await waitForIceGathering(timeoutMs: 2800)
        try Task.checkCancellation()

        guard let finalOfferSDP = peerConnection.localDescription?.sdp, !finalOfferSDP.isEmpty else {
            throw DiveError("Missing the local WebRTC offer.")
        }
        lastOfferSDP = finalOfferSDP
        guard finalOfferSDP.contains("a=candidate:") else {
            throw DiveError("Timed out gathering WebRTC candidates.")
        }

        let answerSDP = try await CallSdpExchangeClient.exchange(offerSDP: finalOfferSDP, url: signalingURL, apiKey: apiKey)
        lastAnswerSDP = answerSDP

        let answer = LKRTCSessionDescription(type: .answer, sdp: answerSDP)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            peerConnection.setRemoteDescription(answer) { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            }
        }

        let opened = await waitForDataChannelOpen(timeoutMs: 8000)
        guard opened else {
            throw DiveError("Timed out waiting for WebRTC data channel open.")
        }
        lock.withLock {
            if _lastInboundEventAt == nil { _lastInboundEventAt = Date() }
        }
    }

    /// Wait for server's `session.created` event so `sessionID` is populated before configuring or reserving.
    func awaitSessionCreated(timeoutMs: Int = 5000) async -> Bool {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            self?.finishSessionCreatedWaiters(false)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { cont in
            let immediate: Bool? = lock.withLock {
                if closed { return false }
                if sessionCreated { return true }
                sessionCreatedWaiters.append(cont)
                return nil
            }
            if let immediate { cont.resume(returning: immediate) }
        }
    }

    /// Send `session.update` and await server `session.updated` acknowledgement (throws on server `error`).
    func updateSessionAndAwaitAck(_ sessionConfig: [String: Any], timeoutMs: Int = 6000) async throws {
        try Task.checkCancellation()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            guard !Task.isCancelled else { return }
            self?.resolveSessionUpdate(.failure(DiveError("WebRTC 等待 session.updated 超时。")))
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let prior = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                let old = sessionUpdateWaiter
                sessionUpdateWaiter = cont
                return old
            }
            prior?.resume(throwing: CancellationError())
            do {
                try sendEvent(["type": "session.update", "session": sessionConfig])
            } catch {
                resolveSessionUpdate(.failure(error))
            }
        }
    }

    private func finishSessionCreatedWaiters(_ ok: Bool) {
        let waiters = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            if ok { sessionCreated = true }
            let w = sessionCreatedWaiters
            sessionCreatedWaiters.removeAll()
            return w
        }
        for w in waiters { w.resume(returning: ok) }
    }

    private func resolveSessionUpdate(_ result: Result<Void, Error>) {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            let w = sessionUpdateWaiter
            sessionUpdateWaiter = nil
            return w
        }
        guard let waiter else { return }
        switch result {
        case .success: waiter.resume()
        case .failure(let err): waiter.resume(throwing: err)
        }
    }

    func sendEvent(_ object: [String: Any]) throws {
        guard dataChannel.readyState == .open else {
            throw DiveError("The Transceiver data channel is closed.")
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        let buffer = LKRTCDataBuffer(data: data, isBinary: false)
        guard dataChannel.sendData(buffer) else {
            throw DiveError("Could not send a Transceiver event.")
        }
    }

    func sendCancelBestEffort() {
        guard dataChannel.readyState == .open else { return }
        let data = Data(#"{"type":"response.cancel"}"#.utf8)
        _ = dataChannel.sendData(LKRTCDataBuffer(data: data, isBinary: false))
    }

    /// The data channel can overtake a new RTP image. Wait only for the
    /// outbound encoder counters to advance, never for a fixed video interval.
    /// This is local delivery evidence, not a model acknowledgement.
    func sentVideo(after baseline: WebRTCStatsSnapshot, timeoutMs: Int = 240) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while !Task.isCancelled, .now < deadline {
            let stats = await pollStats()
            if stats.videoFramesEncoded > baseline.videoFramesEncoded,
               stats.videoBytesSent > baseline.videoBytesSent { return true }
            try? await Task.sleep(for: .milliseconds(12))
        }
        return false
    }

    func pollStats() async -> WebRTCStatsSnapshot {
        if lock.withLock({ closed }) {
            return WebRTCStatsSnapshot(videoFramesEncoded: 0, keyFramesEncoded: 0, videoBytesSent: 0, audioBytesSent: 0, micAudioLevel: 0)
        }
        return await withCheckedContinuation { cont in
            peerConnection.statistics { report in
                var framesEncoded = 0
                var keyFramesEncoded = 0
                var videoBytes = 0
                var audioBytes = 0
                var micLevel = 0.0
                for (_, stat) in report.statistics {
                    if stat.type == "outbound-rtp" {
                        let kind = (stat.values["kind"] as? String) ?? (stat.values["mediaType"] as? String) ?? ""
                        if kind == "video" {
                            framesEncoded += (stat.values["framesEncoded"] as? NSNumber)?.intValue ?? 0
                            keyFramesEncoded += (stat.values["keyFramesEncoded"] as? NSNumber)?.intValue ?? 0
                            videoBytes += (stat.values["bytesSent"] as? NSNumber)?.intValue ?? 0
                        } else if kind == "audio" {
                            audioBytes += (stat.values["bytesSent"] as? NSNumber)?.intValue ?? 0
                        }
                    } else if stat.type == "media-source" {
                        let kind = stat.values["kind"] as? String ?? ""
                        if kind == "audio", let lvl = (stat.values["audioLevel"] as? NSNumber)?.doubleValue {
                            micLevel = max(micLevel, lvl)
                        }
                    }
                }
                cont.resume(returning: WebRTCStatsSnapshot(
                    videoFramesEncoded: framesEncoded,
                    keyFramesEncoded: keyFramesEncoded,
                    videoBytesSent: videoBytes,
                    audioBytesSent: audioBytes,
                    micAudioLevel: micLevel
                ))
            }
        }
    }

    func close() {
        let (iceW, dcW, createdW, updW) = lock.withLock {
            () -> ([CheckedContinuation<Void, Never>], [CheckedContinuation<Bool, Never>], [CheckedContinuation<Bool, Never>], CheckedContinuation<Void, Error>?) in
            guard !closed else { return ([], [], [], nil) }
            closed = true
            let iw = iceGatheringWaiters; iceGatheringWaiters.removeAll()
            let dw = dcOpenWaiters; dcOpenWaiters.removeAll()
            let cw = sessionCreatedWaiters; sessionCreatedWaiters.removeAll()
            let uw = sessionUpdateWaiter; sessionUpdateWaiter = nil
            return (iw, dw, cw, uw)
        }
        capturer.notifyStopped()
        for w in iceW { w.resume() }
        for w in dcW { w.resume(returning: false) }
        for w in createdW { w.resume(returning: false) }
        updW?.resume(throwing: CancellationError())
        localAudioTrack.isEnabled = false
        localVideoTrack.isEnabled = false
        dataChannel.delegate = nil
        dataChannel.close()
        serverDataChannel?.delegate = nil
        serverDataChannel?.close()
        peerConnection.delegate = nil
        peerConnection.close()
        eventsCont.finish()
    }

    private func waitForIceGathering(timeoutMs: Int) async {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            self?.finishIceGatheringWaiters()
        }
        defer { timer.cancel() }
        await withCheckedContinuation { cont in
            let done = lock.withLock { () -> Bool in
                if iceGatheringDone || closed || peerConnection.iceGatheringState == .complete {
                    return true
                }
                iceGatheringWaiters.append(cont)
                return false
            }
            if done { cont.resume() }
        }
    }

    private func finishIceGatheringWaiters() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            iceGatheringDone = true
            let w = iceGatheringWaiters
            iceGatheringWaiters.removeAll()
            return w
        }
        for w in waiters { w.resume() }
    }

    private func waitForDataChannelOpen(timeoutMs: Int) async -> Bool {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            self?.finishDCOpenWaiters(false)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { cont in
            let state: Bool? = lock.withLock {
                if closed { return false }
                if dcOpen || dataChannel.readyState == .open { return true }
                dcOpenWaiters.append(cont)
                return nil
            }
            if let state { cont.resume(returning: state) }
        }
    }

    private func finishDCOpenWaiters(_ opened: Bool) {
        let waiters = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            if opened {
                dcOpen = true
                if _lastInboundEventAt == nil { _lastInboundEventAt = Date() }
            }
            let w = dcOpenWaiters
            dcOpenWaiters.removeAll()
            return w
        }
        for w in waiters { w.resume(returning: opened) }
    }

    // MARK: - LKRTCPeerConnectionDelegate

    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {
        if let audio = stream.audioTracks.first {
            lock.withLock { remoteAudioTrack = audio }
        }
    }
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceConnectionState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCIceGatheringState) {
        if newState == .complete {
            finishIceGatheringWaiters()
        }
    }
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {
        lock.withLock { serverDataChannel = dataChannel }
        dataChannel.delegate = self
    }
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd rtpReceiver: LKRTCRtpReceiver, streams mediaStreams: [LKRTCMediaStream]) {
        if let audio = rtpReceiver.track as? LKRTCAudioTrack {
            lock.withLock { remoteAudioTrack = audio }
        }
    }
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCPeerConnectionState) {
        onConnectionState?(newState)
        if newState == .failed || newState == .closed {
            capturer.notifyStopped()
            finishDCOpenWaiters(false)
            eventsCont.finish()
        }
    }

    // MARK: - LKRTCDataChannelDelegate

    func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) {
        if dataChannel === self.dataChannel {
            if dataChannel.readyState == .open {
                finishDCOpenWaiters(true)
            } else if dataChannel.readyState == .closed {
                finishDCOpenWaiters(false)
                eventsCont.finish()
            }
        }
    }

    func dataChannel(_ dataChannel: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
        guard let obj = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any] else { return }
        lock.withLock { _lastInboundEventAt = Date() }
        let type = obj["type"] as? String ?? ""
        if type == "session.created" {
            if let sess = obj["session"] as? [String: Any] {
                lock.withLock {
                    sessionID = sess["id"] as? String ?? ""
                    inputVision = WebRTCRoute.declaredVision(sess)
                }
            }
            finishSessionCreatedWaiters(true)
        } else if type == "session.updated" {
            let session = obj["session"] as? [String: Any]
            let functions = session?["tools"] as? [[String: Any]]
            lock.withLock {
                registeredFunctions = functions.map { Set($0.compactMap { $0["name"] as? String }) }
                if let session, let declared = WebRTCRoute.declaredVision(session) { inputVision = declared }
            }
            resolveSessionUpdate(.success(()))
        } else if type == "error" {
            let msg = (obj["error"] as? [String: Any])?["message"] as? String ?? "WebRTC session.update 被拒绝"
            resolveSessionUpdate(.failure(DiveError("WebRTC 会话配置失败：\(String(msg.redacted.compact.prefix(120)))")))
        }
        eventsCont.yield(obj)
    }
}

/// Live WebRTC diagnostic probe (`--probe-webrtc [model]`) and Settings connection test
/// directly against DashScope `https://{host}/api/v1/webrtc/realtime`.
enum WebRTCProbe {
    private static func logLine(_ s: String) {
        print(s)
        fflush(stdout)
    }

    private static func sdpMediaSummary(_ sdp: String) -> String {
        sdp.split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { $0.hasPrefix("m=") || $0.hasPrefix("a=send") || $0.hasPrefix("a=recv") || $0.hasPrefix("a=inactive") || $0.contains("H264/90000") || $0.contains("opus/48000") }
            .prefix(16)
            .joined(separator: " | ")
    }

    /// Real WebRTC SDP + H.264 NV12 + DataChannel `session.updated` self-check used by Settings "测试定位".
    static func verifyLiveWebRTC(endpoint: String, apiKey: String, model: String, guideMode: Bool = false) async throws -> (connectMs: Int, framesEncoded: Int, sessionID: String) {
        let t0 = Date()
        let peer = try SkydiveWebRTCPeer(endpoint: endpoint, model: model, videoDirection: .sendOnly)
        defer { peer.close() }
        try await peer.connect(apiKey: apiKey)
        let videoRejected = peer.lastAnswerSDP.contains("\nm=video 0 ") || peer.lastAnswerSDP.contains("\r\nm=video 0 ")
        guard !videoRejected else { throw DiveError("WebRTC 服务端拒绝了 H.264 视频轨。") }
        _ = await peer.awaitSessionCreated(timeoutMs: 5000)
        try await peer.updateSessionAndAwaitAck([
            "modalities": ["text"],
            "instructions": WebRTCReservationPool.systemDirective(guideMode: guideMode, apps: []),
            "tools": [ModelClient.webrtcTool(guideMode: guideMode)]
        ], timeoutMs: 6000)
        let f = try Practice(focused: true, draft: "明天下午三点见").render(includeAX: false)
        for _ in 0..<5 {
            peer.capturer.pushCGImage(f.picture.image)
            try await Task.sleep(for: .milliseconds(90))
        }
        let stats = await peer.pollStats()
        guard stats.videoFramesEncoded >= 1 else { throw DiveError("WebRTC H.264 视频编码器未产出画面帧。") }
        return (Int(Date().timeIntervalSince(t0) * 1000), stats.videoFramesEncoded, peer.sessionID)
    }

    @MainActor
    static func run(modelArg: String?) async {
        let log: @Sendable (String) -> Void = { Self.logLine($0) }
        do {
            let files = try LocalFiles()
            let prefs = try files.read()
            if prefs.activeProvider.isChatGPTSubscription {
                log("WEBRTC PROBE SKIP: ChatGPT 订阅模式仅支持官方 HTTPS Responses，不支持 WebRTC 探针。")
                return
            }
            let endpoint = prefs.activeEndpoint
            let key = try Vault.key(for: endpoint)
            let model = (modelArg?.trimmed.isEmpty == false ? modelArg!.trimmed : "qwen3.8-omni-flash-realtime")
            log("=== DashScope LiveKitWebRTC Probe (1:1 Skydive) ===")
            log("Endpoint: \(URLComponents(string: endpoint)?.host ?? "") | Model: \(model)")

            let peer = try SkydiveWebRTCPeer(endpoint: endpoint, model: model, videoDirection: .sendOnly)
            defer { peer.close() }
            let tConnect = Date()
            try await peer.connect(apiKey: key)
            let connectMs = Int(Date().timeIntervalSince(tConnect) * 1000)
            let videoRejected = peer.lastAnswerSDP.contains("\nm=video 0 ") || peer.lastAnswerSDP.contains("\r\nm=video 0 ")
            log("[Probe 1] connect=\(connectMs)ms videoRejected=\(videoRejected)")
            log("  Offer : \(sdpMediaSummary(peer.lastOfferSDP))")
            log("  Answer: \(sdpMediaSummary(peer.lastAnswerSDP))")
            guard !videoRejected else { throw DiveError("Answer SDP rejected m=video") }

            let created = await peer.awaitSessionCreated(timeoutMs: 5000)
            log("[Probe 1] session.created=\(created) id=\(peer.sessionID)")

            try await peer.updateSessionAndAwaitAck([
                "modalities": ["text"],
                "instructions": WebRTCReservationPool.systemDirective(guideMode: false, apps: []),
                "turn_detection": NSNull(),
                "tools": [ModelClient.webrtcTool(guideMode: false)]
            ], timeoutMs: 6000)
            log("[Probe 1] session.updated ACK OK (modalities=[text], webrtcTool registered)")

            var sim = Practice()
            var frame = try sim.render(includeAX: false)
            for _ in 0..<8 {
                peer.capturer.pushCGImage(frame.picture.image)
                try await Task.sleep(for: .milliseconds(90))
            }
            let stats = await peer.pollStats()
            log("[Probe 2] H.264 RTP stats: framesEncoded=\(stats.videoFramesEncoded) keyFrames=\(stats.keyFramesEncoded) videoBytes=\(stats.videoBytesSent) audioBytes=\(stats.audioBytesSent)")
            guard stats.videoFramesEncoded >= 3 && stats.videoBytesSent > 0 else {
                throw DiveError("H.264 RTP did not transmit frames")
            }

            // [Probe 3] Live multi-step Practice computer-use loop over WebRTC H.264 + DataChannel
            var history = [String]()
            let tLoop = Date()
            for step in 1...6 {
                for _ in 0..<4 {
                    peer.capturer.pushCGImage(frame.picture.image)
                    try await Task.sleep(for: .milliseconds(55))
                }
                let tStep = Date()
                let prompt = """
                目标：\(Practice.goal)
                最近动作：\(history.suffix(6).joined(separator: "；"))
                请对照最新 H.264 画面立即调用一次 operate 工具执行下一步。
                """
                try peer.sendEvent([
                    "type": "conversation.item.create",
                    "item": [
                        "type": "message",
                        "role": "user",
                        "content": [["type": "input_text", "text": prompt]]
                    ]
                ])
                try peer.sendEvent(["type": "response.create"])

                var acc = RealtimeEventAccumulator()
                for await ev in peer.events {
                    try acc.ingest(ev)
                    if acc.ended { break }
                }
                let (action, callID) = try acc.finish()
                let stepMs = Int(Date().timeIntervalSince(tStep) * 1000)
                log("  [WebRTC step \(step)] \(stepMs)ms action=\(action.kind.rawValue) desc=\(action.desc)")
                if let callID {
                    try peer.sendEvent([
                        "type": "conversation.item.create",
                        "item": [
                            "type": "function_call_output",
                            "call_id": callID,
                            "output": #"{"ok":true}"#
                        ]
                    ])
                }
                if action.kind == .done {
                    log("[Probe 3] WebRTC Multi-Step Loop DONE: total=\(Int(Date().timeIntervalSince(tLoop) * 1000))ms sent='\(sim.sent)' count=\(sim.count)")
                    break
                }
                try sim.perform(action, in: frame)
                history.append("已执行 \(action.desc)")
                frame = try sim.render(includeAX: false)
            }
            log("WEBRTC PROBE PASS")
        } catch {
            log("WEBRTC PROBE ERROR: \(error.localizedDescription.redacted)")
            exit(1)
        }
    }
}
