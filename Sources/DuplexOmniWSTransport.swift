import AVFoundation
import CoreGraphics
import Foundation

/// Full-duplex DashScope Realtime WebSocket transport (`wss://{host}/api-ws/v1/realtime?model=...`).
/// Serves as Channel 1 drop-in peer alongside `SkydiveWebRTCPeer`:
/// - Identical `events: AsyncStream<[String: Any]>` contract for `LiveTurnRouter`
/// - Passive `AVAudioEngine` + `PCM16Encoder` 16 kHz PCM16 capture (never enables VoiceProcessingIO,
///   preserving AirPods / Bluetooth A2DP stereo fidelity; `modalities: ["text"]` has zero self-echo)
/// - Serialized FIFO send queue preventing concurrent audio/image/control writes on WebSocket
/// - Strict Audio-Before-Image invariant (never emits `input_image_buffer.append` while `audioFramesSent == 0`)
/// - Adaptive image compression via `BailianRealtimeSocket.encodeFrame(..., maxRawBytes: retryMaxRawImageBytes)`
///   (`<= 120 KB` raw / `<= 160 KB` wire, zero silent oversize drops)
/// - Idle-only rollover (`shouldRolloverWhenIdle` / `rolloverIfIdle`) that never breaks active speech or replies
final class DuplexOmniWSPeer: @unchecked Sendable {
    typealias SocketFactory = @Sendable (
        _ endpoint: String,
        _ apiKey: String,
        _ model: String,
        _ realtimeURLOverride: String?
    ) throws -> any RealtimePlannerSocket

    /// 40 ms @ 16 kHz mono PCM16 = 1,280 bytes (640 samples * 2 bytes/sample).
    static let pcmChunkBytes = 1280
    private static let silent40msPCM16Base64 = Data(count: pcmChunkBytes).base64EncodedString()
    private static let maxQueuedAudioChunks = 64
    private static let maxQueuedImages = 4
    private static let steadyReceiveTimeoutSec: Double = 120

    private final class OutboundEnvelope: @unchecked Sendable {
        enum Kind { case control, audio, image }
        let kind: Kind
        let generation: UInt64
        let payload: [String: Any]

        init(kind: Kind, generation: UInt64, payload: [String: Any]) {
            self.kind = kind
            self.generation = generation
            self.payload = payload
        }
    }

    private final class PCMChunker: @unchecked Sendable {
        private var buffer = Data()

        func append(_ data: Data) -> [Data] {
            guard !data.isEmpty else { return [] }
            buffer.append(data)
            var chunks = [Data]()
            while buffer.count >= DuplexOmniWSPeer.pcmChunkBytes {
                chunks.append(Data(buffer.prefix(DuplexOmniWSPeer.pcmChunkBytes)))
                buffer.removeFirst(DuplexOmniWSPeer.pcmChunkBytes)
            }
            return chunks
        }

        func reset() {
            buffer.removeAll(keepingCapacity: false)
        }
    }

    let endpoint: String
    let model: String
    let realtimeURLOverride: String?

    private let audioInputGuard: AudioInputGuard
    private let socketFactory: SocketFactory
    private let lock = NSLock()

    private var activeSocket: (any RealtimePlannerSocket)?
    private var rollingCandidate: (any RealtimePlannerSocket)?
    private var socketGeneration: UInt64 = 0
    private var connected = false
    private var closed = false
    private var _isRollingOver = false

    private var _sessionID = ""
    private var _declaredInputVision: Bool?
    private var _acknowledgedTools: Set<String>?
    private var _sessionCreated = false
    private var sessionCreatedWaiters = [UUID: CheckedContinuation<Result<Void, Error>, Never>]()
    private var sessionUpdateWaiter: (id: UUID, cont: CheckedContinuation<Void, Error>)?

    private var _micEnabled = false
    private var _micAudioLevel: Double = 0
    private var _audioFramesSent = 0
    private var _audioFrameQueued = false

    private var _completedTurnCount = 0
    private var _isSpeechOpen = false
    private var _isResponseInFlight = false
    private var _lastInboundEventAt: Date?

    private var controlQueue = [OutboundEnvelope]()
    private var mediaQueue = [OutboundEnvelope]()
    private var inFlightImageGeneration: UInt64?
    private var pendingFrameWaiters = [UUID: CheckedContinuation<Bool, Never>]()
    private var senderTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var sendSignalCont: AsyncStream<Void>.Continuation?

    private var audioEngine: AVAudioEngine?
    private var audioTapInstalled = false
    private let pcmChunker = PCMChunker()
    private var localOnsetTracker = LocalPCMOnsetTracker()

    let events: AsyncStream<[String: Any]>
    private let eventsCont: AsyncStream<[String: Any]>.Continuation
    private var _onConnectionState: (@Sendable (Bool) -> Void)?
    private var _onLocalAcousticOnset: (@Sendable (UInt64) -> Void)?

    var onConnectionState: (@Sendable (Bool) -> Void)? {
        get { lock.withLock { _onConnectionState } }
        set { lock.withLock { _onConnectionState = newValue } }
    }

    var onLocalAcousticOnset: (@Sendable (UInt64) -> Void)? {
        get { lock.withLock { _onLocalAcousticOnset } }
        set { lock.withLock { _onLocalAcousticOnset = newValue } }
    }

    var micAudioLevel: Double {
        lock.withLock { _micAudioLevel }
    }

    var isHealthy: Bool {
        lock.withLock { !closed && connected && activeSocket != nil }
    }

    var sessionID: String {
        lock.withLock { _sessionID }
    }

    var declaredInputVision: Bool? {
        lock.withLock { _declaredInputVision }
    }

    var acknowledgedTools: Set<String>? {
        lock.withLock { _acknowledgedTools }
    }

    var audioFramesSent: Int {
        lock.withLock { _audioFramesSent }
    }

    var completedTurnCount: Int {
        lock.withLock { _completedTurnCount }
    }

    var isSpeechOpen: Bool {
        lock.withLock { _isSpeechOpen }
    }

    var isResponseInFlight: Bool {
        lock.withLock { _isResponseInFlight }
    }

    var lastInboundEventAt: Date? {
        lock.withLock { _lastInboundEventAt }
    }

    var isRollingOver: Bool {
        lock.withLock { _isRollingOver }
    }

    init(
        endpoint: String,
        model: String,
        realtimeURLOverride: String? = nil,
        audioInputGuard: AudioInputGuard = .shared,
        socketFactory: @escaping SocketFactory = { endpoint, apiKey, model, override in
            try BailianRealtimeSocket(
                endpoint: endpoint,
                key: apiKey,
                model: model,
                realtimeURLOverride: override
            )
        }
    ) {
        self.endpoint = endpoint
        self.model = model.trimmed
        self.realtimeURLOverride = realtimeURLOverride
        self.audioInputGuard = audioInputGuard
        self.socketFactory = socketFactory

        let pipe = AsyncStream<[String: Any]>.makeStream(bufferingPolicy: .unbounded)
        self.events = pipe.stream
        self.eventsCont = pipe.continuation
    }

    deinit {
        close()
    }

    // MARK: - Handshake & Session Configuration

    static func prepareSessionConfig(_ config: [String: Any]) -> [String: Any] {
        var prepared = config
        if prepared["input_audio_format"] == nil {
            prepared["input_audio_format"] = "pcm16"
        }
        return prepared
    }

    func connect(apiKey: String) async throws {
        try Task.checkCancellation()
        let alreadyActive = lock.withLock { closed || connected || activeSocket != nil }
        guard !alreadyActive else {
            throw DiveError("Realtime WS 会话已存在或已关闭。")
        }

        let socket = try socketFactory(endpoint, apiKey, model, realtimeURLOverride)
        let generation: UInt64 = lock.withLock {
            guard !closed else { return 0 }
            socketGeneration &+= 1
            activeSocket = socket
            connected = true
            _sessionCreated = false
            _sessionID = ""
            _declaredInputVision = nil
            _acknowledgedTools = nil
            _audioFramesSent = 0
            _audioFrameQueued = false
            _completedTurnCount = 0
            _isSpeechOpen = false
            _isResponseInFlight = false
            _lastInboundEventAt = Date()
            return socketGeneration
        }
        guard generation != 0 else {
            socket.close()
            throw CancellationError()
        }

        socket.connect()
        ensureSenderLoopStarted()
        startReceiveLoop(socket: socket, generation: generation)

        do {
            try await awaitSessionCreatedOrThrow(timeoutMs: 8000)
            try Task.checkCancellation()
        } catch {
            close()
            throw error
        }

        let callback = lock.withLock { _onConnectionState }
        callback?(true)
    }

    /// Wait for server `session.created` event (returns true immediately once received).
    func awaitSessionCreated(timeoutMs: Int = 5000) async -> Bool {
        do {
            try await awaitSessionCreatedOrThrow(timeoutMs: timeoutMs)
            return true
        } catch {
            return false
        }
    }

    private func awaitSessionCreatedOrThrow(timeoutMs: Int) async throws {
        try Task.checkCancellation()
        let waiterID = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            guard !Task.isCancelled else { return }
            self?.finishSessionCreatedWaiter(id: waiterID, result: .failure(DiveError("Realtime WS 等待 session.created 超时。")))
        }
        defer { timer.cancel() }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Result<Void, Error>, Never>) in
                let immediate: Result<Void, Error>? = lock.withLock {
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if closed || !connected { return .failure(CancellationError()) }
                    if _sessionCreated { return .success(()) }
                    sessionCreatedWaiters[waiterID] = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }
        } onCancel: { [weak self] in
            self?.finishSessionCreatedWaiter(id: waiterID, result: .failure(CancellationError()))
        }
        try result.get()
    }

    /// Send `session.update` (ensuring `input_audio_format: "pcm16"`) and wait for `session.updated` ACK.
    func updateSessionAndAwaitAck(_ config: [String: Any], timeoutMs: Int = 5000) async throws {
        try Task.checkCancellation()
        let prepared = Self.prepareSessionConfig(config)
        let waiterID = UUID()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            guard !Task.isCancelled else { return }
            self?.resolveSessionUpdate(id: waiterID, result: .failure(DiveError("Realtime WS 等待 session.updated 超时。")))
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let state = lock.withLock { () -> (prior: CheckedContinuation<Void, Error>?, earlyError: Error?) in
                    if Task.isCancelled { return (nil, CancellationError()) }
                    guard !closed, connected, activeSocket != nil else {
                        return (nil, DiveError("Realtime WS 通道已关闭。"))
                    }
                    let old = sessionUpdateWaiter?.cont
                    sessionUpdateWaiter = (waiterID, cont)
                    return (old, nil)
                }
                state.prior?.resume(throwing: CancellationError())
                if let earlyError = state.earlyError {
                    cont.resume(throwing: earlyError)
                    return
                }
                do {
                    try sendEvent(["type": "session.update", "session": prepared])
                } catch {
                    resolveSessionUpdate(id: waiterID, result: .failure(error))
                }
            }
        } onCancel: { [weak self] in
            self?.resolveSessionUpdate(id: waiterID, result: .failure(CancellationError()))
        }
    }

    // MARK: - Microphone Capture (Passive Tap, A2DP-Safe)

    func startAudioCapture() throws {
        let alreadyRunning = lock.withLock { !closed && audioEngine != nil }
        if alreadyRunning { return }
        guard !lock.withLock({ closed }) else {
            throw DiveError("Realtime WS 通道已关闭。")
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw DiveError("请先开启麦克风权限。")
        }
        audioInputGuard.startMonitoring()

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw DiveError("没有可用的麦克风。")
        }
        let encoder = try PCM16Encoder(source: format)
        pcmChunker.reset()

        // Never enable `setVoiceProcessingEnabled(true)`: preserves AirPods / Bluetooth A2DP fidelity.
        // Channel 1 runs in silent text-only mode (`modalities: ["text"]`) with zero self-echo.
        let lowLatencyFrames = AVAudioFrameCount(max(512, min(1024, Int((format.sampleRate / 48.0).rounded()))))
        let process: @Sendable (AVAudioPCMBuffer) -> Void = { [weak self] buffer in
            guard let self else { return }
            self.handleCapturedAudio(buffer, encoder: encoder)
        }
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            try input.installAudioTap(onBus: 0, bufferSize: lowLatencyFrames, format: format) { buffer, _ in
                process(AVAudioPCMBuffer(copying: buffer))
            }
        } else {
            input.installTap(onBus: 0, bufferSize: lowLatencyFrames, format: format) { buf, _ in
                process(buf)
            }
        }
        #else
        input.installTap(onBus: 0, bufferSize: lowLatencyFrames, format: format) { buf, _ in
            process(buf)
        }
        #endif

        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }

        let shouldStopImmediately = lock.withLock { () -> Bool in
            if closed { return true }
            audioEngine = engine
            audioTapInstalled = true
            return false
        }
        if shouldStopImmediately {
            engine.stop()
            input.removeTap(onBus: 0)
            throw DiveError("Realtime WS 通道已关闭。")
        }
    }

    func setMicEnabled(_ enabled: Bool) {
        if enabled {
            audioInputGuard.startMonitoring()
        }
        lock.withLock {
            _micEnabled = enabled
            if !enabled {
                _micAudioLevel = 0
                _isSpeechOpen = false
                pcmChunker.reset()
                localOnsetTracker.reset(clearLastOnset: true)
            }
        }
    }

    func stopAudioCaptureSynchronously() {
        lock.withLock { _micEnabled = false }
        stopAudioCapture()
    }

    private func stopAudioCapture() {
        let (engine, hadTap) = lock.withLock { () -> (AVAudioEngine?, Bool) in
            let e = audioEngine
            let t = audioTapInstalled
            audioEngine = nil
            audioTapInstalled = false
            _micAudioLevel = 0
            pcmChunker.reset()
            localOnsetTracker.reset(clearLastOnset: true)
            return (e, t)
        }
        guard let engine else { return }
        engine.stop()
        if hadTap {
            engine.inputNode.removeTap(onBus: 0)
        }
    }

    private func handleCapturedAudio(_ buffer: AVAudioPCMBuffer, encoder: PCM16Encoder) {
        let activeState = lock.withLock { () -> (send: Bool, generation: UInt64, speechOpen: Bool) in
            guard !closed, connected, _micEnabled else {
                _micAudioLevel = 0
                return (false, 0, false)
            }
            return (true, socketGeneration, _isSpeechOpen || localOnsetTracker.isSpeaking)
        }
        guard activeState.send else { return }

        let reason = audioInputGuard.evaluate(speechActive: activeState.speechOpen)
        if reason != .none {
            lock.withLock {
                _micAudioLevel = 0
                pcmChunker.reset()
                localOnsetTracker.reset(clearLastOnset: reason == .screenLocked)
                if reason == .screenLocked {
                    _isSpeechOpen = false
                }
            }
            return
        }

        if let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            let n = Int(buffer.frameLength)
            let rawRMS = LocalPCMOnsetTracker.computeRMS(samples: samples, count: n, stride: 4)
            let level = min(1.0, rawRMS * 10.0)
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let onsetEvent: (UInt64, (@Sendable (UInt64) -> Void)?)? = lock.withLock {
                guard _micEnabled && !closed else { return nil }
                _micAudioLevel = level
                if let onsetTicks = localOnsetTracker.process(rms: rawRMS, uptimeNs: nowNs) {
                    return (onsetTicks, _onLocalAcousticOnset)
                }
                return nil
            }
            if let (onsetTicks, cb) = onsetEvent {
                cb?(onsetTicks)
            }
        }

        guard let pcm = encoder.convert(buffer) else { return }
        let chunks = lock.withLock { pcmChunker.append(pcm) }
        for chunk in chunks {
            enqueueAudioChunk(chunk.base64EncodedString(), generation: activeState.generation)
        }
    }

    // MARK: - Outbound Events & Audio-Before-Image Frame Push

    func sendEvent(_ object: [String: Any]) throws {
        let generation = lock.withLock { () -> UInt64 in
            guard !closed, connected, activeSocket != nil else { return 0 }
            return socketGeneration
        }
        guard generation != 0 else {
            throw DiveError("Realtime WS 通道已关闭。")
        }
        enqueueControl(object, generation: generation)
    }

    func sendCancelBestEffort() {
        let socket = lock.withLock { () -> (any RealtimePlannerSocket)? in
            guard !closed, connected else { return nil }
            return activeSocket
        }
        socket?.sendCancelBestEffort()
    }

    /// Adaptive JPEG encoding guaranteed `<= 120 KB` raw (`<= 160 KB` wire) so frames never trip
    /// DashScope's 256 KiB WebSocket limit or get silently dropped.
    /// Enforces Audio-Before-Image: never emits `input_image_buffer.append` while `audioFramesSent == 0`.
    @discardableResult
    func pushFrame(_ image: CGImage) -> Bool {
        let gate = lock.withLock { () -> (ok: Bool, generation: UInt64) in
            guard !closed, connected, activeSocket != nil else { return (false, 0) }
            return (true, socketGeneration)
        }
        guard gate.ok else { return false }

        let jpeg: Data
        do {
            jpeg = try BailianRealtimeSocket.encodeFrame(
                image,
                maxRawBytes: BailianRealtimeSocket.retryMaxRawImageBytes
            )
        } catch {
            return false
        }

        let payload = BailianRealtimeSocket.imageFramePayload(jpeg: jpeg)
        let enqueued = lock.withLock { () -> Bool in
            guard !closed, connected, socketGeneration == gate.generation else {
                return false
            }
            if _audioFramesSent == 0 && !_audioFrameQueued {
                _audioFrameQueued = true
                mediaQueue.append(
                    OutboundEnvelope(
                        kind: .audio,
                        generation: gate.generation,
                        payload: [
                            "type": "input_audio_buffer.append",
                            "audio": Self.silent40msPCM16Base64
                        ]
                    )
                )
            }
            let queuedImageCount = mediaQueue.reduce(0) { $0 + ($1.kind == .image ? 1 : 0) }
            if queuedImageCount >= Self.maxQueuedImages,
               let oldestImgIdx = mediaQueue.firstIndex(where: { $0.kind == .image }) {
                mediaQueue.remove(at: oldestImgIdx)
            }
            mediaQueue.append(OutboundEnvelope(kind: .image, generation: gate.generation, payload: payload))
            return true
        }
        guard enqueued else { return false }
        signalSender()
        return true
    }

    /// Wait until all currently queued/in-flight image frames have been written by `senderTask`,
    /// or return `false` on timeout/cancellation/disconnect. Returns `true` immediately when no image is pending.
    func awaitPendingFrames(timeoutMs: Int = 350) async -> Bool {
        let immediate: Bool? = lock.withLock {
            guard !closed, connected else { return false }
            let hasPending = inFlightImageGeneration == socketGeneration
                || mediaQueue.contains(where: { $0.kind == .image && $0.generation == socketGeneration })
            return hasPending ? nil : true
        }
        if let immediate { return immediate }
        if Task.isCancelled { return false }
        let waiterID = UUID()
        let deadline = ContinuousClock.now + .milliseconds(max(1, timeoutMs))
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(max(1, timeoutMs)))
            guard !Task.isCancelled else { return }
            self?.finishPendingFrameWaiter(id: waiterID, result: false)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let resolved: Bool? = lock.withLock {
                    if Task.isCancelled || ContinuousClock.now >= deadline { return false }
                    guard !closed, connected else { return false }
                    let hasPending = inFlightImageGeneration == socketGeneration
                        || mediaQueue.contains(where: { $0.kind == .image && $0.generation == socketGeneration })
                    if !hasPending { return true }
                    pendingFrameWaiters[waiterID] = cont
                    return nil
                }
                if let resolved {
                    cont.resume(returning: resolved)
                }
            }
        } onCancel: { [weak self] in
            self?.finishPendingFrameWaiter(id: waiterID, result: false)
        }
    }

    private func signalSender() {
        let sig = lock.withLock { sendSignalCont }
        sig?.yield(())
    }

    private func enqueueControl(_ object: [String: Any], generation: UInt64) {
        let added = lock.withLock { () -> Bool in
            guard !closed, connected, socketGeneration == generation else { return false }
            controlQueue.append(OutboundEnvelope(kind: .control, generation: generation, payload: object))
            return true
        }
        if added { signalSender() }
    }

    private func enqueueAudioChunk(_ base64PCM: String, generation: UInt64) {
        let added = lock.withLock { () -> Bool in
            guard !closed, connected, socketGeneration == generation else { return false }
            let queuedAudioCount = mediaQueue.reduce(0) { $0 + ($1.kind == .audio ? 1 : 0) }
            if queuedAudioCount >= Self.maxQueuedAudioChunks,
               let oldestAudioIdx = mediaQueue.firstIndex(where: { $0.kind == .audio }) {
                mediaQueue.remove(at: oldestAudioIdx)
            }
            _audioFrameQueued = true
            mediaQueue.append(
                OutboundEnvelope(
                    kind: .audio,
                    generation: generation,
                    payload: [
                        "type": "input_audio_buffer.append",
                        "audio": base64PCM
                    ]
                )
            )
            return true
        }
        if added { signalSender() }
    }

    private func ensureSenderLoopStarted() {
        let canStart = lock.withLock { !closed && senderTask == nil }
        guard canStart else { return }
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task { [weak self] in
            for await _ in pair.stream {
                guard let self, !Task.isCancelled else { break }
                await self.drainOutboundQueues()
            }
        }
        let installed = lock.withLock { () -> Bool in
            guard !closed, senderTask == nil else { return false }
            sendSignalCont = pair.continuation
            senderTask = task
            return true
        }
        if !installed {
            pair.continuation.finish()
            task.cancel()
        }
    }

    private func nextOutbound() -> (item: OutboundEnvelope, socket: any RealtimePlannerSocket, needsAudioPreamble: Bool)? {
        lock.withLock {
            guard !closed, connected, let socket = activeSocket else { return nil }
            let gen = socketGeneration
            // Discard envelopes queued for retired sockets after a rollover.
            controlQueue.removeAll { $0.generation != gen }
            mediaQueue.removeAll { $0.generation != gen }

            if !controlQueue.isEmpty {
                return (controlQueue.removeFirst(), socket, false)
            }
            if !mediaQueue.isEmpty {
                let item = mediaQueue.removeFirst()
                if item.kind == .image {
                    inFlightImageGeneration = gen
                }
                let needPreamble = (item.kind == .image && _audioFramesSent == 0)
                return (item, socket, needPreamble)
            }
            return nil
        }
    }

    private func drainOutboundQueues() async {
        while !Task.isCancelled {
            guard let next = nextOutbound() else { break }
            if next.needsAudioPreamble {
                do {
                    try await next.socket.sendJSON([
                        "type": "input_audio_buffer.append",
                        "audio": Self.silent40msPCM16Base64
                    ])
                    lock.withLock {
                        if socketGeneration == next.item.generation {
                            _audioFramesSent += 1
                            _audioFrameQueued = true
                        }
                    }
                } catch {
                    if next.item.kind == .image {
                        lock.withLock {
                            if inFlightImageGeneration == next.item.generation {
                                inFlightImageGeneration = nil
                            }
                        }
                    }
                    handleTransportFailure(error, generation: next.item.generation)
                    break
                }
            }
            do {
                try await next.socket.sendJSON(next.item.payload)
                if next.item.kind == .audio {
                    lock.withLock {
                        if socketGeneration == next.item.generation {
                            _audioFramesSent += 1
                        }
                    }
                } else if next.item.kind == .image {
                    notifyPendingFrameWaitersIfIdle(afterSendingGeneration: next.item.generation)
                }
            } catch {
                if next.item.kind == .image {
                    lock.withLock {
                        if inFlightImageGeneration == next.item.generation {
                            inFlightImageGeneration = nil
                        }
                    }
                }
                handleTransportFailure(error, generation: next.item.generation)
                break
            }
        }
    }

    // MARK: - Receive Loop, Health & Stall Detection

    private func startReceiveLoop(socket: any RealtimePlannerSocket, generation: UInt64) {
        let oldTask = lock.withLock { () -> Task<Void, Never>? in
            let prev = receiveTask
            receiveTask = nil
            return prev
        }
        oldTask?.cancel()

        let task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let stillActive = self.lock.withLock { !self.closed && self.socketGeneration == generation }
                guard stillActive else { break }
                do {
                    let event = try await socket.receiveJSON(timeoutSec: Self.steadyReceiveTimeoutSec)
                    self.handleInboundEvent(event, generation: generation, yieldToStream: true)
                } catch is CancellationError {
                    break
                } catch {
                    if Self.isReceiveWaitTimeout(error) {
                        let keepAlive = self.lock.withLock { !self.closed && self.connected && self.socketGeneration == generation }
                        if keepAlive { continue }
                        break
                    }
                    self.handleTransportFailure(error, generation: generation)
                    break
                }
            }
        }
        lock.withLock {
            if socketGeneration == generation && !closed {
                receiveTask = task
            } else {
                task.cancel()
            }
        }
    }

    private static func isReceiveWaitTimeout(_ error: Error) -> Bool {
        guard let rt = error as? RealtimeTransportError else { return false }
        return rt.httpStatus == 0 && rt.closeCode == .invalid && rt.underlyingDescription.contains("超时")
    }

    private func handleInboundEvent(_ event: [String: Any], generation: UInt64, yieldToStream: Bool) {
        var createdResult: Result<Void, Error>?
        var updateResult: Result<Void, Error>?
        let shouldYield: Bool = lock.withLock {
            guard !closed, socketGeneration == generation else { return false }
            _lastInboundEventAt = Date()
            let type = event["type"] as? String ?? ""
            switch type {
            case "session.created":
                if let sess = event["session"] as? [String: Any] {
                    _sessionID = sess["id"] as? String ?? ""
                    _declaredInputVision = WebRTCRoute.declaredVision(sess)
                }
                _sessionCreated = true
                createdResult = .success(())
            case "session.updated":
                let sess = event["session"] as? [String: Any]
                let functions = sess?["tools"] as? [[String: Any]]
                _acknowledgedTools = functions.map { Set($0.compactMap { $0["name"] as? String }) }
                if let sess, let declared = WebRTCRoute.declaredVision(sess) {
                    _declaredInputVision = declared
                }
                updateResult = .success(())
            case "input_audio_buffer.speech_started":
                _isSpeechOpen = true
            case "input_audio_buffer.speech_stopped":
                _isSpeechOpen = false
            case "response.created":
                _isResponseInFlight = true
            case "response.done":
                _isResponseInFlight = false
                _completedTurnCount += 1
            case "error":
                let msg = (event["error"] as? [String: Any])?["message"] as? String
                    ?? (event["message"] as? String)
                    ?? "Realtime WS 错误"
                let err = DiveError("Realtime WS 会话错误：\(String(msg.redacted.compact.prefix(120)))")
                if !_sessionCreated {
                    createdResult = .failure(err)
                }
                if sessionUpdateWaiter != nil {
                    updateResult = .failure(err)
                }
            default:
                break
            }
            return yieldToStream
        }

        if let createdResult { finishSessionCreatedWaiters(createdResult) }
        if let updateResult { resolveSessionUpdate(result: updateResult) }
        if shouldYield { eventsCont.yield(event) }
    }

    private func handleTransportFailure(_ error: Error, generation: UInt64) {
        let state = lock.withLock {
            () -> (
                shouldNotify: Bool,
                socket: (any RealtimePlannerSocket)?,
                candidate: (any RealtimePlannerSocket)?,
                signal: AsyncStream<Void>.Continuation?,
                callback: (@Sendable (Bool) -> Void)?,
                createdW: [CheckedContinuation<Result<Void, Error>, Never>],
                updateW: CheckedContinuation<Void, Error>?,
                frameW: [CheckedContinuation<Bool, Never>]
            ) in
            guard !closed, socketGeneration == generation else {
                return (false, nil, nil, nil, nil, [], nil, [])
            }
            closed = true
            connected = false
            _isRollingOver = false
            _isSpeechOpen = false
            let sock = activeSocket
            activeSocket = nil
            let cand = rollingCandidate
            rollingCandidate = nil
            let sig = sendSignalCont
            sendSignalCont = nil
            inFlightImageGeneration = nil
            controlQueue.removeAll()
            mediaQueue.removeAll()
            let cw = Array(sessionCreatedWaiters.values)
            sessionCreatedWaiters.removeAll()
            let uw = sessionUpdateWaiter?.cont
            sessionUpdateWaiter = nil
            let fw = Array(pendingFrameWaiters.values)
            pendingFrameWaiters.removeAll()
            let cb = _onConnectionState
            _onConnectionState = nil
            _onLocalAcousticOnset = nil
            localOnsetTracker.reset(clearLastOnset: true)
            return (true, sock, cand, sig, cb, cw, uw, fw)
        }
        guard state.shouldNotify else { return }
        stopAudioCapture()
        state.signal?.finish()
        state.candidate?.close()
        state.socket?.close()
        for w in state.createdW { w.resume(returning: .failure(error)) }
        state.updateW?.resume(throwing: error)
        for w in state.frameW { w.resume(returning: false) }
        state.callback?(false)
        eventsCont.finish()
    }

    func isInboundStalled(maxIdleSeconds: TimeInterval = 45, now: Date = Date()) -> Bool {
        lock.withLock {
            guard !closed, connected, let last = _lastInboundEventAt else { return false }
            return now.timeIntervalSince(last) >= maxIdleSeconds
        }
    }

    // MARK: - Idle-Only Rollover (Zero Mid-Speech / Mid-Reply Cutoffs)

    func shouldRolloverWhenIdle(
        maxTurns: Int = 12,
        minIdleSeconds: TimeInterval = 3.0,
        now: Date = Date()
    ) -> Bool {
        lock.withLock {
            guard !closed, connected, !_isRollingOver,
                  _completedTurnCount >= maxTurns,
                  !_isSpeechOpen,
                  !localOnsetTracker.isActiveOrPending,
                  !_isResponseInFlight,
                  !mediaQueue.contains(where: { $0.kind == .audio }),
                  let last = _lastInboundEventAt else { return false }
            return now.timeIntervalSince(last) >= minIdleSeconds
        }
    }

    /// Rebuilds the WebSocket strictly when idle while keeping the existing connection alive
    /// for microphone audio and control events throughout the candidate handshake.
    /// Aborts cleanly and closes the candidate if speech, a reply, or any control event arrives mid-handshake.
    func rolloverIfIdle(
        apiKey: String,
        sessionConfig: [String: Any],
        maxTurns: Int = 12,
        minIdleSeconds: TimeInterval = 3.0
    ) async throws {
        let now = Date()
        let begin: (ok: Bool, originalGeneration: UInt64) = lock.withLock {
            guard !closed, connected, !_isRollingOver,
                  _completedTurnCount >= maxTurns,
                  !_isSpeechOpen,
                  !localOnsetTracker.isActiveOrPending,
                  !_isResponseInFlight,
                  !mediaQueue.contains(where: { $0.kind == .audio }),
                  let last = _lastInboundEventAt,
                  now.timeIntervalSince(last) >= minIdleSeconds else {
                return (false, 0)
            }
            _isRollingOver = true
            return (true, socketGeneration)
        }
        guard begin.ok else { return }

        var newSocket: (any RealtimePlannerSocket)?
        var stillOwnsRollover = true
        defer {
            if stillOwnsRollover {
                lock.withLock {
                    _isRollingOver = false
                    rollingCandidate = nil
                }
            }
            signalSender()
        }

        do {
            try Task.checkCancellation()
            let candidate = try socketFactory(endpoint, apiKey, model, realtimeURLOverride)
            newSocket = candidate
            let shouldAbort = lock.withLock { () -> Bool in
                guard !closed, connected, socketGeneration == begin.originalGeneration else { return true }
                rollingCandidate = candidate
                return false
            }
            if shouldAbort {
                candidate.close()
                throw CancellationError()
            }

            let handshake = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                candidate.connect()

                var newSessionID = ""
                var newDeclaredVision: Bool?
                var created = false
                for _ in 0..<8 {
                    try Task.checkCancellation()
                    let ev = try await candidate.receiveJSON(timeoutSec: 6)
                    let type = ev["type"] as? String ?? ""
                    if type == "session.created" {
                        if let sess = ev["session"] as? [String: Any] {
                            newSessionID = sess["id"] as? String ?? ""
                            newDeclaredVision = WebRTCRoute.declaredVision(sess)
                        }
                        created = true
                        break
                    }
                    if type == "error" {
                        let msg = (ev["error"] as? [String: Any])?["message"] as? String ?? "会话建立失败"
                        throw DiveError("Realtime WS 换连失败：\(String(msg.redacted.compact.prefix(120)))")
                    }
                }
                guard created else {
                    throw DiveError("Realtime WS 换连未收到 session.created。")
                }

                try Task.checkCancellation()
                let prepared = Self.prepareSessionConfig(sessionConfig)
                try await candidate.sendJSON(["type": "session.update", "session": prepared])

                var updated = false
                var newAckTools: Set<String>?
                for _ in 0..<8 {
                    try Task.checkCancellation()
                    let ev = try await candidate.receiveJSON(timeoutSec: 6)
                    let type = ev["type"] as? String ?? ""
                    if type == "session.updated" {
                        let sess = ev["session"] as? [String: Any]
                        let functions = sess?["tools"] as? [[String: Any]]
                        newAckTools = functions.map { Set($0.compactMap { $0["name"] as? String }) }
                        if let sess, let declared = WebRTCRoute.declaredVision(sess) {
                            newDeclaredVision = declared
                        }
                        updated = true
                        break
                    }
                    if type == "error" {
                        let msg = (ev["error"] as? [String: Any])?["message"] as? String ?? "会话配置被拒绝"
                        throw DiveError("Realtime WS 换连配置失败：\(String(msg.redacted.compact.prefix(120)))")
                    }
                }
                guard updated else {
                    throw DiveError("Realtime WS 换连未收到 session.updated。")
                }
                try Task.checkCancellation()
                return (sessionID: newSessionID, declaredVision: newDeclaredVision, ackTools: newAckTools)
            } onCancel: {
                candidate.close()
            }

            let swap = lock.withLock { () -> (oldSocket: (any RealtimePlannerSocket)?, newGen: UInt64, swapped: Bool, wasCancelled: Bool, frameWaiters: [CheckedContinuation<Bool, Never>]) in
                let cancelled = Task.isCancelled
                guard !closed, connected,
                      !cancelled,
                      activeSocket != nil,
                      socketGeneration == begin.originalGeneration,
                      !_isSpeechOpen,
                      !localOnsetTracker.isActiveOrPending,
                      !_isResponseInFlight,
                      !mediaQueue.contains(where: { $0.kind == .audio }),
                      controlQueue.isEmpty else {
                    _isRollingOver = false
                    rollingCandidate = nil
                    return (nil, 0, false, cancelled, [])
                }
                let old = activeSocket
                socketGeneration &+= 1
                activeSocket = candidate
                rollingCandidate = nil
                _sessionID = handshake.sessionID
                _declaredInputVision = handshake.declaredVision
                _acknowledgedTools = handshake.ackTools
                _audioFramesSent = 0
                _audioFrameQueued = false
                _completedTurnCount = 0
                _isSpeechOpen = false
                _isResponseInFlight = false
                _lastInboundEventAt = Date()
                inFlightImageGeneration = nil
                mediaQueue.removeAll()
                pcmChunker.reset()
                localOnsetTracker.reset(clearLastOnset: true)
                let fw = Array(pendingFrameWaiters.values)
                pendingFrameWaiters.removeAll()
                _isRollingOver = false
                return (old, socketGeneration, true, false, fw)
            }
            stillOwnsRollover = false

            guard swap.swapped else {
                candidate.close()
                if swap.wasCancelled { throw CancellationError() }
                return
            }
            newSocket = nil
            startReceiveLoop(socket: candidate, generation: swap.newGen)
            swap.oldSocket?.close()
            for w in swap.frameWaiters { w.resume(returning: false) }
        } catch {
            newSocket?.close()
            throw error
        }
    }

    // MARK: - Waiters & Teardown

    private func finishPendingFrameWaiter(id: UUID, result: Bool) {
        let waiter = lock.withLock { pendingFrameWaiters.removeValue(forKey: id) }
        waiter?.resume(returning: result)
    }

    private func notifyPendingFrameWaitersIfIdle(afterSendingGeneration generation: UInt64) {
        let state = lock.withLock { () -> (waiters: [CheckedContinuation<Bool, Never>], result: Bool) in
            if inFlightImageGeneration == generation {
                inFlightImageGeneration = nil
            }
            guard inFlightImageGeneration != socketGeneration,
                  !mediaQueue.contains(where: { $0.kind == .image && $0.generation == socketGeneration }) else {
                return ([], true)
            }
            let waiters = Array(pendingFrameWaiters.values)
            pendingFrameWaiters.removeAll()
            return (waiters, !closed && connected)
        }
        for w in state.waiters { w.resume(returning: state.result) }
    }

    private func finishSessionCreatedWaiter(id: UUID, result: Result<Void, Error>) {
        let waiter = lock.withLock { sessionCreatedWaiters.removeValue(forKey: id) }
        waiter?.resume(returning: result)
    }

    private func finishSessionCreatedWaiters(_ result: Result<Void, Error>) {
        let waiters = lock.withLock { () -> [CheckedContinuation<Result<Void, Error>, Never>] in
            let w = Array(sessionCreatedWaiters.values)
            sessionCreatedWaiters.removeAll()
            return w
        }
        for w in waiters { w.resume(returning: result) }
    }

    private func resolveSessionUpdate(id: UUID? = nil, result: Result<Void, Error>) {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard let current = sessionUpdateWaiter else { return nil }
            if let id, current.id != id { return nil }
            sessionUpdateWaiter = nil
            return current.cont
        }
        guard let waiter else { return }
        switch result {
        case .success: waiter.resume()
        case .failure(let err): waiter.resume(throwing: err)
        }
    }

    func close() {
        let state = lock.withLock {
            () -> (
                didClose: Bool,
                wasConnected: Bool,
                socket: (any RealtimePlannerSocket)?,
                candidate: (any RealtimePlannerSocket)?,
                sender: Task<Void, Never>?,
                receiver: Task<Void, Never>?,
                signal: AsyncStream<Void>.Continuation?,
                createdW: [CheckedContinuation<Result<Void, Error>, Never>],
                updateW: CheckedContinuation<Void, Error>?,
                frameW: [CheckedContinuation<Bool, Never>],
                callback: (@Sendable (Bool) -> Void)?
            ) in
            guard !closed else {
                return (false, false, nil, nil, nil, nil, nil, [], nil, [], nil)
            }
            let wasConn = connected
            closed = true
            connected = false
            _isRollingOver = false
            _micEnabled = false
            _micAudioLevel = 0
            let sock = activeSocket
            activeSocket = nil
            let cand = rollingCandidate
            rollingCandidate = nil
            let sTask = senderTask
            senderTask = nil
            let rTask = receiveTask
            receiveTask = nil
            let sig = sendSignalCont
            sendSignalCont = nil
            inFlightImageGeneration = nil
            controlQueue.removeAll()
            mediaQueue.removeAll()
            let cw = Array(sessionCreatedWaiters.values)
            sessionCreatedWaiters.removeAll()
            let uw = sessionUpdateWaiter?.cont
            sessionUpdateWaiter = nil
            let fw = Array(pendingFrameWaiters.values)
            pendingFrameWaiters.removeAll()
            let cb = _onConnectionState
            _onConnectionState = nil
            _onLocalAcousticOnset = nil
            localOnsetTracker.reset(clearLastOnset: true)
            return (true, wasConn, sock, cand, sTask, rTask, sig, cw, uw, fw, cb)
        }
        guard state.didClose else { return }
        stopAudioCapture()
        state.signal?.finish()
        state.sender?.cancel()
        state.receiver?.cancel()
        state.candidate?.close()
        state.socket?.close()
        for w in state.createdW { w.resume(returning: .failure(CancellationError())) }
        state.updateW?.resume(throwing: CancellationError())
        for w in state.frameW { w.resume(returning: false) }
        eventsCont.finish()
        if state.wasConnected {
            state.callback?(false)
        }
    }
}
