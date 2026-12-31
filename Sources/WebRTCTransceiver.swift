import AppKit
import ApplicationServices
import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Carbon
import ScreenCaptureKit
import LiveKitWebRTC

/// Typed HTTP signaling error preserving status codes so auth/quota failures (400/401/402/403/429)
/// never trigger futile WebSocket fallbacks.
struct WebRTCSignalingError: LocalizedError, Sendable {
    let statusCode: Int
    let message: String

    var isAuthOrQuotaError: Bool {
        statusCode == 400 || statusCode == 401 || statusCode == 402 || statusCode == 403 || statusCode == 429
    }

    var errorDescription: String? { message }
}

struct SignalingExchangeResult: Sendable {
    let answerSDP: String
    let sessionID: String
}

enum SignalingExchangeMode {
    case legacySDP
    case openAILiveJSON(session: [String: Any])
}

/// HTTP SDP Offer/Answer exchange client for legacy Realtime WebRTC (`application/sdp`)
/// and OpenAI Live V1 (`POST /v1/live/sessions` JSON exchange).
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

    static func exchange(
        offerSDP: String,
        url: URL,
        apiKey: String,
        mode: SignalingExchangeMode
    ) async throws -> SignalingExchangeResult {
        switch mode {
        case .legacySDP:
            let sdp = try await exchange(offerSDP: offerSDP, url: url, apiKey: apiKey)
            return SignalingExchangeResult(answerSDP: sdp, sessionID: "")
        case .openAILiveJSON(let session):
            return try await exchangeOpenAILive(offerSDP: offerSDP, url: url, apiKey: apiKey, session: session)
        }
    }

    static func exchangeOpenAILive(
        offerSDP: String,
        url: URL,
        apiKey: String,
        session sessionPayload: [String: Any]
    ) async throws -> SignalingExchangeResult {
        guard (!apiKey.isEmpty || Endpoint.isLocal(url.absoluteString)),
              !apiKey.contains(where: \.isWhitespace),
              !LiveWireDialect.looksLikeSIWCOAuthToken(apiKey) else {
            throw WebRTCSignalingError(statusCode: 401, message: "WebRTC 鉴权密钥无效。")
        }
        let conf = URLSessionConfiguration.ephemeral
        conf.timeoutIntervalForRequest = 14
        conf.timeoutIntervalForResource = 20
        conf.urlCache = nil
        conf.httpCookieStorage = nil
        conf.urlCredentialStorage = nil
        let urlSession = URLSession(configuration: conf, delegate: StopRedirects(), delegateQueue: nil)
        defer { urlSession.invalidateAndCancel() }

        let payload: [String: Any] = [
            "session": sessionPayload,
            "transport": [
                "type": "webrtc",
                "sdp": offerSDP
            ]
        ]
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        if !apiKey.isEmpty { req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])

        let (data, resp) = try await urlSession.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw DiveError("OpenAI Live WebRTC 握手无响应。")
        }
        let snippet = String(decoding: data.prefix(65_536), as: UTF8.self)
        guard (200..<300).contains(http.statusCode) else {
            let errDetail: String = {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let msg = (obj["error"] as? [String: Any])?["message"] as? String ?? (obj["message"] as? String) {
                    return String(msg.redacted.compact.prefix(180))
                }
                return String(snippet.redacted.compact.prefix(180))
            }()
            throw WebRTCSignalingError(
                statusCode: http.statusCode,
                message: "OpenAI Live 拒绝了 WebRTC 会话请求 (HTTP \(http.statusCode))：\(errDetail)"
            )
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let transport = json["transport"] as? [String: Any],
              let answerSDP = transport["sdp"] as? String,
              answerSDP.trimmed.hasPrefix("v=0") else {
            throw DiveError("Invalid OpenAI Live WebRTC answer.")
        }
        let sessionObj = json["session"] as? [String: Any]
        let sessionID = (sessionObj?["id"] as? String)?.trimmed
            ?? (json["id"] as? String)?.trimmed
            ?? ""
        return SignalingExchangeResult(answerSDP: answerSDP, sessionID: sessionID)
    }
}

/// VideoToolbox H.264 encoder wrapper enforcing ~3 s periodic IDR frames and atomic
/// on-demand IDR injection on privacy-mask transitions, 0 Hz wakeup, and burst entry.
final class KeyFramePolicyEncoder: NSObject, LKRTCVideoEncoder, @unchecked Sendable {
    private let inner: LKRTCVideoEncoder
    private weak var policy: KeyFramePolicyEncoderFactory?
    private let nowNsProvider: @Sendable () -> Int64
    private let lock = NSLock()
    private var lastKeyFrameNs: Int64 = 0

    init(
        inner: LKRTCVideoEncoder,
        policy: KeyFramePolicyEncoderFactory,
        nowNsProvider: @escaping @Sendable () -> Int64
    ) {
        self.inner = inner
        self.policy = policy
        self.nowNsProvider = nowNsProvider
        super.init()
    }

    func setCallback(_ callback: RTCVideoEncoderCallback?) {
        guard let callback else {
            inner.setCallback(nil)
            return
        }
        inner.setCallback { [weak self] image, info in
            if image.frameType == .videoFrameKey, let self {
                let nowNs = self.nowNsProvider()
                self.lock.withLock {
                    if nowNs > self.lastKeyFrameNs {
                        self.lastKeyFrameNs = nowNs
                    }
                }
            }
            return callback(image, info)
        }
    }

    func startEncode(with settings: LKRTCVideoEncoderSettings, numberOfCores: Int32) -> Int {
        lock.withLock { lastKeyFrameNs = 0 }
        policy?.resetForcedKeyFrames()
        return inner.startEncode(with: settings, numberOfCores: numberOfCores)
    }

    func release() -> Int {
        lock.withLock { lastKeyFrameNs = 0 }
        policy?.resetForcedKeyFrames()
        return inner.release()
    }

    func encode(
        _ frame: LKRTCVideoFrame,
        codecSpecificInfo info: LKRTCCodecSpecificInfo?,
        frameTypes: [NSNumber]
    ) -> Int {
        let nowNs = nowNsProvider()
        let prevKeyNs = lock.withLock { lastKeyFrameNs }
        let hasForceAttachment: Bool = {
            guard let rtcPB = frame.buffer as? LKRTCCVPixelBuffer else { return false }
            guard let att = CVBufferCopyAttachment(
                rtcPB.pixelBuffer,
                ScreenVideoCapturer.forceIDRAttachmentKey,
                nil
            ) else {
                return false
            }
            return CFEqual(att, kCFBooleanTrue)
        }()
        let forceKey = policy?.shouldForceKeyFrame(
            lastKeyFrameNs: prevKeyNs,
            nowNs: nowNs,
            incomingFrameTypes: frameTypes,
            hasForceAttachment: hasForceAttachment
        ) ?? hasForceAttachment
        let keyValue = NSNumber(value: LKRTCFrameType.videoFrameKey.rawValue)
        let effectiveTypes: [NSNumber] = forceKey
            ? (frameTypes.isEmpty ? [keyValue] : frameTypes.map { _ in keyValue })
            : frameTypes
        let status = inner.encode(frame, codecSpecificInfo: info, frameTypes: effectiveTypes)
        if forceKey {
            if status >= 0 {
                lock.withLock { lastKeyFrameNs = nowNs }
            } else {
                policy?.requestKeyFrame(count: 1)
            }
        }
        return status
    }

    func setBitrate(_ bitrateKbit: UInt32, framerate: UInt32) -> Int32 {
        inner.setBitrate(bitrateKbit, framerate: framerate)
    }

    func implementationName() -> String { inner.implementationName() }
    func scalingSettings() -> LKRTCVideoEncoderQpThresholds? { inner.scalingSettings() }
    var resolutionAlignment: Int { inner.resolutionAlignment }
    var applyAlignmentToAllSimulcastLayers: Bool { inner.applyAlignmentToAllSimulcastLayers }
    var supportsNativeHandle: Bool { inner.supportsNativeHandle }
}

final class KeyFramePolicyEncoderFactory: NSObject, LKRTCVideoEncoderFactory, @unchecked Sendable {
    static let defaultKeyFrameIntervalNs: Int64 = 3_000_000_000

    private let inner: LKRTCVideoEncoderFactory
    private let keyFrameIntervalNs: Int64
    private let nowNsProvider: @Sendable () -> Int64
    private let lock = NSLock()
    private var _pendingForcedKeyFrames: Int = 0

    var pendingForcedKeyFramesForTesting: Int {
        lock.withLock { _pendingForcedKeyFrames }
    }

    init(
        inner: LKRTCVideoEncoderFactory = LKRTCDefaultVideoEncoderFactory(),
        keyFrameIntervalNs: Int64 = KeyFramePolicyEncoderFactory.defaultKeyFrameIntervalNs,
        nowNsProvider: @escaping @Sendable () -> Int64 = { ScreenVideoCapturer.hostNowNs() }
    ) {
        self.inner = inner
        self.keyFrameIntervalNs = max(100_000_000, keyFrameIntervalNs)
        self.nowNsProvider = nowNsProvider
        super.init()
    }

    func requestKeyFrame(count: Int = 1) {
        let requested = max(1, count)
        lock.withLock {
            _pendingForcedKeyFrames = max(_pendingForcedKeyFrames, requested)
        }
    }

    func resetForcedKeyFrames() {
        lock.withLock {
            _pendingForcedKeyFrames = 0
        }
    }

    func shouldForceKeyFrame(
        lastKeyFrameNs: Int64,
        nowNs: Int64,
        incomingFrameTypes: [NSNumber],
        hasForceAttachment: Bool = false
    ) -> Bool {
        let keyValue = NSNumber(value: LKRTCFrameType.videoFrameKey.rawValue)
        let upstreamRequested = incomingFrameTypes.contains(keyValue)
        let intervalElapsed = lastKeyFrameNs == 0 || (nowNs - lastKeyFrameNs) >= keyFrameIntervalNs
        let atomicForced = lock.withLock { () -> Bool in
            guard _pendingForcedKeyFrames > 0 else { return false }
            _pendingForcedKeyFrames -= 1
            return true
        }
        return upstreamRequested || intervalElapsed || atomicForced || hasForceAttachment
    }

    func createEncoder(_ info: LKRTCVideoCodecInfo) -> LKRTCVideoEncoder? {
        inner.createEncoder(info).map {
            KeyFramePolicyEncoder(inner: $0, policy: self, nowNsProvider: nowNsProvider)
        }
    }

    func supportedCodecs() -> [LKRTCVideoCodecInfo] { inner.supportedCodecs() }
    func implementations() -> [LKRTCVideoCodecInfo] { inner.implementations?() ?? inner.supportedCodecs() }
    func encoderSelector() -> LKRTCVideoEncoderSelector? { inner.encoderSelector?() }
    func queryCodecSupport(_ info: LKRTCVideoCodecInfo, scalabilityMode: String?) -> LKRTCVideoEncoderCodecSupport {
        inner.queryCodecSupport?(info, scalabilityMode: scalabilityMode) ?? LKRTCVideoEncoderCodecSupport(supported: true)
    }
}

@_silgen_name("OSAtomicAdd64Barrier")
private func webrtcAtomicAdd64Barrier(_ amount: Int64, _ value: UnsafeMutablePointer<Int64>) -> Int64

@_silgen_name("OSAtomicCompareAndSwap64Barrier")
private func webrtcAtomicCAS64Barrier(
    _ oldValue: Int64,
    _ newValue: Int64,
    _ theValue: UnsafeMutablePointer<Int64>
) -> Bool

/// Zero-conflict post-AEC real-time audio capture tap backed by a lock-free cache-line-padded SPSC
/// float ring buffer (`480`-sample chunks).
///
/// Real-time audio callback thread invariants (`audioProcessingProcess`):
/// - ZERO second `AVAudioEngine` (attaches to WebRTC's shared `LKRTCDefaultAudioProcessingModule`).
/// - ZERO heap allocations.
/// - ZERO locks (`NSLock` / `os_unfair_lock`).
/// - ZERO Swift concurrency calls (`Task`, `actor`, `AsyncStream`, `@MainActor`).
/// - Copies `480`-sample chunks into pre-allocated memory and wakes a `.userInteractive` drain queue
///   via wait-free `DispatchSourceUserDataAdd` (`dispatch_source_merge_data`).
final class PostAECAudioTap: NSObject, LKRTCAudioCustomProcessingDelegate, @unchecked Sendable {
    static let chunkFrames = 480
    static let slotCount = 128 // Power of two (128 * 480 = 61,440 samples = 1.28s @ 48 kHz)
    private static let slotMask = Int64(slotCount - 1)
    private static let chunkByteCount = chunkFrames * MemoryLayout<Float>.stride
    private static let defaultSampleRate: Double = 48_000.0

    // Pre-allocated contiguous float storage (never resized after init).
    private let ringStorage: UnsafeMutablePointer<Float>
    private let producerAccumBuffer: UnsafeMutablePointer<Float>
    private let consumerDrainBuffer: UnsafeMutablePointer<Float>

    // Cache-line-isolated (64-byte stride) wait-free 64-bit atomic slots:
    // slot 0 (offset 0):   writeSeq (RT producer increments, drain consumer loads)
    // slot 8 (offset 64):  readSeq  (drain consumer increments, RT producer loads)
    // slot 16 (offset 128): sampleRateBits (IEEE-754 Double bitPattern)
    // slot 24 (offset 192): tapActiveFlag (1 when callback != nil, 0 otherwise)
    // slot 32 (offset 256): droppedChunksCounter
    private let atomicArena: UnsafeMutableRawPointer
    private let writeSeqPtr: UnsafeMutablePointer<Int64>
    private let readSeqPtr: UnsafeMutablePointer<Int64>
    private let sampleRateBitsPtr: UnsafeMutablePointer<Int64>
    private let tapActivePtr: UnsafeMutablePointer<Int64>
    private let droppedChunksPtr: UnsafeMutablePointer<Int64>

    // Producer-thread-only accumulator count for sub-480 sample frames (never touched off RT thread).
    private var producerAccumCount: Int = 0

    // Control / consumer-side callback state (NEVER acquired on the RT audio callback thread).
    private let callbackLock = NSLock()
    private var _callback: ((UnsafeBufferPointer<Float>, Double) -> Void)?
    private var _callbackOwnerID: UUID?

    private let drainQueue = DispatchQueue(label: "com.aircue.webrtc.post-aec-drain", qos: .userInteractive)
    private let wakeSource: DispatchSourceUserDataAdd

    override init() {
        let totalRingFloats = Self.slotCount * Self.chunkFrames
        self.ringStorage = UnsafeMutablePointer<Float>.allocate(capacity: totalRingFloats)
        self.ringStorage.initialize(repeating: 0, count: totalRingFloats)

        self.producerAccumBuffer = UnsafeMutablePointer<Float>.allocate(capacity: Self.chunkFrames)
        self.producerAccumBuffer.initialize(repeating: 0, count: Self.chunkFrames)

        self.consumerDrainBuffer = UnsafeMutablePointer<Float>.allocate(capacity: Self.chunkFrames)
        self.consumerDrainBuffer.initialize(repeating: 0, count: Self.chunkFrames)

        let arenaBytes = 64 * 6
        self.atomicArena = UnsafeMutableRawPointer.allocate(byteCount: arenaBytes, alignment: 64)
        memset(self.atomicArena, 0, arenaBytes)
        self.writeSeqPtr = self.atomicArena.advanced(by: 0).assumingMemoryBound(to: Int64.self)
        self.readSeqPtr = self.atomicArena.advanced(by: 64).assumingMemoryBound(to: Int64.self)
        self.sampleRateBitsPtr = self.atomicArena.advanced(by: 128).assumingMemoryBound(to: Int64.self)
        self.tapActivePtr = self.atomicArena.advanced(by: 192).assumingMemoryBound(to: Int64.self)
        self.droppedChunksPtr = self.atomicArena.advanced(by: 256).assumingMemoryBound(to: Int64.self)
        self.sampleRateBitsPtr.pointee = Int64(bitPattern: Self.defaultSampleRate.bitPattern)

        let source = DispatchSource.makeUserDataAddSource(queue: self.drainQueue)
        self.wakeSource = source
        super.init()

        source.setEventHandler { [weak self] in
            self?.drainRingOnConsumerQueue()
        }
        source.resume()
    }

    deinit {
        wakeSource.cancel()
        let totalRingFloats = Self.slotCount * Self.chunkFrames
        ringStorage.deinitialize(count: totalRingFloats)
        ringStorage.deallocate()
        producerAccumBuffer.deinitialize(count: Self.chunkFrames)
        producerAccumBuffer.deallocate()
        consumerDrainBuffer.deinitialize(count: Self.chunkFrames)
        consumerDrainBuffer.deallocate()
        atomicArena.deallocate()
    }

    var onPostAECMicPCM: ((UnsafeBufferPointer<Float>, Double) -> Void)? {
        get { callbackLock.withLock { _callback } }
        set { setCallback(newValue, ownerID: nil) }
    }

    var droppedChunkCount: Int64 {
        webrtcAtomicAdd64Barrier(0, droppedChunksPtr)
    }

    var currentSampleRate: Double {
        loadSampleRateAtomically()
    }

    func setCallback(
        _ callback: ((UnsafeBufferPointer<Float>, Double) -> Void)?,
        ownerID: UUID?
    ) {
        let isActive: Int64 = (callback != nil) ? 1 : 0
        callbackLock.withLock {
            _callback = callback
            _callbackOwnerID = (callback != nil) ? ownerID : nil
        }
        atomicStore64(isActive, into: tapActivePtr)
        if isActive != 0 {
            wakeSource.add(data: 1)
        }
    }

    func clearCallback(ifOwner ownerID: UUID) {
        let cleared: Bool = callbackLock.withLock {
            guard _callbackOwnerID == ownerID else { return false }
            _callback = nil
            _callbackOwnerID = nil
            return true
        }
        if cleared {
            atomicStore64(0, into: tapActivePtr)
        }
    }

    // MARK: - LKRTCAudioCustomProcessingDelegate (Hard Real-Time Thread)

    func audioProcessingInitialize(sampleRate sampleRateHz: Int, channels: Int) {
        _ = channels
        let validRate = sampleRateHz > 0 ? Double(sampleRateHz) : Self.defaultSampleRate
        atomicStore64(Int64(bitPattern: validRate.bitPattern), into: sampleRateBitsPtr)
        producerAccumCount = 0
    }

    func audioProcessingProcess(audioBuffer: LKRTCAudioBuffer) {
        guard webrtcAtomicAdd64Barrier(0, tapActivePtr) != 0 else {
            producerAccumCount = 0
            return
        }
        let channels = audioBuffer.channels
        let frames = audioBuffer.frames
        guard channels > 0, frames > 0 else { return }
        let ch0 = audioBuffer.rawBuffer(forChannel: 0)
        ingestRealtimeMonoSamples(ch0, frameCount: frames)
    }

    func audioProcessingRelease() {
        producerAccumCount = 0
    }

    /// Deterministic test hook exercising the exact real-time SPSC ring producer path.
    func pushSamplesForTesting(_ samples: UnsafeBufferPointer<Float>, sampleRate: Double = 48_000.0) {
        guard let base = samples.baseAddress, samples.count > 0 else { return }
        if sampleRate > 0 {
            atomicStore64(Int64(bitPattern: sampleRate.bitPattern), into: sampleRateBitsPtr)
        }
        ingestRealtimeMonoSamples(base, frameCount: samples.count)
    }

    @inline(__always)
    private func ingestRealtimeMonoSamples(_ src: UnsafePointer<Float>, frameCount: Int) {
        var enqueuedChunks: UInt = 0

        // Fast path: aligned 480-sample WebRTC 10ms @ 48kHz frame with empty accumulator.
        if frameCount == Self.chunkFrames && producerAccumCount == 0 {
            if writeSingle480ChunkRealtime(from: src) {
                enqueuedChunks = 1
            }
        } else {
            var offset = 0
            while offset < frameCount {
                let remaining = frameCount - offset
                if producerAccumCount == 0 && remaining >= Self.chunkFrames {
                    if writeSingle480ChunkRealtime(from: src.advanced(by: offset)) {
                        enqueuedChunks &+= 1
                    }
                    offset += Self.chunkFrames
                } else {
                    let needed = Self.chunkFrames - producerAccumCount
                    let toCopy = remaining < needed ? remaining : needed
                    memcpy(
                        producerAccumBuffer.advanced(by: producerAccumCount),
                        src.advanced(by: offset),
                        toCopy * MemoryLayout<Float>.stride
                    )
                    producerAccumCount += toCopy
                    offset += toCopy
                    if producerAccumCount == Self.chunkFrames {
                        if writeSingle480ChunkRealtime(from: producerAccumBuffer) {
                            enqueuedChunks &+= 1
                        }
                        producerAccumCount = 0
                    }
                }
            }
        }

        if enqueuedChunks > 0 {
            wakeSource.add(data: enqueuedChunks)
        }
    }

    @inline(__always)
    private func writeSingle480ChunkRealtime(from chunkPtr: UnsafePointer<Float>) -> Bool {
        let w = webrtcAtomicAdd64Barrier(0, writeSeqPtr)
        let r = webrtcAtomicAdd64Barrier(0, readSeqPtr)
        guard (w - r) < Int64(Self.slotCount) else {
            _ = webrtcAtomicAdd64Barrier(1, droppedChunksPtr)
            return false
        }
        let slotOffset = Int(w & Self.slotMask) * Self.chunkFrames
        memcpy(ringStorage.advanced(by: slotOffset), chunkPtr, Self.chunkByteCount)
        _ = webrtcAtomicAdd64Barrier(1, writeSeqPtr)
        return true
    }

    private func drainRingOnConsumerQueue() {
        let sampleRate = loadSampleRateAtomically()
        while true {
            let r = webrtcAtomicAdd64Barrier(0, readSeqPtr)
            let w = webrtcAtomicAdd64Barrier(0, writeSeqPtr)
            guard r < w else { break }

            let slotOffset = Int(r & Self.slotMask) * Self.chunkFrames
            memcpy(consumerDrainBuffer, ringStorage.advanced(by: slotOffset), Self.chunkByteCount)
            _ = webrtcAtomicAdd64Barrier(1, readSeqPtr)

            let cb = callbackLock.withLock { _callback }
            if let cb {
                let bufPtr = UnsafeBufferPointer(start: consumerDrainBuffer, count: Self.chunkFrames)
                cb(bufPtr, sampleRate)
            }
        }
    }

    @inline(__always)
    private func atomicStore64(_ newValue: Int64, into ptr: UnsafeMutablePointer<Int64>) {
        while true {
            let current = webrtcAtomicAdd64Barrier(0, ptr)
            if current == newValue || webrtcAtomicCAS64Barrier(current, newValue, ptr) {
                return
            }
        }
    }

    @inline(__always)
    private func loadSampleRateAtomically() -> Double {
        let bits = UInt64(bitPattern: webrtcAtomicAdd64Barrier(0, sampleRateBitsPtr))
        let decoded = Double(bitPattern: bits)
        return (decoded.isFinite && decoded > 0) ? decoded : Self.defaultSampleRate
    }
}

/// Shared LiveKitWebRTC PeerConnectionFactory singleton with hardware VideoToolbox H.264 encoder/decoder
/// wrapped by `KeyFramePolicyEncoderFactory` (~3s IDR + on-demand IDR injection) and a shared
/// `LKRTCDefaultAudioProcessingModule` delivering lock-free post-AEC mic float PCM.
enum WebRTCFactory {
    static let encoderPolicy = KeyFramePolicyEncoderFactory()
    static let postAECAudioTap = PostAECAudioTap()
    static let audioProcessingModule: LKRTCDefaultAudioProcessingModule = {
        LKRTCDefaultAudioProcessingModule(
            config: nil,
            capturePostProcessingDelegate: postAECAudioTap,
            renderPreProcessingDelegate: nil
        )
    }()
    static var onPostAECMicPCM: ((UnsafeBufferPointer<Float>, Double) -> Void)? {
        get { postAECAudioTap.onPostAECMicPCM }
        set { postAECAudioTap.onPostAECMicPCM = newValue }
    }
    static let shared: LKRTCPeerConnectionFactory = {
        LKRTCInitializeSSL()
        let decoderFactory = LKRTCDefaultVideoDecoderFactory()
        return LKRTCPeerConnectionFactory(
            audioDeviceModuleType: .platformDefault,
            bypassVoiceProcessing: false,
            encoderFactory: encoderPolicy,
            decoderFactory: decoderFactory,
            audioProcessingModule: audioProcessingModule
        )
    }()
}

struct VerifiedAXSurfaceLease: Equatable, Sendable {
    let frontmostPID: pid_t
    let topologySeq: UInt64
    let focusSeq: UInt64
    let verifiedUntilNs: Int64
}

/// Lock-free 3-rate software pacer (`0 Hz` idle / `2 Hz` watched lease / `10 Hz` burst
/// with continuous-motion duty-cycle governor stepping down to ~3-4 Hz after >3 s idle motion).
struct AdaptiveVideoPacer: Sendable {
    enum Mode: String, Equatable, Sendable {
        case idleZeroHz
        case watchedTwoHz
        case burstTenHz
        case continuousMotionThrottled
    }

    struct Decision: Equatable, Sendable {
        let shouldSubmit: Bool
        let mode: Mode
        let exitedZeroHz: Bool
        let enteredBurst: Bool
    }

    // Nominal target intervals (500ms = 2 Hz, 100ms = 10 Hz, 300ms = ~3.3 Hz);
    // actual comparison uses jitter-tolerant spacing (485ms / 88ms / 285ms) so
    // DisplayLink / SCStream cadence jitter never cuts frame rate in half.
    static let watchedIntervalNs: Int64 = 500_000_000
    static let burstIntervalNs: Int64 = 100_000_000
    static let throttledMotionIntervalNs: Int64 = 300_000_000
    static let watchedMinSpacingNs: Int64 = 485_000_000
    static let burstMinSpacingNs: Int64 = 88_000_000
    static let throttledMotionMinSpacingNs: Int64 = 285_000_000
    static let burstDurationNs: Int64 = 1_000_000_000
    static let sustainedMotionThresholdNs: Int64 = 3_000_000_000
    static let lumaDiffThreshold: Double = 0.015

    private(set) var lastSubmittedNs: Int64 = 0
    private(set) var lastSubmittedLuma: [UInt8]?
    private(set) var lumaBurstUntilNs: Int64 = 0
    private(set) var continuousMotionStartNs: Int64 = 0
    private(set) var lastMode: Mode = .idleZeroHz

    mutating func reset() {
        lastSubmittedNs = 0
        lastSubmittedLuma = nil
        lumaBurstUntilNs = 0
        continuousMotionStartNs = 0
        lastMode = .idleZeroHz
    }

    mutating func markEnteredZeroHz() {
        lumaBurstUntilNs = 0
        continuousMotionStartNs = 0
        lastMode = .idleZeroHz
    }

    mutating func evaluate(
        nowNs: Int64,
        luma48x32: [UInt8]?,
        watchLeaseActive: Bool,
        externalBurstUntilNs: Int64
    ) -> Decision {
        let externalBurstActive = nowNs < externalBurstUntilNs
        let lumaBurstWindowActive = nowNs < lumaBurstUntilNs

        if !externalBurstActive && !watchLeaseActive {
            markEnteredZeroHz()
            return Decision(shouldSubmit: false, mode: .idleZeroHz, exitedZeroHz: false, enteredBurst: false)
        }

        var motionTriggered = false
        if let luma = luma48x32, let prev = lastSubmittedLuma {
            motionTriggered = Core.change(prev, luma) >= Self.lumaDiffThreshold
        }

        if externalBurstActive {
            continuousMotionStartNs = 0
            lumaBurstUntilNs = max(lumaBurstUntilNs, externalBurstUntilNs)
        } else if motionTriggered {
            if continuousMotionStartNs == 0 {
                continuousMotionStartNs = nowNs
            }
            lumaBurstUntilNs = nowNs + Self.burstDurationNs
        } else if !lumaBurstWindowActive {
            continuousMotionStartNs = 0
        }

        let burstActive = externalBurstActive || (nowNs < lumaBurstUntilNs)
        let sustainedIdleMotion = !externalBurstActive
            && burstActive
            && continuousMotionStartNs > 0
            && (nowNs - continuousMotionStartNs) > Self.sustainedMotionThresholdNs

        let targetMode: Mode
        let requiredSpacingNs: Int64
        if sustainedIdleMotion {
            targetMode = .continuousMotionThrottled
            requiredSpacingNs = Self.throttledMotionMinSpacingNs
        } else if burstActive {
            targetMode = .burstTenHz
            requiredSpacingNs = Self.burstMinSpacingNs
        } else {
            targetMode = .watchedTwoHz
            requiredSpacingNs = Self.watchedMinSpacingNs
        }

        let spacingOK = lastSubmittedNs == 0 || (nowNs - lastSubmittedNs) >= requiredSpacingNs
        guard spacingOK else {
            return Decision(shouldSubmit: false, mode: targetMode, exitedZeroHz: false, enteredBurst: false)
        }

        let exitedZeroHz = lastMode == .idleZeroHz
        let enteredBurst = (targetMode == .burstTenHz) && (lastMode != .burstTenHz)
        lastSubmittedNs = nowNs
        if let luma = luma48x32 {
            lastSubmittedLuma = luma
        }
        lastMode = targetMode
        return Decision(shouldSubmit: true, mode: targetMode, exitedZeroHz: exitedZeroHz, enteredBurst: enteredBurst)
    }
}

/// Zero-copy NV12 ScreenCaptureKit -> LiveKitWebRTC H.264 video capturer with:
/// - Single 10 Hz `SCStream` excluding own app + macOS Notification Center banners
/// - Lock-free serial `captureQueue` 3-rate software pacer (`0 / 2 / 10 Hz` + ~3-4 Hz motion governor)
/// - Synchronous pre-enqueue privacy frame gate + 1-frame black NV12 IDR flush on `safe -> blocked`
final class ScreenVideoCapturer: LKRTCVideoCapturer, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum BurstReason: String, Sendable {
        case speechOnset
        case postAction
        case lumaChange
    }

    enum AXSurfaceCheckOutcome: Equatable, Sendable {
        case clear
        case blocked
        case transient
    }

    static let forceIDRAttachmentKey: CFString = "AirCueForceIDR" as CFString

    struct PrivacyDependencies: Sendable {
        let isScreenLocked: @Sendable () -> Bool
        let isSecureInput: @Sendable () -> Bool
        let sequenceSnapshot: @Sendable () -> (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64)
        let isDisplaySafe: @Sendable (_ ownPID: pid_t, _ displayBounds: CGRect, _ excludedNotificationPIDs: Set<pid_t>) -> Bool
        let topmostNonOwnWindowPID: @Sendable (_ ownPID: pid_t, _ displayBounds: CGRect) -> pid_t
        let checkAXSurface: @Sendable (_ targetPID: pid_t, _ frontmostPID: pid_t, _ displayBounds: CGRect) -> AXSurfaceCheckOutcome

        init(
            isScreenLocked: @escaping @Sendable () -> Bool,
            isSecureInput: @escaping @Sendable () -> Bool,
            sequenceSnapshot: @escaping @Sendable () -> (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64),
            isDisplaySafe: @escaping @Sendable (_ ownPID: pid_t, _ displayBounds: CGRect, _ excludedNotificationPIDs: Set<pid_t>) -> Bool,
            topmostNonOwnWindowPID: @escaping @Sendable (_ ownPID: pid_t, _ displayBounds: CGRect) -> pid_t = {
                PrivacyDependencies.liveTopmostNonOwnWindowPID(ownPID: $0, displayBounds: $1)
            },
            checkAXSurface: @escaping @Sendable (_ targetPID: pid_t, _ frontmostPID: pid_t, _ displayBounds: CGRect) -> AXSurfaceCheckOutcome
        ) {
            self.isScreenLocked = isScreenLocked
            self.isSecureInput = isSecureInput
            self.sequenceSnapshot = sequenceSnapshot
            self.isDisplaySafe = isDisplaySafe
            self.topmostNonOwnWindowPID = topmostNonOwnWindowPID
            self.checkAXSurface = checkAXSurface
        }

        init(
            isScreenLocked: @escaping @Sendable () -> Bool,
            isSecureInput: @escaping @Sendable () -> Bool,
            sequenceSnapshot: @escaping @Sendable () -> (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64),
            isDisplaySafe: @escaping @Sendable (_ ownPID: pid_t, _ displayBounds: CGRect) -> Bool,
            isAXFocusClear: @escaping @Sendable (_ pid: pid_t) -> Bool,
            topmostNonOwnWindowPID: @escaping @Sendable (_ ownPID: pid_t, _ displayBounds: CGRect) -> pid_t = {
                PrivacyDependencies.liveTopmostNonOwnWindowPID(ownPID: $0, displayBounds: $1)
            }
        ) {
            self.isScreenLocked = isScreenLocked
            self.isSecureInput = isSecureInput
            self.sequenceSnapshot = sequenceSnapshot
            self.isDisplaySafe = { ownPID, bounds, _ in isDisplaySafe(ownPID, bounds) }
            self.topmostNonOwnWindowPID = topmostNonOwnWindowPID
            self.checkAXSurface = { targetPID, _, _ in isAXFocusClear(targetPID) ? .clear : .blocked }
        }

        static func areAllNotificationWindowsExcluded(
            displayBounds: CGRect,
            excludedNotificationPIDs: Set<pid_t>
        ) -> Bool {
            guard !excludedNotificationPIDs.isEmpty,
                  let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
                return false
            }
            let notifBundlesLower = Set(VisibleWindowPrivacySweep.notificationCenterBundles.map { $0.lowercased() })
            var pidCache = [pid_t: String]()
            for row in rows {
                let layer = (row[kCGWindowLayer as String] as? Int) ?? -1
                guard layer >= 0 else { continue }
                if (row[kCGWindowIsOnscreen as String] as? Bool) == false { continue }
                let alpha = (row[kCGWindowAlpha as String] as? Double) ?? 1.0
                guard alpha > 0.01 else { continue }
                if let boundsDict = row[kCGWindowBounds as String] as? [String: Any],
                   let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                   !rect.isNull, !rect.isEmpty, !rect.intersects(displayBounds) {
                    continue
                }
                let pid = (row[kCGWindowOwnerPID as String] as? pid_t) ?? 0
                let bundle: String
                if pid > 0 {
                    if let cached = pidCache[pid] {
                        bundle = cached
                    } else {
                        let resolved = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.trimmed.lowercased() ?? ""
                        pidCache[pid] = resolved
                        bundle = resolved
                    }
                } else {
                    bundle = ""
                }
                let ownerName = (row[kCGWindowOwnerName as String] as? String ?? "").trimmed.lowercased()
                let isNotif = notifBundlesLower.contains(bundle)
                    || (bundle.isEmpty && (ownerName == "notificationcenterui" || ownerName == "usernotificationcenter"))
                if isNotif {
                    guard pid > 0, excludedNotificationPIDs.contains(pid) else {
                        return false
                    }
                }
            }
            return true
        }

        static func liveTopmostNonOwnWindowPID(ownPID: pid_t, displayBounds: CGRect) -> pid_t {
            guard !displayBounds.isNull, !displayBounds.isEmpty,
                  let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
                return 0
            }
            for row in rows {
                let layer = (row[kCGWindowLayer as String] as? Int) ?? -1
                guard layer == 0 else { continue }
                if (row[kCGWindowIsOnscreen as String] as? Bool) == false { continue }
                let alpha = (row[kCGWindowAlpha as String] as? Double) ?? 1.0
                guard alpha > 0.01 else { continue }
                guard let boundsDict = row[kCGWindowBounds as String] as? [String: Any],
                      let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      !rect.isNull, !rect.isEmpty, rect.intersects(displayBounds) else {
                    continue
                }
                let pid = (row[kCGWindowOwnerPID as String] as? pid_t) ?? 0
                if pid == ownPID { continue }
                return pid > 0 ? pid : 0
            }
            return 0
        }

        static func liveCheckAXSurface(targetPID: pid_t, frontmostPID: pid_t, displayBounds: CGRect) -> AXSurfaceCheckOutcome {
            guard AXIsProcessTrusted() else { return .transient }
            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked() else { return .blocked }

            let ownPID = getpid()
            let inspector = AXInspector()
            switch inspector.focusProtection(pid: 0) {
            case .protected: return .blocked
            case .unavailable: return .transient
            case .clear: break
            }

            if frontmostPID == ownPID || NSWorkspace.shared.frontmostApplication?.processIdentifier == ownPID {
                switch inspector.focusProtection(pid: ownPID) {
                case .protected: return .blocked
                case .unavailable: return .transient
                case .clear: break
                }
            }

            guard targetPID > 0 else { return .blocked }
            if targetPID != ownPID {
                switch inspector.focusProtection(pid: targetPID) {
                case .protected: return .blocked
                case .unavailable: return .transient
                case .clear: break
                }
            }

            let targetBundle = NSRunningApplication(processIdentifier: targetPID)?.bundleIdentifier?.trimmed ?? ""
            if EpisodicFrameArchive.isProtectedVaultBundle(targetBundle)
                || PrivacySurfacePolicy.isProtectedSystemAuthBundle(targetBundle) {
                return .blocked
            }

            let app = AXUIElementCreateApplication(targetPID)
            AXUIElementSetMessagingTimeout(app, 0.045)
            defer { AXUIElementSetMessagingTimeout(app, 0) }

            func isAXErrorSentinel(_ raw: AnyObject) -> Bool {
                guard CFGetTypeID(raw) == AXValueGetTypeID() else { return false }
                let val = raw as! AXValue
                return AXValueGetType(val) == .axError
            }

            func extractString(_ raw: AnyObject) -> String? {
                guard !isAXErrorSentinel(raw) else { return nil }
                return raw as? String
            }

            func extractBool(_ raw: AnyObject) -> Bool {
                guard !isAXErrorSentinel(raw) else { return false }
                if let b = raw as? Bool { return b }
                if let n = raw as? NSNumber { return n.boolValue }
                return false
            }

            func isSecureNode(role: String?, subrole: String?, protectedContent: Bool) -> Bool {
                if protectedContent { return true }
                if let role, role == "AXSecureTextField" || role == kAXSecureTextFieldSubrole { return true }
                if let subrole, subrole == kAXSecureTextFieldSubrole { return true }
                return false
            }

            func copyAttrWithRetry(_ elem: AXUIElement, _ key: String) -> (AXError, CFTypeRef?) {
                if elem !== app { AXUIElementSetMessagingTimeout(elem, 0.045) }
                var val: CFTypeRef?
                var status = AXUIElementCopyAttributeValue(elem, key as CFString, &val)
                if status == .cannotComplete {
                    val = nil
                    status = AXUIElementCopyAttributeValue(elem, key as CFString, &val)
                }
                return (status, val)
            }

            func copyMultiWithRetry(_ elem: AXUIElement, _ keys: [String]) -> (AXError, [AnyObject]?) {
                if elem !== app { AXUIElementSetMessagingTimeout(elem, 0.045) }
                var out: CFArray?
                var status = AXUIElementCopyMultipleAttributeValues(elem, keys as CFArray, [], &out)
                if status == .cannotComplete {
                    out = nil
                    status = AXUIElementCopyMultipleAttributeValues(elem, keys as CFArray, [], &out)
                }
                guard status == .success, let values = out as? [AnyObject], values.count == keys.count else {
                    return (status, nil)
                }
                return (.success, values)
            }

            // 1. Check focused element + 4-hop container unwrap.
            let (focusStatus, rawFocus) = copyAttrWithRetry(app, kAXFocusedUIElementAttribute)
            if focusStatus == .success, let rawFocus, CFGetTypeID(rawFocus) == AXUIElementGetTypeID() {
                var cur = rawFocus as! AXUIElement
                var seen = Set<AXUIElement>([cur])
                for _ in 0..<4 {
                    let (mErr, vals) = copyMultiWithRetry(cur, [
                        kAXRoleAttribute,
                        kAXSubroleAttribute,
                        "AXProtectedContent",
                        kAXFocusedUIElementAttribute
                    ])
                    if mErr == .cannotComplete { return .transient }
                    guard let vals else { break }
                    let role = extractString(vals[0])
                    let subrole = extractString(vals[1])
                    let prot = extractBool(vals[2])
                    if isSecureNode(role: role, subrole: subrole, protectedContent: prot) {
                        return .blocked
                    }
                    guard let role,
                          ["AXWebArea", "AXGroup", "AXScrollArea"].contains(role),
                          !isAXErrorSentinel(vals[3]),
                          CFGetTypeID(vals[3]) == AXUIElementGetTypeID() else {
                        break
                    }
                    let nextElem = vals[3] as! AXUIElement
                    guard seen.insert(nextElem).inserted else { break }
                    cur = nextElem
                }
            } else if focusStatus != .noValue && focusStatus != .attributeUnsupported && focusStatus != .notImplemented {
                return .transient
            }

            // 2. Locate target window via kAXFocusedWindow / kAXMainWindow / bounds-matched kAXWindows.
            let targetWinBounds = DesktopCapture.window(for: targetPID)?.bounds
            let (fmErr, fmVals) = copyMultiWithRetry(app, [kAXFocusedWindowAttribute, kAXMainWindowAttribute])
            if fmErr == .cannotComplete { return .transient }

            let (winsErr, winsRaw) = copyAttrWithRetry(app, kAXWindowsAttribute)
            if winsErr == .cannotComplete { return .transient }
            let wins = (winsErr == .success ? (winsRaw as? [AXUIElement]) : nil) ?? []

            func windowBounds(_ w: AXUIElement) -> CGRect? {
                let (_, vals) = copyMultiWithRetry(w, [kAXPositionAttribute, kAXSizeAttribute])
                guard let vals, !isAXErrorSentinel(vals[0]), !isAXErrorSentinel(vals[1]),
                      CFGetTypeID(vals[0]) == AXValueGetTypeID(),
                      CFGetTypeID(vals[1]) == AXValueGetTypeID() else {
                    return nil
                }
                var pt = CGPoint.zero
                var sz = CGSize.zero
                AXValueGetValue(vals[0] as! AXValue, .cgPoint, &pt)
                AXValueGetValue(vals[1] as! AXValue, .cgSize, &sz)
                return CGRect(origin: pt, size: sz)
            }

            let focusedWin: AXUIElement? = {
                guard let fmVals, !isAXErrorSentinel(fmVals[0]),
                      CFGetTypeID(fmVals[0]) == AXUIElementGetTypeID() else { return nil }
                return (fmVals[0] as! AXUIElement)
            }()
            let mainWin: AXUIElement? = {
                guard let fmVals, !isAXErrorSentinel(fmVals[1]),
                      CFGetTypeID(fmVals[1]) == AXUIElementGetTypeID() else { return nil }
                return (fmVals[1] as! AXUIElement)
            }()

            let boundsMatchedWin: AXUIElement? = {
                if let targetWinBounds {
                    return wins.first { windowBounds($0)?.close(to: targetWinBounds, tolerance: 8) == true }
                }
                return wins.first {
                    guard let b = windowBounds($0) else { return false }
                    return b.intersects(displayBounds)
                }
            }()

            let targetWindow = boundsMatchedWin ?? focusedWin ?? mainWin ?? (wins.count == 1 ? wins.first : nil)
            guard let winElem = targetWindow else {
                let noWindowsExposed = wins.isEmpty && (
                    winsErr == .success || winsErr == .noValue ||
                    winsErr == .attributeUnsupported || winsErr == .notImplemented
                )
                let cleanFallback = fmErr == .success || fmErr == .noValue ||
                    fmErr == .attributeUnsupported || fmErr == .notImplemented
                if noWindowsExposed && cleanFallback {
                    return TurboPrivacyPolicy.isLiveSecureInputBlocked() ? .blocked : .clear
                }
                return .transient
            }

            // 3. Direct target window AX title + security check.
            let (winErr, winVals) = copyMultiWithRetry(winElem, [
                kAXTitleAttribute,
                kAXRoleAttribute,
                kAXSubroleAttribute,
                "AXProtectedContent",
                kAXChildrenAttribute
            ])
            if winErr == .cannotComplete { return .transient }
            guard let winVals else { return .transient }

            let axTitle = (extractString(winVals[0]) ?? "").trimmed
            if !axTitle.isEmpty,
               (PrivacySurfacePolicy.isSensitiveTitle(axTitle, bundle: targetBundle)
                || PrivacySurfacePolicy.isPrivateBrowserWindow(bundle: targetBundle, title: axTitle)) {
                return .blocked
            }
            if isSecureNode(
                role: extractString(winVals[1]),
                subrole: extractString(winVals[2]),
                protectedContent: extractBool(winVals[3])
            ) {
                return .blocked
            }

            // 4. Bounded descendant scan (<= 50 ms deadline, <= 160 node cap, batched AX queries).
            let deadline = DispatchTime.now() + .milliseconds(50)
            var queue: [(AXUIElement, Int)] = []
            if !isAXErrorSentinel(winVals[4]), let rootChildren = winVals[4] as? [AXUIElement] {
                for child in rootChildren.prefix(160) {
                    queue.append((child, 1))
                }
            }
            var idx = 0
            var visited = Set<AXUIElement>([winElem])
            var visitedCount = 1
            while idx < queue.count, visitedCount < 160, DispatchTime.now() < deadline {
                let (elem, depth) = queue[idx]
                idx += 1
                guard visited.insert(elem).inserted else { continue }
                visitedCount += 1
                let (nodeErr, nodeVals) = copyMultiWithRetry(elem, [
                    kAXRoleAttribute,
                    kAXSubroleAttribute,
                    "AXProtectedContent",
                    kAXChildrenAttribute
                ])
                if nodeErr == .cannotComplete {
                    return .transient
                }
                if nodeErr == .invalidUIElement || nodeErr == .noValue
                    || nodeErr == .attributeUnsupported || nodeErr == .notImplemented {
                    continue
                }
                guard nodeErr == .success, let nodeVals else {
                    return .transient
                }
                if isSecureNode(
                    role: extractString(nodeVals[0]),
                    subrole: extractString(nodeVals[1]),
                    protectedContent: extractBool(nodeVals[2])
                ) {
                    return .blocked
                }
                guard depth < 14, queue.count < 160,
                      !isAXErrorSentinel(nodeVals[3]),
                      let children = nodeVals[3] as? [AXUIElement] else {
                    continue
                }
                for child in children.prefix(160 - queue.count) {
                    queue.append((child, depth + 1))
                }
            }
            return TurboPrivacyPolicy.isLiveSecureInputBlocked() ? .blocked : .clear
        }

        static let live = PrivacyDependencies(
            isScreenLocked: { AudioInputGuard.shared.isScreenLocked },
            isSecureInput: { TurboPrivacyPolicy.isLiveSecureInputBlocked() },
            sequenceSnapshot: { LiveSurfaceMonitor.shared.sequenceSnapshot() },
            isDisplaySafe: { ownPID, bounds, excludedNotificationPIDs in
                if TurboPrivacyPolicy.isRuntimeUnrestricted {
                    return !bounds.isNull && !bounds.isEmpty && bounds.width > 0 && bounds.height > 0 && !AudioInputGuard.shared.isScreenLocked
                }
                let excludeNotifs = areAllNotificationWindowsExcluded(
                    displayBounds: bounds,
                    excludedNotificationPIDs: excludedNotificationPIDs
                )
                return VisibleWindowPrivacySweep.isContinuousVideoDisplaySafe(
                    ownPID: ownPID,
                    displayBounds: bounds,
                    excludingNotificationBundles: excludeNotifs
                )
            },
            topmostNonOwnWindowPID: { ownPID, bounds in
                liveTopmostNonOwnWindowPID(ownPID: ownPID, displayBounds: bounds)
            },
            checkAXSurface: { targetPID, frontmostPID, bounds in
                if TurboPrivacyPolicy.isRuntimeUnrestricted {
                    return AXIsProcessTrusted() ? .clear : .transient
                }
                return liveCheckAXSurface(targetPID: targetPID, frontmostPID: frontmostPID, displayBounds: bounds)
            }
        )
    }

    private struct SurfaceKey: Equatable {
        let pid: pid_t
        let topologySeq: UInt64
        let focusSeq: UInt64
    }

    private enum PrivacyGateOutcome {
        case allow(blockedToSafeTransition: Bool)
        case dropUnverified
        case blockNow
    }

    private static let axLeaseTTLNs: Int64 = 2_000_000_000

    private let captureQueue = DispatchQueue(label: "com.aircue.webrtc.screen", qos: .userInteractive)
    private let privacyVerifyQueue = DispatchQueue(label: "com.aircue.webrtc.privacy-verify", qos: .userInitiated)
    private let lock = NSLock()
    private let leaseLock = NSLock()
    private let ownPID: pid_t = getpid()
    private let encoderPolicy: KeyFramePolicyEncoderFactory
    private let privacyDeps: PrivacyDependencies
    private let nowNsProvider: @Sendable () -> Int64
    private weak var videoSource: LKRTCVideoSource?
    private var stream: SCStream?
    private var _displayBounds: CGRect = CGDisplayBounds(CGMainDisplayID())
    private var _displayID: CGDirectDisplayID = CGMainDisplayID()
    private var _captureOutputSize: (width: Int, height: Int) = (1280, 720)
    private var _scFilterExcludedNotificationPIDs: Set<pid_t> = []
    private var _paused = false
    private var _transmitting = false
    private var _privacyMasked = false
    private var _watchLeaseActive = false
    private var _externalBurstUntilNs: Int64 = 0
    private var _pacerResetEpoch: UInt64 = 0
    private var _onVideoTransmissionChanged: (@MainActor (Bool) -> Void)?
    private var _onPrivacyMaskChanged: (@MainActor (Bool) -> Void)?
    private var _onPacerModeChanged: (@MainActor (AdaptiveVideoPacer.Mode) -> Void)?
    private var latestPtsNs: Int64 = 0
    private var fenceWaiters: [(afterNs: Int64, id: UUID, cont: CheckedContinuation<Bool, Never>)] = []

    // Leaf-locked VerifiedAXSurfaceLease + coalesced async verification token
    private var axSurfaceLease: VerifiedAXSurfaceLease?
    private var axExplicitlyBlockedKey: SurfaceKey?
    private var inFlightVerifyKey: SurfaceKey?
    private var verifyGeneration: UInt64 = 0

    // captureQueue-confined state (zero locks inside hot pacer/privacy path)
    private var pacer = AdaptiveVideoPacer()
    private var seenPacerResetEpoch: UInt64 = 0
    private var hadUnmaskedRemoteFrame = false
    private var lastReportedPacerMode: AdaptiveVideoPacer.Mode = .idleZeroHz
    private var lastSubmittedTimestampNs: Int64 = 0
    private var cachedBlackBuffer: (width: Int, height: Int, buffer: CVPixelBuffer)?

    var displayBounds: CGRect { lock.withLock { _displayBounds } }
    var displayID: CGDirectDisplayID { lock.withLock { _displayID } }
    var isPrivacyMasked: Bool { lock.withLock { _privacyMasked } }
    var isWatchLeaseActive: Bool { lock.withLock { _watchLeaseActive } }
    var onVideoTransmissionChanged: (@MainActor (Bool) -> Void)? {
        get { lock.withLock { _onVideoTransmissionChanged } }
        set { lock.withLock { _onVideoTransmissionChanged = newValue } }
    }
    var onPrivacyMaskChanged: (@MainActor (Bool) -> Void)? {
        get { lock.withLock { _onPrivacyMaskChanged } }
        set { lock.withLock { _onPrivacyMaskChanged = newValue } }
    }
    var onPacerModeChanged: (@MainActor (AdaptiveVideoPacer.Mode) -> Void)? {
        get { lock.withLock { _onPacerModeChanged } }
        set { lock.withLock { _onPacerModeChanged = newValue } }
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

    private func notifyPrivacyMasked(_ masked: Bool) {
        let handler: (@MainActor (Bool) -> Void)? = lock.withLock {
            guard _privacyMasked != masked else { return nil }
            _privacyMasked = masked
            return _onPrivacyMaskChanged
        }
        if let handler {
            Task { @MainActor in
                handler(masked)
            }
        }
    }

    private func notifyPacerMode(_ mode: AdaptiveVideoPacer.Mode) {
        let handler = lock.withLock { _onPacerModeChanged }
        if let handler {
            Task { @MainActor in
                handler(mode)
            }
        }
    }

    func notifyStopped() {
        notifyTransmission(false)
    }

    init(
        videoSource: LKRTCVideoSource,
        encoderPolicy: KeyFramePolicyEncoderFactory = WebRTCFactory.encoderPolicy,
        privacyDeps: PrivacyDependencies = .live,
        nowNsProvider: @escaping @Sendable () -> Int64 = { ScreenVideoCapturer.hostNowNs() }
    ) {
        self.videoSource = videoSource
        self.encoderPolicy = encoderPolicy
        self.privacyDeps = privacyDeps
        self.nowNsProvider = nowNsProvider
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

    func setWatchLeaseActive(_ active: Bool) {
        let changed = lock.withLock { () -> Bool in
            let prev = _watchLeaseActive
            _watchLeaseActive = active
            if !active {
                _pacerResetEpoch &+= 1
            }
            return prev != active
        }
        if active && changed {
            encoderPolicy.requestKeyFrame()
        } else if !active {
            captureQueue.async { [weak self] in
                guard let self else { return }
                self.pacer.markEnteredZeroHz()
                if self.lastReportedPacerMode != .idleZeroHz {
                    self.lastReportedPacerMode = .idleZeroHz
                    self.notifyPacerMode(.idleZeroHz)
                }
                self.notifyTransmission(false)
            }
        }
    }

    func triggerBurst(reason: BurstReason, durationMs: Int = 1000) {
        _ = reason
        let nowNs = nowNsProvider()
        let deadlineNs = nowNs + Int64(max(100, durationMs)) * 1_000_000
        let wasIdle = lock.withLock { () -> Bool in
            let idle = !_watchLeaseActive && nowNs >= _externalBurstUntilNs
            if deadlineNs > _externalBurstUntilNs {
                _externalBurstUntilNs = deadlineNs
            }
            return idle
        }
        if wasIdle {
            encoderPolicy.requestKeyFrame()
        }
    }

    func clearBurstForIdle() {
        lock.withLock {
            _externalBurstUntilNs = 0
            _pacerResetEpoch &+= 1
        }
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.pacer.markEnteredZeroHz()
            if self.lastReportedPacerMode != .idleZeroHz {
                self.lastReportedPacerMode = .idleZeroHz
                self.notifyPacerMode(.idleZeroHz)
            }
            self.notifyTransmission(false)
        }
    }

    func start(displayID targetID: CGDirectDisplayID? = nil,
               fps: Int = 10,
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

        let notifBundles = Set(VisibleWindowPrivacySweep.notificationCenterBundles.map { $0.lowercased() })
        let ownApps = await WindowFrames.ownApplications(in: content)
        let allApps = content.applications + content.windows.compactMap(\.owningApplication)
        var excludedApps: [SCRunningApplication] = ownApps
        var seenAppPIDs = Set(ownApps.map(\.processID))
        for app in allApps where app.processID > 0 {
            let bundle = app.bundleIdentifier.trimmed.lowercased()
            if notifBundles.contains(bundle), seenAppPIDs.insert(app.processID).inserted {
                excludedApps.append(app)
            }
        }
        let excludedWindows = content.windows.filter { win in
            let pid = win.owningApplication?.processID ?? 0
            let bundle = win.owningApplication?.bundleIdentifier.trimmed.lowercased() ?? ""
            return pid == ownPID
                || excludedWindowIDs.contains(win.windowID)
                || notifBundles.contains(bundle)
        }
        let useExcludedApps = excludedWindowIDs.isEmpty && !excludedApps.isEmpty
        let excludedNotifPIDs: Set<pid_t> = useExcludedApps
            ? Set(excludedApps.compactMap { app in
                let bundle = app.bundleIdentifier.trimmed.lowercased()
                return (notifBundles.contains(bundle) && app.processID > 0) ? app.processID : nil
            })
            : []
        let filter: SCContentFilter = useExcludedApps
            ? SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: [])
            : SCContentFilter(display: display, excludingWindows: excludedWindows)

        let scale = min(1.0, Double(maxLongEdge) / Double(max(display.width, display.height)))
        let rawW = max(2, Int((Double(display.width) * scale).rounded()))
        let rawH = max(2, Int((Double(display.height) * scale).rounded()))
        let outW = max(2, rawW & ~1)
        let outH = max(2, rawH & ~1)

        // Allow 30 fps on VideoAdapter so urgent 1-frame black privacy flushes are never cadence-dropped.
        videoSource?.adaptOutputFormat(toWidth: Int32(outW), height: Int32(outH), fps: Int32(max(fps, 30)))

        let cfg = SCStreamConfiguration()
        cfg.width = outW
        cfg.height = outH
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, min(fps, 15))))
        cfg.queueDepth = 3
        cfg.showsCursor = false
        cfg.capturesAudio = false
        cfg.colorSpaceName = CGColorSpace.sRGB

        captureQueue.async { [weak self] in
            guard let self else { return }
            self.pacer.reset()
            self.hadUnmaskedRemoteFrame = false
            self.lastReportedPacerMode = .idleZeroHz
            if let black = Self.makeBlackNV12PixelBuffer(width: outW, height: outH) {
                self.cachedBlackBuffer = (outW, outH, black)
            }
        }
        let newStream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)

        leaseLock.withLock {
            verifyGeneration &+= 1
            axSurfaceLease = nil
            axExplicitlyBlockedKey = nil
            inFlightVerifyKey = nil
        }
        lock.withLock {
            self.stream = newStream
            self._displayID = display.displayID
            self._displayBounds = display.frame
            self._captureOutputSize = (outW, outH)
            self._scFilterExcludedNotificationPIDs = excludedNotifPIDs
            self._paused = false
            self._privacyMasked = false
            self._pacerResetEpoch &+= 1
        }
        do {
            try Task.checkCancellation()
            try await newStream.startCapture()
            if Task.isCancelled {
                throw CancellationError()
            }
        } catch {
            lock.withLock {
                if self.stream === newStream {
                    self.stream = nil
                    self._scFilterExcludedNotificationPIDs.removeAll()
                }
            }
            try? newStream.removeStreamOutput(self, type: .screen)
            try? await newStream.stopCapture()
            throw error
        }
    }

    func setPaused(_ value: Bool) {
        lock.withLock {
            _paused = value
        }
        if value {
            notifyTransmission(false)
        }
    }

    static func makeBlackNV12PixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let w = max(2, width & ~1)
        let h = max(2, height & ~1)
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                  kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                  attrs as CFDictionary, &pb) == kCVReturnSuccess, let pb else {
            return nil
        }
        CVPixelBufferLockBaseAddress(pb, [])
        if let yPlane = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            memset(yPlane, 16, CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * CVPixelBufferGetHeightOfPlane(pb, 0))
        }
        if let uvPlane = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            memset(uvPlane, 128, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * CVPixelBufferGetHeightOfPlane(pb, 1))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        CVBufferSetAttachment(pb, Self.forceIDRAttachmentKey, kCFBooleanTrue, .shouldNotPropagate)
        return pb
    }

    static func extractLuma48x32(from pixelBuffer: CVPixelBuffer) -> [UInt8]? {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
           || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else {
            return nil
        }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard width > 0, height > 0, bytesPerRow >= width else { return nil }

        let cols = 48
        let rows = 32
        var sample = [UInt8](repeating: 0, count: cols * rows)
        for r in 0..<rows {
            let srcY = min(height - 1, (r * height + (height >> 1)) / rows)
            let rowPtr = yBase + srcY * bytesPerRow
            let dstRow = r * cols
            for c in 0..<cols {
                let srcX = min(width - 1, (c * width + (width >> 1)) / cols)
                sample[dstRow + c] = rowPtr[srcX]
            }
        }
        return sample
    }

    /// Push a single black NV12 frame to warm up VideoToolbox H.264 encoder immediately.
    func pushWarmupFrame(width: Int = 1280, height: Int = 720) {
        guard let pb = Self.makeBlackNV12PixelBuffer(width: width, height: height) else { return }
        let tsNs = (Self.hostNowNs() / 1_000) * 1_000
        encoderPolicy.requestKeyFrame()
        let rtcBuf = LKRTCCVPixelBuffer(pixelBuffer: pb)
        let frame = LKRTCVideoFrame(buffer: rtcBuf, rotation: ._0, timeStampNs: tsNs)
        delegate?.capturer(self, didCapture: frame)
    }

    /// True only if this frame was submitted locally. The media transport
    /// does not acknowledge model perception of an individual video frame.
    @discardableResult func pushCGImage(_ image: CGImage) -> Bool {
        guard let delegate,
              !lock.withLock({ _paused }),
              !privacyDeps.isScreenLocked(),
              !privacyDeps.isSecureInput(),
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
            : nowNsProvider()
        let width = CVPixelBufferGetWidth(pb)
        let height = CVPixelBufferGetHeight(pb)
        processCapturedPixelBufferOnCaptureQueue(pb, tsNs: tsNs, width: width, height: height)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        _ = error
        let stoppedActive = lock.withLock { () -> Bool in
            guard self.stream === stream else { return false }
            self.stream = nil
            return true
        }
        if stoppedActive {
            notifyTransmission(false)
        }
    }

    /// Synchronous, captureQueue-confined privacy gate + 3-rate pacer entry point.
    /// Exposed internally for deterministic headless unit tests without `SCStream`.
    func processPixelBufferForTesting(_ pb: CVPixelBuffer, tsNs: Int64? = nil) {
        let resolvedTs = tsNs ?? nowNsProvider()
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        captureQueue.sync {
            processCapturedPixelBufferOnCaptureQueue(pb, tsNs: resolvedTs, width: w, height: h)
        }
    }

    private func processCapturedPixelBufferOnCaptureQueue(_ pb: CVPixelBuffer, tsNs: Int64, width: Int, height: Int) {
        let nowNs = nowNsProvider()
        let ctrl = lock.withLock {
            (
                paused: _paused,
                watchLeaseActive: _watchLeaseActive,
                externalBurstUntilNs: _externalBurstUntilNs,
                pacerResetEpoch: _pacerResetEpoch,
                displayBounds: _displayBounds,
                privacyMasked: _privacyMasked,
                excludedNotificationPIDs: _scFilterExcludedNotificationPIDs
            )
        }
        if seenPacerResetEpoch != ctrl.pacerResetEpoch {
            seenPacerResetEpoch = ctrl.pacerResetEpoch
            pacer.markEnteredZeroHz()
        }

        if ctrl.paused {
            if hadUnmaskedRemoteFrame {
                pushBlackPrivacyFlushOnCaptureQueue(width: width, height: height, tsNs: tsNs)
            }
            pacer.markEnteredZeroHz()
            notifyTransmission(false)
            return
        }

        let externalBurstActive = nowNs < ctrl.externalBurstUntilNs
        let activeDemand = ctrl.watchLeaseActive || externalBurstActive

        // Zero-cost 0 Hz idle path when no watch lease or burst is active and remote has no unmasked frame.
        if !activeDemand && !hadUnmaskedRemoteFrame {
            pacer.markEnteredZeroHz()
            if lastReportedPacerMode != .idleZeroHz {
                lastReportedPacerMode = .idleZeroHz
                notifyPacerMode(.idleZeroHz)
            }
            notifyTransmission(false)
            return
        }

        let gateOutcome = evaluatePrivacyGateOnCaptureQueue(
            nowNs: nowNs,
            displayBounds: ctrl.displayBounds,
            wasMasked: ctrl.privacyMasked,
            excludedNotificationPIDs: ctrl.excludedNotificationPIDs
        )
        switch gateOutcome {
        case .blockNow:
            transitionToPrivacyBlockedOnCaptureQueue(width: width, height: height, tsNs: tsNs)
            return
        case .dropUnverified:
            // Fail-closed: drop Frame #0 immediately while async AX + Sweep verification completes.
            notifyTransmission(false)
            return
        case .allow(let blockedToSafe):
            if blockedToSafe {
                notifyPrivacyMasked(false)
            }
            let luma = activeDemand ? Self.extractLuma48x32(from: pb) : nil
            let decision = pacer.evaluate(
                nowNs: nowNs,
                luma48x32: luma,
                watchLeaseActive: ctrl.watchLeaseActive,
                externalBurstUntilNs: ctrl.externalBurstUntilNs
            )
            if lastReportedPacerMode != decision.mode {
                lastReportedPacerMode = decision.mode
                notifyPacerMode(decision.mode)
            }
            guard decision.shouldSubmit else {
                if decision.mode == .idleZeroHz {
                    notifyTransmission(false)
                }
                return
            }

            let submitTs = (max(tsNs, lastSubmittedTimestampNs + 1_000_000) / 1_000) * 1_000
            if blockedToSafe || decision.exitedZeroHz || decision.enteredBurst {
                encoderPolicy.requestKeyFrame()
            }
            let readyWaiters = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
                latestPtsNs = max(latestPtsNs, submitTs)
                var hit: [CheckedContinuation<Bool, Never>] = []
                fenceWaiters.removeAll { w in
                    if submitTs > w.afterNs { hit.append(w.cont); return true }
                    return false
                }
                return hit
            }
            for c in readyWaiters { c.resume(returning: true) }

            hadUnmaskedRemoteFrame = true
            lastSubmittedTimestampNs = submitTs
            notifyTransmission(true)
            let rtcBuffer = LKRTCCVPixelBuffer(pixelBuffer: pb)
            let videoFrame = LKRTCVideoFrame(buffer: rtcBuffer, rotation: ._0, timeStampNs: submitTs)
            delegate?.capturer(self, didCapture: videoFrame)
        }
    }

    private func evaluatePrivacyGateOnCaptureQueue(
        nowNs: Int64,
        displayBounds: CGRect,
        wasMasked: Bool,
        excludedNotificationPIDs: Set<pid_t>
    ) -> PrivacyGateOutcome {
        if privacyDeps.isScreenLocked() || privacyDeps.isSecureInput() {
            return .blockNow
        }

        // Run visible window sweep on every active frame (<= 10 Hz active, 0 Hz idle).
        guard privacyDeps.isDisplaySafe(ownPID, displayBounds, excludedNotificationPIDs) else {
            return .blockNow
        }

        let snap = privacyDeps.sequenceSnapshot()
        let key = SurfaceKey(
            pid: snap.frontmostPID,
            topologySeq: snap.windowTopologySeq,
            focusSeq: snap.focusSeq
        )

        let (lease, explicitlyBlocked) = leaseLock.withLock {
            (axSurfaceLease, axExplicitlyBlockedKey == key)
        }
        if explicitlyBlocked {
            return .blockNow
        }
        if let lease,
           lease.frontmostPID == key.pid,
           lease.topologySeq == key.topologySeq,
           lease.focusSeq == key.focusSeq,
           nowNs < lease.verifiedUntilNs {
            if (lease.verifiedUntilNs - nowNs) < 500_000_000 {
                scheduleAsyncSurfaceVerification(key: key, displayBounds: displayBounds)
            }
            return .allow(blockedToSafeTransition: wasMasked)
        }

        // Sequence changed (Cmd+Tab / window / focus change) or lease expired:
        // fail-closed immediately (drop Frame #0!) and verify asynchronously off captureQueue.
        scheduleAsyncSurfaceVerification(key: key, displayBounds: displayBounds)
        return .dropUnverified
    }

    private func scheduleAsyncSurfaceVerification(key: SurfaceKey, displayBounds: CGRect) {
        let gen: UInt64? = leaseLock.withLock {
            if inFlightVerifyKey == key { return nil }
            inFlightVerifyKey = key
            return verifyGeneration
        }
        guard let gen else { return }

        let ownPID = self.ownPID
        let deps = self.privacyDeps
        let nowProvider = self.nowNsProvider
        privacyVerifyQueue.async { [weak self] in
            guard let self else { return }
            defer {
                self.leaseLock.withLock {
                    if self.inFlightVerifyKey == key {
                        self.inFlightVerifyKey = nil
                    }
                }
            }
            let excludedNotifPIDs = self.lock.withLock { self._scFilterExcludedNotificationPIDs }
            let unlocked = !deps.isScreenLocked() && !deps.isSecureInput()
            let sweepOK = unlocked && deps.isDisplaySafe(ownPID, displayBounds, excludedNotifPIDs)
            let axOutcome: AXSurfaceCheckOutcome
            if !sweepOK {
                axOutcome = .blocked
            } else {
                let targetPID: pid_t = (key.pid == ownPID)
                    ? deps.topmostNonOwnWindowPID(ownPID, displayBounds)
                    : key.pid
                if targetPID > 0 && targetPID != ownPID {
                    LiveSurfaceMonitor.shared.startObserving(pid: targetPID)
                }
                if targetPID <= 0 {
                    axOutcome = TurboPrivacyPolicy.isRuntimeUnrestricted
                        ? deps.checkAXSurface(targetPID, key.pid, displayBounds)
                        : .blocked
                } else {
                    axOutcome = deps.checkAXSurface(targetPID, key.pid, displayBounds)
                }
            }

            let postSnap = deps.sequenceSnapshot()
            let postKey = SurfaceKey(
                pid: postSnap.frontmostPID,
                topologySeq: postSnap.windowTopologySeq,
                focusSeq: postSnap.focusSeq
            )
            guard postKey == key else {
                // Surface moved again during verification; leave unverified so next frame triggers fresh check.
                return
            }
            let verifiedAt = nowProvider()
            let (generationMatched, axOK, latchedBlock) = self.leaseLock.withLock { () -> (Bool, Bool, Bool) in
                guard self.verifyGeneration == gen else { return (false, false, false) }
                switch axOutcome {
                case .clear:
                    self.axExplicitlyBlockedKey = nil
                    self.axSurfaceLease = VerifiedAXSurfaceLease(
                        frontmostPID: key.pid,
                        topologySeq: key.topologySeq,
                        focusSeq: key.focusSeq,
                        verifiedUntilNs: verifiedAt + Self.axLeaseTTLNs
                    )
                    return (true, true, false)
                case .blocked:
                    self.axSurfaceLease = nil
                    self.axExplicitlyBlockedKey = key
                    return (true, false, true)
                case .transient:
                    self.axSurfaceLease = nil
                    if self.axExplicitlyBlockedKey == key {
                        self.axExplicitlyBlockedKey = nil
                    }
                    return (true, false, false)
                }
            }
            if generationMatched && !axOK {
                let outputSize = self.lock.withLock { self._captureOutputSize }
                self.captureQueue.async { [weak self] in
                    guard let self else { return }
                    let stillValid = self.leaseLock.withLock {
                        self.verifyGeneration == gen
                            && (latchedBlock ? self.axExplicitlyBlockedKey == key : self.axSurfaceLease == nil)
                    }
                    guard stillValid else { return }
                    let curSnap = deps.sequenceSnapshot()
                    let curKey = SurfaceKey(
                        pid: curSnap.frontmostPID,
                        topologySeq: curSnap.windowTopologySeq,
                        focusSeq: curSnap.focusSeq
                    )
                    guard curKey == key else { return }
                    let w = self.cachedBlackBuffer?.width ?? outputSize.width
                    let h = self.cachedBlackBuffer?.height ?? outputSize.height
                    self.transitionToPrivacyBlockedOnCaptureQueue(width: w, height: h, tsNs: nowProvider())
                }
            }
        }
    }

    private func transitionToPrivacyBlockedOnCaptureQueue(width: Int, height: Int, tsNs: Int64) {
        if hadUnmaskedRemoteFrame {
            pushBlackPrivacyFlushOnCaptureQueue(width: width, height: height, tsNs: tsNs)
        }
        pacer.markEnteredZeroHz()
        if lastReportedPacerMode != .idleZeroHz {
            lastReportedPacerMode = .idleZeroHz
            notifyPacerMode(.idleZeroHz)
        }
        notifyPrivacyMasked(true)
        notifyTransmission(false)
    }

    private func pushBlackPrivacyFlushOnCaptureQueue(width: Int, height: Int, tsNs: Int64) {
        let evenW = max(2, width & ~1)
        let evenH = max(2, height & ~1)
        let blackPB: CVPixelBuffer?
        if let cached = cachedBlackBuffer, cached.width == evenW, cached.height == evenH {
            blackPB = cached.buffer
        } else if let created = Self.makeBlackNV12PixelBuffer(width: evenW, height: evenH) {
            cachedBlackBuffer = (evenW, evenH, created)
            blackPB = created
        } else {
            blackPB = nil
        }
        hadUnmaskedRemoteFrame = false
        guard let blackPB else { return }
        let flushTs = (max(tsNs, lastSubmittedTimestampNs + 105_000_000) / 1_000) * 1_000
        lastSubmittedTimestampNs = flushTs
        encoderPolicy.requestKeyFrame(count: 2)
        let rtcBuffer = LKRTCCVPixelBuffer(pixelBuffer: blackPB)
        let blackFrame = LKRTCVideoFrame(buffer: rtcBuffer, rotation: ._0, timeStampNs: flushTs)
        delegate?.capturer(self, didCapture: blackFrame)
    }

    func stop() async {
        let (oldStream, waiters) = lock.withLock { () -> (SCStream?, [CheckedContinuation<Bool, Never>]) in
            let s = stream
            stream = nil
            _scFilterExcludedNotificationPIDs.removeAll()
            _privacyMasked = false
            _watchLeaseActive = false
            _externalBurstUntilNs = 0
            _pacerResetEpoch &+= 1
            let w = fenceWaiters.map(\.cont)
            fenceWaiters.removeAll()
            return (s, w)
        }
        leaseLock.withLock {
            verifyGeneration &+= 1
            axSurfaceLease = nil
            axExplicitlyBlockedKey = nil
            inFlightVerifyKey = nil
        }
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.pacer.reset()
            self.hadUnmaskedRemoteFrame = false
            self.lastReportedPacerMode = .idleZeroHz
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
    let dialect: LiveWireDialect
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
    private var sessionStarted = false
    private var inputVision: Bool?
    private var registeredFunctions: Set<String>?
    var declaredInputVision: Bool? { lock.withLock { inputVision } }
    var acknowledgedTools: Set<String>? { lock.withLock { registeredFunctions } }
    private var sessionCreatedWaiters = [CheckedContinuation<Bool, Never>]()
    private var sessionStartedWaiters = [CheckedContinuation<Result<Void, Error>, Never>]()
    private var sessionStartFailure: Error?
    private var sessionUpdateWaiter: CheckedContinuation<Void, Error>?
    private var activeOpenAITranscriptItemID: String = ""
    private var activeOpenAITranscriptBuffer: String = ""
    private var closed = false
    private var _lastInboundEventAt: Date?
    private var _sessionID: String = ""
    var sessionID: String { lock.withLock { _sessionID } }
    private(set) var lastOfferSDP: String = ""
    private(set) var lastAnswerSDP: String = ""

    let events: AsyncStream<[String: Any]>
    private let eventsCont: AsyncStream<[String: Any]>.Continuation
    private let postAECTapOwnerID = UUID()
    private var _onPostAECMicPCM: ((UnsafeBufferPointer<Float>, Double) -> Void)?
    /// Optional post-AEC mono float PCM callback (`480`-sample chunks drained on a `.userInteractive` queue).
    var onPostAECMicPCM: ((UnsafeBufferPointer<Float>, Double) -> Void)? {
        get { lock.withLock { _onPostAECMicPCM } }
        set {
            let isClosed = lock.withLock { () -> Bool in
                guard !closed else {
                    _onPostAECMicPCM = nil
                    return true
                }
                _onPostAECMicPCM = newValue
                return false
            }
            if !isClosed {
                if let newValue {
                    WebRTCFactory.postAECAudioTap.setCallback(newValue, ownerID: postAECTapOwnerID)
                    if lock.withLock({ closed }) {
                        WebRTCFactory.postAECAudioTap.clearCallback(ifOwner: postAECTapOwnerID)
                    }
                } else {
                    WebRTCFactory.postAECAudioTap.clearCallback(ifOwner: postAECTapOwnerID)
                }
            }
        }
    }
    private var _onConnectionState: ((LKRTCPeerConnectionState) -> Void)?
    var onConnectionState: ((LKRTCPeerConnectionState) -> Void)? {
        get { lock.withLock { _onConnectionState } }
        set { lock.withLock { _onConnectionState = newValue } }
    }
    var onVideoTransmissionChanged: (@MainActor (Bool) -> Void)? {
        get { capturer.onVideoTransmissionChanged }
        set { capturer.onVideoTransmissionChanged = newValue }
    }
    var onPrivacyMaskChanged: (@MainActor (Bool) -> Void)? {
        get { capturer.onPrivacyMaskChanged }
        set { capturer.onPrivacyMaskChanged = newValue }
    }
    var onPacerModeChanged: (@MainActor (AdaptiveVideoPacer.Mode) -> Void)? {
        get { capturer.onPacerModeChanged }
        set { capturer.onPacerModeChanged = newValue }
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
         dialect: LiveWireDialect? = nil,
         videoDirection: LKRTCRtpTransceiverDirection = .sendOnly,
         maxBitrateBps: Int = 6_000_000, maxFps: Int = 10) throws {
        self.endpoint = endpoint
        self.model = model.trimmed
        let resolvedDialect = dialect ?? LiveWireDialect.infer(baseURL: endpoint, model: self.model)
        self.dialect = resolvedDialect
        if resolvedDialect == .openaiLiveV1 {
            if let rawOverride = realtimeURLOverride?.trimmed, !rawOverride.isEmpty {
                let valid = try Endpoint.validateRealtimeOverride(rawOverride)
                guard var comps = URLComponents(string: valid) else {
                    throw DiveError("OpenAI Live 信令服务地址无效。")
                }
                if comps.scheme == "wss" { comps.scheme = "https" }
                else if comps.scheme == "ws" { comps.scheme = "http" }
                guard let url = comps.url else { throw DiveError("OpenAI Live 信令服务地址无效。") }
                self.signalingURL = url
            } else {
                self.signalingURL = try LiveWireDialect.resolveOpenAILiveHTTPURL(baseURL: endpoint)
            }
        } else {
            self.signalingURL = try Endpoint.webrtcURL(baseURL: endpoint, model: self.model, override: realtimeURLOverride)
        }

        let pipe = AsyncStream<[String: Any]>.makeStream(bufferingPolicy: .unbounded)
        self.events = pipe.stream
        self.eventsCont = pipe.continuation

        let factory = WebRTCFactory.shared
        let config = LKRTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.continualGatheringPolicy = .gatherOnce
        // Server handles NAT traversal server-side; omitting external Google STUN avoids 2.8s timeouts in CN.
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
                enc.maxFramerate = NSNumber(value: resolvedDialect == .openaiLiveV1 ? max(maxFps, 30) : maxFps)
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

    func connect(apiKey: String) async throws {
        try await connect(apiKey: apiKey, openAISession: nil)
    }

    /// Perform full non-trickle ICE + SDP Offer/Answer exchange (`application/sdp` for legacy Realtime,
    /// `POST /v1/live/sessions` JSON for `.openaiLiveV1`) and wait for DataChannel open (+ `session.started` for OpenAI Live V1).
    func connect(apiKey: String, openAISession: [String: Any]?) async throws {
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

        let answerSDP: String
        switch dialect {
        case .legacyRealtime:
            answerSDP = try await CallSdpExchangeClient.exchange(
                offerSDP: finalOfferSDP,
                url: signalingURL,
                apiKey: apiKey
            )
        case .openaiLiveV1:
            let validKey = try LiveWireDialect.validateOpenAIAPIKey(
                apiKey,
                isChatGPTSubscription: false,
                endpoint: endpoint
            )
            let sessionPayload = openAISession ?? LiveWireDialect.buildOpenAILiveSessionPayload(
                model: model,
                includeAudioFormat: false
            )
            let result = try await CallSdpExchangeClient.exchangeOpenAILive(
                offerSDP: finalOfferSDP,
                url: signalingURL,
                apiKey: validKey,
                session: sessionPayload
            )
            if !result.sessionID.isEmpty {
                lock.withLock { _sessionID = result.sessionID }
            }
            answerSDP = result.answerSDP
        }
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
        if dialect == .openaiLiveV1 {
            try await awaitSessionStarted(timeoutMs: 5000)
        }
        lock.withLock {
            if _lastInboundEventAt == nil { _lastInboundEventAt = Date() }
        }
    }

    /// Wait for server's `session.started` event (OpenAI Live V1).
    func awaitSessionStarted(timeoutMs: Int = 5000) async throws {
        try Task.checkCancellation()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            guard !Task.isCancelled else { return }
            self?.finishSessionStartedWaiters(.failure(DiveError("OpenAI Live WebRTC 等待 session.started 超时。")))
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            let result = await withCheckedContinuation { (cont: CheckedContinuation<Result<Void, Error>, Never>) in
                let immediate: Result<Void, Error>? = lock.withLock {
                    if Task.isCancelled || closed { return .failure(CancellationError()) }
                    if sessionStarted { return .success(()) }
                    if let failure = sessionStartFailure { return .failure(failure) }
                    sessionStartedWaiters.append(cont)
                    return nil
                }
                if let immediate { cont.resume(returning: immediate) }
            }
            try result.get()
        } onCancel: { [weak self] in
            self?.finishSessionStartedWaiters(.failure(CancellationError()))
        }
    }

    /// Wait for server's `session.created` event (legacy Realtime) or `session.started` (OpenAI Live V1).
    func awaitSessionCreated(timeoutMs: Int = 5000) async -> Bool {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            self?.finishSessionCreatedWaiters(false)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { cont in
            let immediate: Bool? = lock.withLock {
                if closed { return false }
                if sessionCreated || sessionStarted { return true }
                sessionCreatedWaiters.append(cont)
                return nil
            }
            if let immediate { cont.resume(returning: immediate) }
        }
    }

    /// Send `session.update` and await server `session.updated` acknowledgement (throws on server `error`).
    func updateSessionAndAwaitAck(_ sessionConfig: [String: Any], timeoutMs: Int = 6000) async throws {
        if dialect == .openaiLiveV1 {
            try await awaitSessionStarted(timeoutMs: timeoutMs)
            return
        }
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

    func sendThinkingAppend(delegationID: String, content: String) throws {
        guard dialect == .openaiLiveV1 else {
            throw DiveError("session.thinking.append 仅支持 OpenAI Live v1 协议。")
        }
        let cleanID = delegationID.trimmed
        guard !cleanID.isEmpty else {
            throw DiveError("delegation_id 不能为空。")
        }
        try sendEvent([
            "type": LiveWireDialect.OpenAILiveEventType.thinkingAppend,
            "delegation_id": cleanID,
            "content": content
        ])
    }

    func sendCommentaryAppend(delegationID: String, content: String) throws {
        guard dialect == .openaiLiveV1 else {
            throw DiveError("session.commentary.append 仅支持 OpenAI Live v1 协议。")
        }
        let cleanID = delegationID.trimmed
        guard !cleanID.isEmpty else {
            throw DiveError("delegation_id 不能为空。")
        }
        try sendEvent([
            "type": LiveWireDialect.OpenAILiveEventType.commentaryAppend,
            "delegation_id": cleanID,
            "content": content
        ])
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

    private func finishSessionStartedWaiters(_ result: Result<Void, Error>) {
        let (startedW, createdW) = lock.withLock {
            () -> ([CheckedContinuation<Result<Void, Error>, Never>], [CheckedContinuation<Bool, Never>]) in
            switch result {
            case .success:
                sessionStarted = true
                sessionCreated = true
                sessionStartFailure = nil
            case .failure(let err):
                if !sessionStarted, !(err is CancellationError), sessionStartFailure == nil {
                    sessionStartFailure = err
                }
            }
            let sw = sessionStartedWaiters
            sessionStartedWaiters.removeAll()
            let cw: [CheckedContinuation<Bool, Never>]
            if case .success = result {
                cw = sessionCreatedWaiters
                sessionCreatedWaiters.removeAll()
            } else {
                cw = []
            }
            return (sw, cw)
        }
        for w in startedW { w.resume(returning: result) }
        for w in createdW { w.resume(returning: true) }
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

    @discardableResult
    func sendCancelBestEffort(eventID: String = "cancel_\(UUID().uuidString.lowercased())") -> String {
        let trimmed = eventID.trimmed
        let resolvedEventID = trimmed.isEmpty ? "cancel_\(UUID().uuidString.lowercased())" : trimmed
        guard dialect != .openaiLiveV1, dataChannel.readyState == .open else { return resolvedEventID }
        let payload: [String: Any] = ["type": "response.cancel", "event_id": resolvedEventID]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]) {
            _ = dataChannel.sendData(LKRTCDataBuffer(data: data, isBinary: false))
        }
        return resolvedEventID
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
        let (iceW, dcW, createdW, startedW, updW, serverDC) = lock.withLock {
            () -> (
                [CheckedContinuation<Void, Never>],
                [CheckedContinuation<Bool, Never>],
                [CheckedContinuation<Bool, Never>],
                [CheckedContinuation<Result<Void, Error>, Never>],
                CheckedContinuation<Void, Error>?,
                LKRTCDataChannel?
            ) in
            guard !closed else { return ([], [], [], [], nil, nil) }
            closed = true
            _onPostAECMicPCM = nil
            let iw = iceGatheringWaiters; iceGatheringWaiters.removeAll()
            let dw = dcOpenWaiters; dcOpenWaiters.removeAll()
            let cw = sessionCreatedWaiters; sessionCreatedWaiters.removeAll()
            let sw = sessionStartedWaiters; sessionStartedWaiters.removeAll()
            let uw = sessionUpdateWaiter; sessionUpdateWaiter = nil
            let sdc = serverDataChannel; serverDataChannel = nil
            return (iw, dw, cw, sw, uw, sdc)
        }
        capturer.notifyStopped()
        WebRTCFactory.postAECAudioTap.clearCallback(ifOwner: postAECTapOwnerID)
        for w in iceW { w.resume() }
        for w in dcW { w.resume(returning: false) }
        for w in createdW { w.resume(returning: false) }
        for w in startedW { w.resume(returning: .failure(CancellationError())) }
        updW?.resume(throwing: CancellationError())
        localAudioTrack.isEnabled = false
        localVideoTrack.isEnabled = false
        dataChannel.delegate = nil
        dataChannel.close()
        serverDC?.delegate = nil
        serverDC?.close()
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
        let accepted = lock.withLock { () -> Bool in
            guard !closed else { return false }
            serverDataChannel = dataChannel
            return true
        }
        if accepted {
            dataChannel.delegate = self
        } else {
            dataChannel.close()
        }
    }
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd rtpReceiver: LKRTCRtpReceiver, streams mediaStreams: [LKRTCMediaStream]) {
        if let audio = rtpReceiver.track as? LKRTCAudioTrack {
            lock.withLock { remoteAudioTrack = audio }
        }
    }
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange newState: LKRTCPeerConnectionState) {
        let cb = lock.withLock { _onConnectionState }
        cb?(newState)
        if newState == .failed || newState == .closed {
            let err = DiveError("WebRTC 连接已关闭。")
            capturer.notifyStopped()
            finishDCOpenWaiters(false)
            finishSessionStartedWaiters(.failure(err))
            finishSessionCreatedWaiters(false)
            resolveSessionUpdate(.failure(err))
            eventsCont.finish()
        }
    }

    // MARK: - LKRTCDataChannelDelegate

    func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) {
        if dataChannel === self.dataChannel {
            if dataChannel.readyState == .open {
                finishDCOpenWaiters(true)
            } else if dataChannel.readyState == .closed {
                let err = DiveError("WebRTC 数据通道已关闭。")
                finishDCOpenWaiters(false)
                finishSessionStartedWaiters(.failure(err))
                finishSessionCreatedWaiters(false)
                resolveSessionUpdate(.failure(err))
                eventsCont.finish()
            }
        }
    }

    func dataChannel(_ dataChannel: LKRTCDataChannel, didReceiveMessageWith buffer: LKRTCDataBuffer) {
        guard let obj = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any] else { return }
        handleInboundDataChannelJSON(obj)
    }

    /// Processes an inbound `"oai-events"` DataChannel JSON dictionary directly on the callback thread.
    /// Exposed internally for deterministic headless testing.
    func handleInboundDataChannelJSON(_ obj: [String: Any]) {
        lock.withLock { _lastInboundEventAt = Date() }
        let type = obj["type"] as? String ?? ""
        if dialect == .openaiLiveV1 {
            switch type {
            case LiveWireDialect.OpenAILiveEventType.sessionStarted:
                if let sess = obj["session"] as? [String: Any] {
                    lock.withLock {
                        if let id = sess["id"] as? String, !id.isEmpty { _sessionID = id }
                        if let declared = WebRTCRoute.declaredVision(sess) { inputVision = declared }
                    }
                } else if let sid = obj["session_id"] as? String, !sid.isEmpty {
                    lock.withLock { _sessionID = sid }
                }
                finishSessionStartedWaiters(.success(()))
            case LiveWireDialect.OpenAILiveEventType.inputSpeechStarted,
                 "input_audio_buffer.speech_started",
                 "session.user_speech.started",
                 "session.speech.started":
                RealtimeInterruptBus.shared.signalVoiceInterrupt()
                capturer.triggerBurst(reason: .speechOnset, durationMs: 1000)
                lock.withLock {
                    activeOpenAITranscriptItemID = ""
                    activeOpenAITranscriptBuffer = ""
                }
            case LiveWireDialect.OpenAILiveEventType.inputTranscriptDelta:
                let rawDelta = (obj["delta"] as? String)
                    ?? (obj["text"] as? String)
                    ?? (obj["transcript"] as? String)
                    ?? ""
                let itemID = (obj["item_id"] as? String)?.trimmed ?? ""
                let isFinal = (obj["is_final"] as? Bool) ?? (obj["final"] as? Bool) ?? false
                let (isOnset, accumulated): (Bool, String) = lock.withLock {
                    let onset: Bool
                    if !itemID.isEmpty && itemID != activeOpenAITranscriptItemID {
                        activeOpenAITranscriptItemID = itemID
                        activeOpenAITranscriptBuffer = rawDelta
                        onset = !rawDelta.trimmed.isEmpty
                    } else {
                        let wasEmpty = activeOpenAITranscriptBuffer.trimmed.isEmpty
                        activeOpenAITranscriptBuffer += rawDelta
                        let nowNonEmpty = !activeOpenAITranscriptBuffer.trimmed.isEmpty
                        onset = wasEmpty && nowNonEmpty
                    }
                    if activeOpenAITranscriptBuffer.count > 4000 {
                        activeOpenAITranscriptBuffer = String(activeOpenAITranscriptBuffer.suffix(1000))
                    }
                    let acc = activeOpenAITranscriptBuffer
                    if isFinal {
                        activeOpenAITranscriptItemID = ""
                        activeOpenAITranscriptBuffer = ""
                    }
                    return (onset, acc)
                }
                let trimmedAcc = accumulated.trimmed
                let hasStopIntent = !trimmedAcc.isEmpty && (
                    SpeechBargeIn.isStop(trimmedAcc, partial: !isFinal)
                    || SpeechBargeIn.splitStop(trimmedAcc, partial: !isFinal) != nil
                )
                if isOnset || hasStopIntent {
                    RealtimeInterruptBus.shared.signalVoiceInterrupt()
                }
                if isOnset {
                    capturer.triggerBurst(reason: .speechOnset, durationMs: 1000)
                }
            case LiveWireDialect.OpenAILiveEventType.inputTranscriptDone,
                 "session.input_transcript.completed",
                 LiveWireDialect.OpenAILiveEventType.inputSpeechStopped,
                 "input_audio_buffer.speech_stopped",
                 "session.user_speech.stopped",
                 "session.speech.stopped",
                 "session.input_audio.committed":
                let finalText = ((obj["transcript"] as? String) ?? (obj["text"] as? String) ?? "").trimmed
                if !finalText.isEmpty && (
                    SpeechBargeIn.isStop(finalText, partial: false)
                    || SpeechBargeIn.splitStop(finalText, partial: false) != nil
                ) {
                    RealtimeInterruptBus.shared.signalVoiceInterrupt()
                }
                lock.withLock {
                    activeOpenAITranscriptItemID = ""
                    activeOpenAITranscriptBuffer = ""
                }
            case LiveWireDialect.OpenAILiveEventType.delegationCreated:
                lock.withLock {
                    activeOpenAITranscriptItemID = ""
                    activeOpenAITranscriptBuffer = ""
                }
            case LiveWireDialect.OpenAILiveEventType.error, "session.error":
                let msg = (obj["error"] as? [String: Any])?["message"] as? String
                    ?? (obj["message"] as? String)
                    ?? "OpenAI Live 会话错误"
                finishSessionStartedWaiters(.failure(DiveError("OpenAI Live 会话错误：\(String(msg.redacted.compact.prefix(120)))")))
            default:
                break
            }
            eventsCont.yield(obj)
            return
        }

        if type == "session.created" {
            if let sess = obj["session"] as? [String: Any] {
                lock.withLock {
                    _sessionID = sess["id"] as? String ?? ""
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

/// Live OpenAI Live V1 (`gpt-live-1.2`) diagnostic probe for verifying `POST /v1/live/sessions`
/// WebRTC SDP/DataChannel handshakes and `wss://api.openai.com/v1/live/sessions` WebSocket handshakes.
enum OpenAILiveProbe {
    private static func logLine(_ s: String) {
        print(s)
        fflush(stdout)
    }

    static func verifyWebRTCHandshake(
        endpoint: String = "https://api.openai.com/v1",
        apiKey: String,
        model: String = "gpt-live-1.2",
        guideMode: Bool = false
    ) async throws -> (connectMs: Int, sessionID: String, framesEncoded: Int) {
        _ = guideMode
        let t0 = Date()
        let peer = try SkydiveWebRTCPeer(
            endpoint: endpoint,
            model: model,
            dialect: .openaiLiveV1,
            videoDirection: .sendOnly,
            maxBitrateBps: 6_000_000,
            maxFps: 10
        )
        defer { peer.close() }
        let payload = LiveWireDialect.buildOpenAILiveSessionPayload(
            model: model,
            includeAudioFormat: false
        )
        try await peer.connect(apiKey: apiKey, openAISession: payload)
        let videoRejected = peer.lastAnswerSDP.contains("\nm=video 0 ") || peer.lastAnswerSDP.contains("\r\nm=video 0 ")
        guard !videoRejected else {
            throw DiveError("OpenAI Live WebRTC 服务端拒绝了 H.264 视频轨。")
        }
        let sample = try Practice(focused: true, draft: "Live 1.2 探针测试").render(includeAX: false)
        for _ in 0..<5 {
            peer.capturer.pushCGImage(sample.picture.image)
            try await Task.sleep(for: .milliseconds(90))
        }
        let stats = await peer.pollStats()
        guard stats.videoFramesEncoded >= 1 else {
            throw DiveError("OpenAI Live WebRTC H.264 视频编码器未产出画面帧。")
        }
        return (Int(Date().timeIntervalSince(t0) * 1000), peer.sessionID, stats.videoFramesEncoded)
    }

    static func verifyWebSocketHandshake(
        endpoint: String = "https://api.openai.com/v1",
        apiKey: String,
        model: String = "gpt-live-1.2"
    ) async throws -> (connectMs: Int, sessionID: String) {
        let t0 = Date()
        let wsPeer = DuplexOmniWSPeer(
            endpoint: endpoint,
            model: model,
            dialect: .openaiLiveV1
        )
        defer { wsPeer.close() }
        try await wsPeer.connect(apiKey: apiKey)
        return (Int(Date().timeIntervalSince(t0) * 1000), wsPeer.sessionID)
    }

    @MainActor
    static func run(modelArg: String?) async {
        let log: @Sendable (String) -> Void = { Self.logLine($0) }
        do {
            let files = try LocalFiles()
            let prefs = try files.read()
            if prefs.activeProvider.isChatGPTSubscription && !prefs.usesCustomWebRTCSpeech {
                log("OPENAI LIVE PROBE SKIP: gpt-live-1.2 仅支持 API Key（按分钟计费），不支持 ChatGPT 订阅凭据。")
                return
            }
            let endpoint = prefs.effectiveWebRTCEndpoint.trimmed.isEmpty
                ? "https://api.openai.com/v1"
                : prefs.effectiveWebRTCEndpoint
            let key = try Vault.speechKey(
                for: endpoint,
                allowSharedLLMFallback: prefs.allowsSharedSpeechKeyFallback
            )
            let model = (modelArg?.trimmed.isEmpty == false ? modelArg!.trimmed : "gpt-live-1.2")
            let httpURL = try LiveWireDialect.resolveOpenAILiveHTTPURL(baseURL: endpoint)
            let wsURL = try LiveWireDialect.resolveOpenAILiveWSURL(baseURL: endpoint)
            log("=== OpenAI Live V1 Probe (\(model)) ===")
            log("HTTP: \(httpURL.absoluteString) | WS: \(wsURL.absoluteString)")

            let rtc = try await verifyWebRTCHandshake(endpoint: endpoint, apiKey: key, model: model)
            log("[Probe 1] WebRTC POST /v1/live/sessions OK: \(rtc.connectMs)ms session=\(rtc.sessionID) framesEncoded=\(rtc.framesEncoded)")

            let ws = try await verifyWebSocketHandshake(endpoint: endpoint, apiKey: key, model: model)
            log("[Probe 2] WebSocket wss://.../v1/live/sessions OK: \(ws.connectMs)ms session=\(ws.sessionID)")
            log("OPENAI LIVE PROBE PASS")
        } catch {
            log("OPENAI LIVE PROBE ERROR: \(error.localizedDescription.redacted)")
            exit(1)
        }
    }
}
