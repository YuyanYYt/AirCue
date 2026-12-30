import Foundation

enum CustomSpeechProtocol: String, Codable, CaseIterable, Identifiable, Sendable {
    case openaiAudio = "openai_audio"
    case webrtcRealtime = "webrtc_realtime"
    case realtimeWS = "realtime_ws"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openaiAudio: return "HTTP 语音转写"
        case .webrtcRealtime: return "WebRTC 实时流"
        case .realtimeWS: return "WS 实时流"
        }
    }

    var detailGuide: String {
        switch self {
        case .openaiAudio:
            return "兼容标准 /v1/audio/transcriptions 语音转写接口（云端或本地开源服务均可），内置智能静音断句边说边执行。"
        case .webrtcRealtime:
            return "标准 WebRTC Realtime 全双工音频信令协议（可自定义信令直连地址）。"
        case .realtimeWS:
            return "标准 WebSocket 实时流式语音协议，支持增量分句与实时打断。"
        }
    }

    var defaultModelPlaceholder: String {
        "手动输入模型 ID 或点击右侧「获取」导入"
    }
}

/// Universal OpenAI-compatible `/v1/audio/transcriptions` streaming-VAD speech transport.
/// Segments incoming 16 kHz mono PCM16 audio on natural speech pauses (and rolling clauses during long speech)
/// so users get progressive mid-speech execution even on standard HTTP Whisper / GPT-4o-transcribe / local STT servers.
final class OpenAITranscriptionSpeech: SpeechTransport, @unchecked Sendable {
    private enum BufferedSegment {
        case text(String)
        case empty
    }

    private static let defaultHeadOfLineTimeoutSeconds: TimeInterval = 1.2
    private static let maxReorderBufferCount = 64

    private let transcriptionURL: URL
    private let apiKey: String
    private let model: String
    private let promptHint: String?
    // A segment may include short isolated sounds separated by silence.
    // Report the control window without changing the PCM sent to ASR.
    enum SegmentEvent: Sendable {
        case onset(UInt64)
        case uploading
        case discarded
    }
    private let onSegment: (@Sendable (Int, SegmentEvent) -> Void)?
    private let headOfLineTimeoutSeconds: TimeInterval
    private let transcribeOverride: (@Sendable (Data, Int) async -> String)?
    private let session: URLSession
    private let packetsStream: AsyncStream<SpeechPacket>
    private let packetsCont: AsyncStream<SpeechPacket>.Continuation
    private let stateLock = NSLock()

    private var activePCM = Data()
    private var preRollPCM = Data()
    private var inSpeech = false
    private var speechMs = 0
    private var silenceMs = 0
    private var nextSentenceID = 1
    private var nextExpectedSentenceID = 1
    private var consumedSentenceWatermark = 0
    private var pendingRequests = 0
    private var streamEnded = false
    private var emittedLastPacket = false
    private var closed = false
    private var lastHTTPStatus = 0
    private var promptRejectedByServer = false
    private var inFlightTasks = [UUID: Task<Void, Never>]()
    private var inFlightSentenceIDs = Set<Int>()
    private var reorderBuffer = [Int: BufferedSegment]()
    private var holBlockedSince: ContinuousClock.Instant?
    private var holGuardTask: Task<Void, Never>?

    var status: Int {
        stateLock.withLock { lastHTTPStatus }
    }

    static func endpointURL(baseURL: String) throws -> URL {
        let apiBase = try Endpoint.httpAPIBase(baseURL)
        let urlString = apiBase.lowercased().hasSuffix("/audio/transcriptions")
            ? apiBase
            : (apiBase + "/audio/transcriptions")
        guard let url = URL(string: urlString) else {
            throw DiveError("自定义语音转写地址无效。")
        }
        return url
    }

    static func formatPromptHint(from hotwords: [String], maxChars: Int = 180) -> String? {
        let clean = VoiceInput.sanitizeCloudSafeHotwords(hotwords, limit: 32)
        guard !clean.isEmpty, maxChars > 0 else { return nil }
        var out = ""
        for word in clean {
            let addition = out.isEmpty ? word : "、\(word)"
            if out.count + addition.count > maxChars { break }
            out += addition
        }
        return out.isEmpty ? nil : out
    }

    convenience init(
        baseURL: String,
        key: String,
        model: String,
        hotwords: [String] = [],
        onSegment: (@Sendable (Int, SegmentEvent) -> Void)? = nil
    ) throws {
        try self.init(
            baseURL: baseURL,
            key: key,
            model: model,
            hotwords: hotwords,
            headOfLineTimeoutSeconds: Self.defaultHeadOfLineTimeoutSeconds,
            transcribeOverride: nil,
            onSegment: onSegment
        )
    }

    init(
        baseURL: String,
        key: String,
        model: String,
        hotwords: [String] = [],
        headOfLineTimeoutSeconds: TimeInterval,
        transcribeOverride: (@Sendable (Data, Int) async -> String)?,
        onSegment: (@Sendable (Int, SegmentEvent) -> Void)? = nil
    ) throws {
        self.onSegment = onSegment
        let cleanModel = model.trimmed
        guard !cleanModel.isEmpty, cleanModel.count <= 180, cleanModel == cleanModel.redacted else {
            throw DiveError("请先在语音通道中手动填写或导入语音模型名称。")
        }
        let cleanKey = key.trimmed
        if !Endpoint.isLocal(baseURL) && cleanKey.isEmpty {
            throw DiveError("请先填写自定义语音服务的 API 密钥。")
        }
        self.transcriptionURL = try Self.endpointURL(baseURL: baseURL)
        self.apiKey = cleanKey
        self.model = cleanModel
        self.promptHint = Self.formatPromptHint(from: hotwords, maxChars: 180)
        self.headOfLineTimeoutSeconds = max(0.05, headOfLineTimeoutSeconds)
        self.transcribeOverride = transcribeOverride

        let conf = URLSessionConfiguration.ephemeral
        conf.timeoutIntervalForRequest = 18
        conf.timeoutIntervalForResource = 25
        conf.urlCache = nil
        conf.httpCookieStorage = nil
        conf.urlCredentialStorage = nil
        self.session = URLSession(configuration: conf, delegate: StopRedirects(), delegateQueue: nil)

        let pair = AsyncStream.makeStream(of: SpeechPacket.self, bufferingPolicy: .bufferingNewest(64))
        self.packetsStream = pair.stream
        self.packetsCont = pair.continuation
    }

    deinit {
        close()
    }

    func connect() async throws {
        // HTTP multipart endpoint requires no persistent socket handshake; ready immediately.
        stateLock.withLock {
            guard !closed else { return }
            streamEnded = false
            emittedLastPacket = false
        }
    }

    func push(_ bytes: Data, last: Bool) async throws {
        try Task.checkCancellation()
        var segmentsToTranscribe = [(pcm: Data, sentenceID: Int)]()
        var events = [(Int, SegmentEvent)]()

        stateLock.withLock {
            guard !closed else { return }
            if !bytes.isEmpty {
                let chunkMs = max(20, (bytes.count / 2) * 1000 / 16000)
                let rms = Self.computePCM16RMS(bytes)
                let voiced = rms >= 0.013

                if voiced {
                    if !inSpeech || silenceMs >= 360 {
                        events.append((nextSentenceID, .onset(DispatchTime.now().uptimeNanoseconds)))
                    }
                    if !inSpeech {
                        inSpeech = true
                        activePCM = preRollPCM
                        preRollPCM.removeAll(keepingCapacity: true)
                        speechMs = 0
                    }
                    activePCM.append(bytes)
                    speechMs += chunkMs
                    silenceMs = 0
                } else if inSpeech {
                    activePCM.append(bytes)
                    let previousSilence = silenceMs
                    silenceMs += chunkMs
                    if speechMs < 280, previousSilence < 360, silenceMs >= 360 {
                        events.append((nextSentenceID, .discarded))
                    }
                    // Natural clause boundary (~360ms pause after >=280ms speech)
                    // OR rolling long-speech clause boundary (~2400ms speech + >=160ms micro-pause)
                    let naturalPause = silenceMs >= 360 && speechMs >= 280
                    let rollingPause = speechMs >= 2400 && silenceMs >= 160
                    let maxCap = speechMs >= 9500
                    if naturalPause || rollingPause || maxCap {
                        let captured = activePCM
                        let sid = nextSentenceID
                        nextSentenceID += 1
                        pendingRequests += 1
                        inFlightSentenceIDs.insert(sid)
                        segmentsToTranscribe.append((captured, sid))
                        activePCM.removeAll(keepingCapacity: true)
                        inSpeech = false
                        speechMs = 0
                        silenceMs = 0
                    }
                } else {
                    // Keep ~200ms pre-roll (6400 bytes @ 16kHz PCM16) so initial consonants are never clipped.
                    preRollPCM.append(bytes)
                    if preRollPCM.count > 6400 {
                        preRollPCM.removeFirst(preRollPCM.count - 6400)
                    }
                }
            }

            if last {
                streamEnded = true
                if inSpeech && speechMs >= 180 && !activePCM.isEmpty {
                    let captured = activePCM
                    let sid = nextSentenceID
                    nextSentenceID += 1
                    pendingRequests += 1
                    inFlightSentenceIDs.insert(sid)
                    segmentsToTranscribe.append((captured, sid))
                    activePCM.removeAll(keepingCapacity: true)
                    inSpeech = false
                    speechMs = 0
                    silenceMs = 0
                } else {
                    if inSpeech && silenceMs < 360 {
                        events.append((nextSentenceID, .discarded))
                    }
                    activePCM.removeAll(keepingCapacity: true)
                    inSpeech = false
                    speechMs = 0
                    silenceMs = 0
                    drainReorderBufferLocked()
                }
            }
        }

        // Bind this exact HTTP utterance before upload. No PCM, text or
        // response ordering is changed, and the sender never waits on UI.
        for (id, event) in events { onSegment?(id, event) }
        for seg in segmentsToTranscribe {
            onSegment?(seg.sentenceID, .uploading)
            spawnTranscription(pcm: seg.pcm, sentenceID: seg.sentenceID)
        }
    }

    func receive() async throws -> SpeechPacket {
        for await packet in packetsStream {
            try Task.checkCancellation()
            return packet
        }
        throw DiveError("自定义语音转写连接已关闭。")
    }

    func close() {
        let tasksToCancel: [Task<Void, Never>] = stateLock.withLock {
            guard !closed else { return [] }
            closed = true
            var list = Array(inFlightTasks.values)
            if let holGuardTask {
                list.append(holGuardTask)
                self.holGuardTask = nil
            }
            holBlockedSince = nil
            inFlightTasks.removeAll()
            inFlightSentenceIDs.removeAll()
            reorderBuffer.removeAll()
            return list
        }
        tasksToCancel.forEach { $0.cancel() }
        packetsCont.finish()
        session.invalidateAndCancel()
    }

    private func spawnTranscription(pcm: Data, sentenceID: Int) {
        let taskID = UUID()
        let url = transcriptionURL
        let key = apiKey
        let modelName = model
        let urlSession = session
        let overrideHandler = transcribeOverride
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                _ = self.stateLock.withLock {
                    self.inFlightTasks.removeValue(forKey: taskID)
                }
            }
            if let overrideHandler {
                let recognized = await overrideHandler(pcm, sentenceID)
                self.finishSegment(text: recognized, sentenceID: sentenceID)
                return
            }
            do {
                let wav = Self.makeWAV(pcm16Mono16k: pcm)
                let activePrompt: String? = self.stateLock.withLock {
                    self.promptRejectedByServer ? nil : self.promptHint
                }
                func sendRequest(prompt: String?) async throws -> (Data, URLResponse) {
                    let boundary = "AirCueSTT-\(UUID().uuidString)"
                    var req = URLRequest(url: url)
                    req.httpMethod = "POST"
                    req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                    if !key.isEmpty {
                        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                    }
                    req.httpBody = Self.buildMultipartBody(wav: wav, model: modelName, boundary: boundary, prompt: prompt)
                    return try await urlSession.data(for: req)
                }

                var (data, resp) = try await sendRequest(prompt: activePrompt)
                if let http = resp as? HTTPURLResponse, http.statusCode == 400, activePrompt != nil {
                    self.stateLock.withLock {
                        self.promptRejectedByServer = true
                        self.lastHTTPStatus = http.statusCode
                    }
                    (data, resp) = try await sendRequest(prompt: nil)
                }
                if let http = resp as? HTTPURLResponse {
                    self.stateLock.withLock { self.lastHTTPStatus = http.statusCode }
                    guard (200..<300).contains(http.statusCode) else {
                        if http.statusCode == 401 || http.statusCode == 403 {
                            self.packetsCont.finish()
                        }
                        self.finishSegment(text: "", sentenceID: sentenceID)
                        return
                    }
                }
                let recognized = Self.extractTranscribedText(from: data)
                self.finishSegment(text: recognized, sentenceID: sentenceID)
            } catch {
                self.finishSegment(text: "", sentenceID: sentenceID)
            }
        }
        stateLock.withLock {
            if closed {
                task.cancel()
            } else {
                inFlightTasks[taskID] = task
            }
        }
    }

    func finishSegment(text: String, sentenceID: Int) {
        let clean = text.trimmed
        var discardedIDs = [Int]()
        stateLock.withLock {
            guard !closed else { return }
            inFlightSentenceIDs.remove(sentenceID)
            pendingRequests = max(0, pendingRequests - 1)

            // Discard late segments superseded by a stop/release watermark or already skipped.
            if sentenceID <= consumedSentenceWatermark || sentenceID < nextExpectedSentenceID {
                discardedIDs.append(sentenceID)
                drainReorderBufferLocked()
                return
            }

            if clean.isEmpty {
                discardedIDs.append(sentenceID)
            }

            let isFastLaneStopOrRelease = !clean.isEmpty && (
                SpeechBargeIn.isStop(clean, partial: false) ||
                SpeechBargeIn.splitStop(clean, partial: false) != nil ||
                SpeechBargeIn.splitRelease(clean, partial: false) != nil
            )

            if isFastLaneStopOrRelease {
                // 0ms Stop/Release Fast Lane: bypass reorderBuffer, advance watermark to K,
                // discard any buffered/in-flight packets < K, and emit immediately.
                consumedSentenceWatermark = max(consumedSentenceWatermark, sentenceID)
                for key in reorderBuffer.keys where key <= sentenceID {
                    if key < sentenceID, case .text = reorderBuffer[key] {
                        discardedIDs.append(key)
                    }
                    reorderBuffer.removeValue(forKey: key)
                }
                nextExpectedSentenceID = max(nextExpectedSentenceID, sentenceID + 1)
                holBlockedSince = nil
                holGuardTask?.cancel()
                holGuardTask = nil

                if streamEnded && pendingRequests == 0 {
                    let maxKnownID = max(nextSentenceID - 1, reorderBuffer.keys.max() ?? 0)
                    while nextExpectedSentenceID <= maxKnownID,
                          case .empty = reorderBuffer[nextExpectedSentenceID] {
                        reorderBuffer.removeValue(forKey: nextExpectedSentenceID)
                        nextExpectedSentenceID += 1
                    }
                }

                let isVeryFinal = streamEnded && pendingRequests == 0 && reorderBuffer.isEmpty && !emittedLastPacket
                if isVeryFinal {
                    emittedLastPacket = true
                }
                let packet = SpeechPacket(
                    text: clean,
                    parts: [SpeechPart(text: clean, start: sentenceID * 100, end: sentenceID * 100 + 50, final: true)],
                    last: isVeryFinal,
                    sentenceID: sentenceID,
                    sentenceEnded: true
                )
                packetsCont.yield(packet)
                drainReorderBufferLocked()
                return
            }

            while reorderBuffer.count >= Self.maxReorderBufferCount {
                if let minBufferedID = reorderBuffer.keys.min() {
                    if nextExpectedSentenceID <= minBufferedID {
                        nextExpectedSentenceID = minBufferedID
                    }
                    drainReorderBufferLocked()
                    if reorderBuffer.count >= Self.maxReorderBufferCount,
                       let oldestID = reorderBuffer.keys.min() {
                        if case .text = reorderBuffer[oldestID] {
                            discardedIDs.append(oldestID)
                        }
                        reorderBuffer.removeValue(forKey: oldestID)
                        if nextExpectedSentenceID <= oldestID {
                            nextExpectedSentenceID = oldestID + 1
                        }
                    }
                } else {
                    break
                }
            }

            reorderBuffer[sentenceID] = clean.isEmpty ? .empty : .text(clean)
            drainReorderBufferLocked()
        }
        for sid in discardedIDs {
            onSegment?(sid, .discarded)
        }
    }

    private func drainReorderBufferLocked() {
        guard !closed else { return }

        let floorID = max(nextExpectedSentenceID, consumedSentenceWatermark + 1)
        if nextExpectedSentenceID < floorID {
            nextExpectedSentenceID = floorID
        }
        for key in reorderBuffer.keys where key < nextExpectedSentenceID {
            reorderBuffer.removeValue(forKey: key)
        }

        let maxKnownID = max(nextSentenceID - 1, reorderBuffer.keys.max() ?? 0)
        var readyPackets = [(sid: Int, text: String)]()
        while nextExpectedSentenceID <= maxKnownID {
            if let entry = reorderBuffer.removeValue(forKey: nextExpectedSentenceID) {
                holBlockedSince = nil
                if case .text(let text) = entry {
                    readyPackets.append((nextExpectedSentenceID, text))
                }
                nextExpectedSentenceID += 1
            } else if !inFlightSentenceIDs.contains(nextExpectedSentenceID) {
                holBlockedSince = nil
                nextExpectedSentenceID += 1
            } else {
                break
            }
        }

        if streamEnded && pendingRequests == 0 {
            while nextExpectedSentenceID <= maxKnownID,
                  case .empty = reorderBuffer[nextExpectedSentenceID] {
                reorderBuffer.removeValue(forKey: nextExpectedSentenceID)
                nextExpectedSentenceID += 1
            }
        }

        let allDrained = streamEnded && pendingRequests == 0 && reorderBuffer.isEmpty
        if !readyPackets.isEmpty {
            for (idx, item) in readyPackets.enumerated() {
                let isVeryFinal = allDrained && (idx == readyPackets.count - 1) && !emittedLastPacket
                if isVeryFinal {
                    emittedLastPacket = true
                }
                let packet = SpeechPacket(
                    text: item.text,
                    parts: [SpeechPart(text: item.text, start: item.sid * 100, end: item.sid * 100 + 50, final: true)],
                    last: isVeryFinal,
                    sentenceID: item.sid,
                    sentenceEnded: true
                )
                packetsCont.yield(packet)
            }
        } else if allDrained && !emittedLastPacket {
            emittedLastPacket = true
            packetsCont.yield(SpeechPacket(text: "", parts: [], last: true))
        }

        if reorderBuffer.isEmpty {
            holBlockedSince = nil
            holGuardTask?.cancel()
            holGuardTask = nil
        } else {
            scheduleHeadOfLineGuardLocked()
        }
    }

    private func scheduleHeadOfLineGuardLocked() {
        guard !closed, !reorderBuffer.isEmpty else { return }
        let now = ContinuousClock.now
        if holBlockedSince == nil {
            holBlockedSince = now
        }
        guard holGuardTask == nil else { return }
        let timeoutDuration = Duration.seconds(headOfLineTimeoutSeconds)
        let blockedSince = holBlockedSince ?? now
        let elapsed = blockedSince.duration(to: now)
        let remaining = elapsed >= timeoutDuration ? Duration.zero : (timeoutDuration - elapsed)
        holGuardTask = Task { [weak self] in
            if remaining > .zero {
                try? await Task.sleep(for: remaining)
            }
            guard !Task.isCancelled, let self else { return }
            self.handleHeadOfLineTimeout()
        }
    }

    private func handleHeadOfLineTimeout() {
        stateLock.withLock {
            holGuardTask = nil
            guard !closed, !reorderBuffer.isEmpty else {
                holBlockedSince = nil
                return
            }
            if let blockedSince = holBlockedSince {
                let elapsed = blockedSince.duration(to: .now)
                let threshold = Duration.seconds(headOfLineTimeoutSeconds)
                guard elapsed >= threshold else {
                    scheduleHeadOfLineGuardLocked()
                    return
                }
            }
            holBlockedSince = nil
            nextExpectedSentenceID += 1
            drainReorderBufferLocked()
        }
    }

    static func computePCM16RMS(_ data: Data) -> Double {
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return 0 }
        var sumSq: Double = 0
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            let step = max(1, samples.count / 160)
            var counted = 0
            for idx in stride(from: 0, to: samples.count, by: step) {
                let norm = Double(Int16(littleEndian: samples[idx])) / 32768.0
                sumSq += norm * norm
                counted += 1
            }
            if counted > 0 { sumSq /= Double(counted) }
        }
        return sqrt(sumSq)
    }

    static func makeWAV(pcm16Mono16k pcm: Data) -> Data {
        var out = Data(capacity: 44 + pcm.count)
        let sampleRate: UInt32 = 16000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm.count)
        let riffSize = 36 &+ dataSize

        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func appendU16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }

        out.append("RIFF".data(using: .ascii)!)
        appendU32(riffSize)
        out.append("WAVE".data(using: .ascii)!)
        out.append("fmt ".data(using: .ascii)!)
        appendU32(16)
        appendU16(1) // PCM
        appendU16(channels)
        appendU32(sampleRate)
        appendU32(byteRate)
        appendU16(blockAlign)
        appendU16(bitsPerSample)
        out.append("data".data(using: .ascii)!)
        appendU32(dataSize)
        out.append(pcm)
        return out
    }

    static func buildMultipartBody(wav: Data, model: String, boundary: String, prompt: String? = nil) -> Data {
        var body = Data()
        func appendUTF8(_ s: String) { body.append(Data(s.utf8)) }
        appendUTF8("--\(boundary)\r\n")
        appendUTF8("Content-Disposition: form-data; name=\"file\"; filename=\"speech.wav\"\r\n")
        appendUTF8("Content-Type: audio/wav\r\n\r\n")
        body.append(wav)
        appendUTF8("\r\n--\(boundary)\r\n")
        appendUTF8("Content-Disposition: form-data; name=\"model\"\r\n\r\n")
        appendUTF8("\(model)\r\n")
        appendUTF8("--\(boundary)\r\n")
        appendUTF8("Content-Disposition: form-data; name=\"language\"\r\n\r\n")
        appendUTF8("zh\r\n")
        appendUTF8("--\(boundary)\r\n")
        appendUTF8("Content-Disposition: form-data; name=\"response_format\"\r\n\r\n")
        appendUTF8("json\r\n")
        if let rawPrompt = prompt?.trimmed, !rawPrompt.isEmpty {
            let bounded = String(rawPrompt.prefix(180))
            appendUTF8("--\(boundary)\r\n")
            appendUTF8("Content-Disposition: form-data; name=\"prompt\"\r\n\r\n")
            appendUTF8("\(bounded)\r\n")
        }
        appendUTF8("--\(boundary)--\r\n")
        return body
    }

    static func extractTranscribedText(from data: Data) -> String {
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let text = (obj["text"] as? String) ?? ((obj["result"] as? [String: Any])?["text"] as? String) {
            return text.trimmed
        }
        return (String(data: data, encoding: .utf8) ?? "").trimmed
    }
}

/// Custom OpenAI / DashScope Realtime WebSocket speech transport (`wss://.../realtime?model=...`).
/// Streams 16 kHz PCM16 audio via `input_audio_buffer.append` and emits incremental & final transcripts.
final class CustomRealtimeWSSpeech: SpeechTransport, @unchecked Sendable {
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private let transcriptionModel: String
    private let lock = NSLock()
    private var currentTranscript = ""
    private var sentenceCounter = 1
    private var activeSentenceID = 1

    var status: Int { (socket.response as? HTTPURLResponse)?.statusCode ?? 0 }

    init(baseURL: String, key: String, model: String, overrideURL: String? = nil, transcriptionModel: String = "") throws {
        let cleanModel = model.trimmed
        guard !cleanModel.isEmpty else {
            throw DiveError("请先在语音通道中手动填写或导入实时语音模型名称。")
        }
        let url = try Endpoint.realtimeURL(baseURL: baseURL, model: cleanModel, override: overrideURL)
        let cleanKey = key.trimmed
        if !Endpoint.isLocal(baseURL) && cleanKey.isEmpty {
            throw DiveError("请先填写自定义实时语音的 API 密钥。")
        }
        let requested = transcriptionModel.trimmed
        let host = url.host?.lowercased() ?? ""
        if !requested.isEmpty { self.transcriptionModel = requested }
        else if host.hasSuffix(".aliyuncs.com") { self.transcriptionModel = "gummy-realtime-v1" }
        else if host == "api.openai.com" { self.transcriptionModel = "gpt-4o-mini-transcribe" }
        else { self.transcriptionModel = cleanModel }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        self.session = URLSession(configuration: config, delegate: StopRedirects(), delegateQueue: nil)
        var req = URLRequest(url: url)
        if !cleanKey.isEmpty {
            req.setValue("Bearer \(cleanKey)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        self.socket = session.webSocketTask(with: req)
        self.socket.maximumMessageSize = 2 * 1024 * 1024
    }

    deinit {
        close()
    }

    func connect() async throws {
        socket.resume()
        let silenceDurationMs = (SpeedProfile.current == .ultraFast) ? 180 : 300
        let sessionPayload: [String: Any] = [
            "modalities": ["text"],
            "instructions": "你是实时语音转写通道，只忠实识别用户语音。",
            "input_audio_format": "pcm16",
            "input_audio_transcription": ["model": transcriptionModel],
            "turn_detection": [
                "type": "server_vad",
                "threshold": 0.4,
                "prefix_padding_ms": 180,
                "silence_duration_ms": silenceDurationMs
            ]
        ]
        let event: [String: Any] = [
            "event_id": "evt_\(UUID().uuidString.prefix(12))",
            "type": "session.update",
            "session": sessionPayload
        ]
        let json = try JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes])
        if let str = String(data: json, encoding: .utf8) {
            try await socket.send(.string(str))
        }
    }

    func push(_ bytes: Data, last: Bool) async throws {
        try Task.checkCancellation()
        if !bytes.isEmpty {
            let event: [String: Any] = [
                "type": "input_audio_buffer.append",
                "audio": bytes.base64EncodedString()
            ]
            if let data = try? JSONSerialization.data(withJSONObject: event, options: [.withoutEscapingSlashes]),
               let text = String(data: data, encoding: .utf8) {
                try await socket.send(.string(text))
            }
        }
        if last {
            let commit = "{\"type\":\"input_audio_buffer.commit\"}"
            try? await socket.send(.string(commit))
        }
    }

    func receive() async throws -> SpeechPacket {
        while !Task.isCancelled {
            let message = try await socket.receive()
            let rawData: Data
            switch message {
            case .string(let s): rawData = Data(s.utf8)
            case .data(let d): rawData = d
            @unknown default: continue
            }
            guard let obj = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any],
                  let type = obj["type"] as? String else { continue }

            switch type {
            case "error":
                let msg = ((obj["error"] as? [String: Any])?["message"] as? String) ?? "自定义实时语音返回错误。"
                throw DiveError(msg.redacted)
            case "input_audio_buffer.speech_started":
                let sid = lock.withLock { () -> Int in
                    currentTranscript = ""
                    sentenceCounter += 1
                    activeSentenceID = sentenceCounter
                    return activeSentenceID
                }
                return SpeechPacket(text: "", parts: [], last: false, sentenceID: sid, sentenceEnded: false, speechActivity: true)
            case "input_audio_buffer.speech_stopped":
                let sid = lock.withLock { activeSentenceID }
                return SpeechPacket(text: "", parts: [], last: false, sentenceID: sid, sentenceEnded: false, speechActivity: false)
            case "conversation.item.input_audio_transcription.delta":
                let delta = (obj["delta"] as? String) ?? (obj["stash"] as? String) ?? ""
                guard !delta.isEmpty else { continue }
                let (text, sid) = lock.withLock { () -> (String, Int) in
                    currentTranscript += delta
                    return (currentTranscript, activeSentenceID)
                }
                return SpeechPacket(text: text, parts: [], last: false, sentenceID: sid, sentenceEnded: false)
            case "conversation.item.input_audio_transcription.completed":
                let final = ((obj["transcript"] as? String) ?? "").trimmed
                let (text, sid) = lock.withLock { () -> (String, Int) in
                    let resolved = final.isEmpty ? currentTranscript.trimmed : final
                    currentTranscript = ""
                    let completedID = activeSentenceID
                    sentenceCounter += 1
                    activeSentenceID = sentenceCounter
                    return (resolved, completedID)
                }
                guard !text.isEmpty else { continue }
                return SpeechPacket(text: text, parts: [], last: false, sentenceID: sid, sentenceEnded: true)
            default:
                continue
            }
        }
        throw CancellationError()
    }

    func close() {
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}
