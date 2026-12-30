import Foundation
import AVFoundation

struct SpeechPart: Sendable,Equatable {
    let text:String
    let start:Int
    let end:Int
    let final:Bool
}
struct SpeechPacket: Sendable {
    var text:String
    var parts:[SpeechPart]
    var last:Bool
    var sentenceID:Int?=nil
    var sentenceEnded=false
    // Some streaming providers expose an estimated begin_time instead of
    // a stable sentence number. Only estimated times may drift on revision.
    var sentenceIDIsTimestamp=false
    // Optional server-side VAD activity transition (e.g. OpenAI/DashScope Realtime WS).
    var speechActivity: Bool? = nil
}

private final class ArkPrewarmDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private weak var owner: ArkSpeech?
    private let generation: UInt64

    init(owner: ArkSpeech, generation: UInt64) {
        self.owner = owner
        self.generation = generation
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        owner?.teardownStandbyIfMatches(generation: generation)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if error != nil {
            owner?.teardownStandbyIfMatches(generation: generation)
        }
    }
}

/// The Plan speech host has a different protocol and a separate, fixed origin.
/// No ordinary pay-as-you-go fallback and no automatic redirect are allowed.
final class ArkSpeech: @unchecked Sendable {
    static let planURL="https://ark.cn-beijing.volces.com/api/plan/v3"
    static let endpoint="wss://openspeech.bytedance.com/api/v3/plan/sauc/bigmodel_async"
    static let modelName="bigmodel"

    private static let standbyTTL: Duration = .seconds(8)
    private static let keepalivePingInterval: Duration = .seconds(4)
    private static let pingTimeout: Duration = .seconds(3)
    private static let maxBufferedInitialFrames = 32

    private struct StandbySocket {
        let session: URLSession
        let ws: URLSessionWebSocketTask
        let expiresAt: ContinuousClock.Instant
        let generation: UInt64
        var pingTask: Task<Void, Never>?
    }

    private let url: URL
    private let key: String
    private let hotwords: [String]
    private let lock = NSLock()
    private var activeSession: URLSession?
    private var activeSocket: URLSessionWebSocketTask?
    private var standby: StandbySocket?
    private var standbyGeneration: UInt64 = 0
    private var closed = false
    private var promotedWarmAwaitingConfirm = false
    private var promotedWarmSocketID: ObjectIdentifier?
    private var coldFallbackAttempted = false
    private var initialSentFrames: [(data: Data, last: Bool)] = []
    private var recoveryTask: Task<URLSessionWebSocketTask, Error>?

    init(key:String, hotwords:[String] = []) throws {
        guard !key.isEmpty,!key.contains(where:\.isWhitespace),let url=URL(string:Self.endpoint) else {throw DiveError("没有可用的火山套餐密钥。")}
        self.url = url
        self.key = key
        self.hotwords = VoiceInput.sanitizeCloudSafeHotwords(hotwords, limit: 32)
    }

    private func makeSocketPair(delegate: URLSessionDelegate) -> (URLSession, URLSessionWebSocketTask) {
        let config=URLSessionConfiguration.ephemeral
        config.httpCookieStorage=nil
        config.urlCredentialStorage=nil
        config.urlCache=nil
        config.timeoutIntervalForRequest=20
        let session=URLSession(configuration:config,delegate:delegate,delegateQueue:nil)
        var req=URLRequest(url:url)
        let id=UUID().uuidString
        for (field,value) in ["X-Api-Key":key,"X-Api-Resource-Id":"volc.seedasr.sauc.duration","X-Api-Request-Id":id,"X-Api-Connect-Id":id] {
            req.setValue(value,forHTTPHeaderField:field)
        }
        let socket=session.webSocketTask(with:req)
        socket.maximumMessageSize=1024*1024
        return (session, socket)
    }

    deinit {close()}

    func close() {
        let (activePair, standbyEntry, pendingRecovery) = lock.withLock {
            () -> ((URLSession, URLSessionWebSocketTask)?, StandbySocket?, Task<URLSessionWebSocketTask, Error>?) in
            closed = true
            standbyGeneration &+= 1
            promotedWarmAwaitingConfirm = false
            promotedWarmSocketID = nil
            initialSentFrames.removeAll()
            let active: (URLSession, URLSessionWebSocketTask)?
            if let s = activeSession, let w = activeSocket {
                active = (s, w)
            } else {
                active = nil
            }
            activeSession = nil
            activeSocket = nil
            let st = standby
            standby = nil
            let rec = recoveryTask
            recoveryTask = nil
            return (active, st, rec)
        }
        pendingRecovery?.cancel()
        if let standbyEntry {
            standbyEntry.pingTask?.cancel()
            standbyEntry.ws.cancel(with: .goingAway, reason: nil)
            standbyEntry.session.invalidateAndCancel()
        }
        if let (session, socket) = activePair {
            socket.cancel(with:.goingAway,reason:nil)
            session.invalidateAndCancel()
        }
    }

    func invalidatePrewarmedSocket() {
        let popped = lock.withLock { () -> StandbySocket? in
            standbyGeneration &+= 1
            let current = standby
            standby = nil
            return current
        }
        guard let popped else { return }
        popped.pingTask?.cancel()
        popped.ws.cancel(with: .goingAway, reason: nil)
        popped.session.invalidateAndCancel()
    }

    fileprivate func teardownStandbyIfMatches(generation: UInt64) {
        let popped = lock.withLock { () -> StandbySocket? in
            guard let current = standby, current.generation == generation else { return nil }
            standby = nil
            standbyGeneration &+= 1
            return current
        }
        guard let popped else { return }
        popped.pingTask?.cancel()
        popped.ws.cancel(with: .goingAway, reason: nil)
        popped.session.invalidateAndCancel()
    }

    private func standbySocketIfValid(generation: UInt64) -> URLSessionWebSocketTask? {
        let now = ContinuousClock.now
        return lock.withLock {
            guard !closed,
                  activeSocket == nil,
                  let current = standby,
                  current.generation == generation,
                  now < current.expiresAt else {
                return nil
            }
            return current.ws
        }
    }

    private static func sendPingWithTimeout(_ ws: URLSessionWebSocketTask, timeout: Duration) async -> Bool {
        final class PingOnce: @unchecked Sendable {
            private let lock = NSLock()
            private var cont: CheckedContinuation<Bool, Never>?
            private var result: Bool?
            func install(_ c: CheckedContinuation<Bool, Never>) -> Bool? {
                lock.withLock {
                    if let result { return result }
                    cont = c
                    return nil
                }
            }
            func finish(_ ok: Bool) {
                let c = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                    guard result == nil else { return nil }
                    result = ok
                    let out = cont
                    cont = nil
                    return out
                }
                c?.resume(returning: ok)
            }
        }
        let once = PingOnce()
        let timeoutTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: timeout, clock: .continuous)
            once.finish(false)
        }
        let ok = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                if let earlyResult = once.install(c) {
                    c.resume(returning: earlyResult)
                } else {
                    ws.sendPing { error in
                        once.finish(error == nil)
                    }
                }
            }
        } onCancel: {
            once.finish(false)
        }
        timeoutTask.cancel()
        return ok
    }

    /// Pre-warms the WebSocket 101 handshake + ping keepalive ONLY (`8s` TTL, `4s` ping),
    /// sending ZERO `0x10` metadata and ZERO audio (zero billing).
    func prewarmSocket() async {
        let now = ContinuousClock.now
        enum PrewarmAction {
            case skip
            case create(gen: UInt64, stale: StandbySocket?)
        }
        let action = lock.withLock { () -> PrewarmAction in
            guard !closed, activeSocket == nil else { return .skip }
            if let existing = standby {
                if now < existing.expiresAt {
                    return .skip
                }
                standby = nil
                standbyGeneration &+= 1
                let gen = standbyGeneration
                return .create(gen: gen, stale: existing)
            }
            standbyGeneration &+= 1
            return .create(gen: standbyGeneration, stale: nil)
        }
        let gen: UInt64
        switch action {
        case .skip:
            return
        case .create(let g, let stale):
            if let stale {
                stale.pingTask?.cancel()
                stale.ws.cancel(with: .goingAway, reason: nil)
                stale.session.invalidateAndCancel()
            }
            gen = g
        }

        let delegate = ArkPrewarmDelegate(owner: self, generation: gen)
        let (session, ws) = makeSocketPair(delegate: delegate)
        let expiresAt = ContinuousClock.now + Self.standbyTTL
        let installed = lock.withLock { () -> Bool in
            guard !closed, activeSocket == nil, standby == nil, standbyGeneration == gen else {
                return false
            }
            standby = StandbySocket(session: session, ws: ws, expiresAt: expiresAt, generation: gen, pingTask: nil)
            return true
        }
        guard installed else {
            ws.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            return
        }

        ws.resume()
        let pingTask = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                let currentNow = ContinuousClock.now
                if currentNow >= expiresAt { break }
                let waitDuration = min(Self.keepalivePingInterval, currentNow.duration(to: expiresAt))
                if waitDuration > .zero {
                    do {
                        try await Task.sleep(for: waitDuration, clock: .continuous)
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled, let self else { return }
                if ContinuousClock.now >= expiresAt { break }
                guard let wsToPing = self.standbySocketIfValid(generation: gen) else { return }
                let pingOK = await Self.sendPingWithTimeout(wsToPing, timeout: Self.pingTimeout)
                if !pingOK { break }
            }
            self?.teardownStandbyIfMatches(generation: gen)
        }

        let keepTask = lock.withLock { () -> Bool in
            guard !closed, activeSocket == nil, standby?.generation == gen else { return false }
            standby?.pingTask = pingTask
            return true
        }
        if !keepTask {
            pingTask.cancel()
        }
    }
    static func packet(_ type:UInt8, data:Data) -> Data {
        var result=Data([0x11,type,type==0x10 ? 0x10 : 0,0])
        var length=UInt32(data.count).bigEndian
        withUnsafeBytes(of:&length){result.append(contentsOf:$0)}
        result.append(data)
        return result
    }
    static func unpack(_ data:Data) throws -> SpeechPacket {
        let malformed=DiveError("火山语音响应不完整。")
        guard data.count>=8, data[0]>>4==1 else {throw malformed}
        let type=data[1]>>4,flags=data[1]&15
        var offset=Int(data[0]&15)*4
        func read() throws -> Int {
            guard offset+4<=data.count else {throw malformed}
            let value=data[offset..<(offset+4)].reduce(0) {($0<<8)|Int($1)}
            offset+=4
            return value
        }
        if flags&1 != 0 {_=try read()}
        if flags&4 != 0 {_=try read()}
        if type==15 {let code=try read();throw DiveError("火山识别返回 \(code)，请检查套餐权限和额度。")}
        guard type==9 else {throw malformed}
        let n=try read()
        guard n>0,n<=1_048_576,offset+n<=data.count else {throw malformed}
        var payload=Data(data[offset..<(offset+n)])
        let compression=data[2]&15
        if compression==1 {
            var decompressed=[UInt8](repeating:0,count:2_097_152)
            let count=payload.withUnsafeBytes { input in
                decompressed.withUnsafeMutableBufferPointer { out in
                    cpt_gunzip(input.bindMemory(to:UInt8.self).baseAddress,UInt32(n),out.baseAddress,UInt32(out.count))
                }
            }
            guard count>0 else {throw malformed}
            payload=Data(decompressed.prefix(Int(count)))
        } else if compression != 0 {throw malformed}
        guard let obj=try JSONSerialization.jsonObject(with:payload) as? [String:Any] else {throw malformed}
        if let code=obj["code"] as? Int, code != 0 && code != 1000 && code != 20000000 {throw DiveError("火山语音识别错误 \(code)。")}
        let result=(obj["result"] as? [String:Any]) ?? (obj["result"] as? [[String:Any]])?.first ?? [:]
        let parts=(result["utterances"] as? [[String:Any]] ?? []).compactMap { item -> SpeechPart? in
            guard let text=item["text"] as? String,!text.trimmed.isEmpty else {return nil}
            return SpeechPart(text:text,start:item["start_time"] as? Int ?? -1,end:item["end_time"] as? Int ?? -1,final:item["definite"] as? Bool ?? false)
        }
        return SpeechPacket(text:result["text"] as? String ?? "",parts:parts,last:flags&2 != 0)
    }
    static func connectMetadata(
        hotwords: [String] = [],
        speedProfile: SpeedProfile = SpeedProfile.current
    ) -> [String: Any] {
        let endWindowSize = (speedProfile == .ultraFast) ? 180 : 320
        var request: [String: Any] = [
            "model_name": Self.modelName,
            "enable_itn": true,
            "enable_punc": true,
            "show_utterances": true,
            "enable_nonstream": true,
            "end_window_size": endWindowSize,
            "result_type": "full"
        ]
        let cleanHotwords = VoiceInput.sanitizeCloudSafeHotwords(hotwords, limit: 32)
        if !cleanHotwords.isEmpty {
            let contextObj: [String: Any] = [
                "hotwords": cleanHotwords.prefix(32).map { ["word": $0] }
            ]
            if let contextData = try? JSONSerialization.data(withJSONObject: contextObj),
               let contextJSON = String(data: contextData, encoding: .utf8) {
                request["corpus"] = [
                    "context": contextJSON
                ]
            }
        }
        return [
            "user": ["uid": "AirCue"],
            "audio": ["format": "pcm", "codec": "raw", "rate": 16000, "bits": 16, "channel": 1],
            "request": request
        ]
    }
    private var lastHTTPStatus: Int = 0

    private func clearActiveIfMatches(_ ws: URLSessionWebSocketTask) {
        lock.withLock {
            if let code = (ws.response as? HTTPURLResponse)?.statusCode, code > 0 {
                lastHTTPStatus = code
            }
            if activeSocket === ws {
                activeSocket = nil
                activeSession = nil
            }
        }
    }

    private static func isTransportDropEligibleForWarmRetry(_ error: Error, status: Int) -> Bool {
        if error is CancellationError || Task.isCancelled { return false }
        if status == 401 || status == 403 { return false }
        if error is DiveError { return false }
        return true
    }

    private func recoverPromotedWarmSocketIfNeeded(
        failedSocket: URLSessionWebSocketTask,
        originalError: Error
    ) async throws -> URLSessionWebSocketTask {
        enum Plan {
            case awaitExisting(Task<URLSessionWebSocketTask, Error>)
            case alreadyRecovered(URLSessionWebSocketTask)
            case startNew(Task<URLSessionWebSocketTask, Error>, oldSession: URLSession?, oldSocket: URLSessionWebSocketTask?)
            case throwOriginal
        }
        let plan = lock.withLock { () -> Plan in
            if closed { return .throwOriginal }
            if let existing = recoveryTask {
                return .awaitExisting(existing)
            }
            if coldFallbackAttempted,
               promotedWarmSocketID == ObjectIdentifier(failedSocket),
               let current = activeSocket,
               current !== failedSocket {
                return .alreadyRecovered(current)
            }
            guard activeSocket === failedSocket,
                  promotedWarmAwaitingConfirm,
                  !coldFallbackAttempted else {
                return .throwOriginal
            }
            let oldSession = activeSession
            let oldSocket = activeSocket
            let framesToReplay = initialSentFrames
            coldFallbackAttempted = true
            promotedWarmAwaitingConfirm = false
            initialSentFrames.removeAll()
            activeSession = nil
            activeSocket = nil
            let task = Task<URLSessionWebSocketTask, Error> { [weak self] in
                guard let self else { throw CancellationError() }
                defer {
                    self.lock.withLock {
                        self.recoveryTask = nil
                    }
                }
                try Task.checkCancellation()
                if self.lock.withLock({ self.closed }) {
                    throw CancellationError()
                }
                let meta = Self.connectMetadata(hotwords: self.hotwords)
                let metaData = try JSONSerialization.data(withJSONObject: meta)
                let (newSession, newWS) = self.makeSocketPair(delegate: StopRedirects())
                let installed = self.lock.withLock { () -> Bool in
                    guard !self.closed else { return false }
                    self.lastHTTPStatus = 0
                    self.activeSession = newSession
                    self.activeSocket = newWS
                    return true
                }
                guard installed else {
                    newWS.cancel(with: .goingAway, reason: nil)
                    newSession.invalidateAndCancel()
                    throw CancellationError()
                }
                newWS.resume()
                do {
                    try await newWS.send(.data(Self.packet(0x10, data: metaData)))
                    for frame in framesToReplay {
                        try Task.checkCancellation()
                        try await newWS.send(.data(Self.packet(frame.last ? 0x22 : 0x20, data: frame.data)))
                    }
                    return newWS
                } catch {
                    self.clearActiveIfMatches(newWS)
                    newWS.cancel(with: .goingAway, reason: nil)
                    newSession.invalidateAndCancel()
                    throw error
                }
            }
            recoveryTask = task
            return .startNew(task, oldSession: oldSession, oldSocket: oldSocket)
        }

        switch plan {
        case .throwOriginal:
            if lock.withLock({ closed }) || Task.isCancelled {
                throw CancellationError()
            }
            throw originalError
        case .awaitExisting(let task):
            return try await task.value
        case .alreadyRecovered(let recoveredSocket):
            return recoveredSocket
        case .startNew(let task, let oldSession, let oldSocket):
            oldSocket?.cancel(with: .goingAway, reason: nil)
            oldSession?.invalidateAndCancel()
            return try await task.value
        }
    }

    func connect() async throws {
        try Task.checkCancellation()
        let meta = Self.connectMetadata(hotwords: hotwords)
        let metaData = try JSONSerialization.data(withJSONObject: meta)

        enum ConnectPlan {
            case closed
            case promoted(StandbySocket)
            case cold
        }
        let now = ContinuousClock.now
        var expiredStandby: StandbySocket?
        let plan: ConnectPlan = lock.withLock {
            if closed { return .closed }
            lastHTTPStatus = 0
            standbyGeneration &+= 1
            if let existing = standby {
                standby = nil
                if now < existing.expiresAt {
                    activeSession = existing.session
                    activeSocket = existing.ws
                    promotedWarmAwaitingConfirm = true
                    promotedWarmSocketID = ObjectIdentifier(existing.ws)
                    coldFallbackAttempted = false
                    initialSentFrames.removeAll()
                    return .promoted(existing)
                } else {
                    expiredStandby = existing
                }
            }
            promotedWarmAwaitingConfirm = false
            promotedWarmSocketID = nil
            coldFallbackAttempted = false
            initialSentFrames.removeAll()
            return .cold
        }
        if let expiredStandby {
            expiredStandby.pingTask?.cancel()
            expiredStandby.ws.cancel(with: .goingAway, reason: nil)
            expiredStandby.session.invalidateAndCancel()
        }

        switch plan {
        case .closed:
            throw CancellationError()
        case .promoted(let warm):
            warm.pingTask?.cancel()
            do {
                try await warm.ws.send(.data(Self.packet(0x10, data: metaData)))
                return
            } catch {
                let statusCode = (warm.ws.response as? HTTPURLResponse)?.statusCode ?? 0
                clearActiveIfMatches(warm.ws)
                warm.ws.cancel(with: .goingAway, reason: nil)
                warm.session.invalidateAndCancel()
                try Task.checkCancellation()
                if lock.withLock({ closed }) {
                    throw CancellationError()
                }
                if statusCode == 401 || statusCode == 403 {
                    throw error
                }
                // Zero-penalty 1-retry fresh cold connect fallback when promoted warm socket fails.
                lock.withLock {
                    promotedWarmAwaitingConfirm = false
                    promotedWarmSocketID = nil
                    coldFallbackAttempted = true
                    initialSentFrames.removeAll()
                    lastHTTPStatus = 0
                }
            }
        case .cold:
            break
        }

        let (session, ws) = makeSocketPair(delegate: StopRedirects())
        let installed = lock.withLock { () -> Bool in
            guard !closed else { return false }
            activeSession = session
            activeSocket = ws
            return true
        }
        guard installed else {
            ws.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            throw CancellationError()
        }
        ws.resume()
        do {
            try await ws.send(.data(Self.packet(0x10, data: metaData)))
        } catch {
            clearActiveIfMatches(ws)
            ws.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            throw error
        }
    }

    func push(_ bytes:Data,last:Bool=false) async throws {
        try Task.checkCancellation()
        while true {
            try Task.checkCancellation()
            let pendingRecovery = lock.withLock { closed ? nil : recoveryTask }
            if let pendingRecovery {
                _ = try await pendingRecovery.value
            }
            enum PushTarget {
                case closed
                case retryWait
                case ready(ws: URLSessionWebSocketTask, canRecoverOnDrop: Bool)
            }
            let target = lock.withLock { () -> PushTarget in
                if closed { return .closed }
                if recoveryTask != nil { return .retryWait }
                guard let ws = activeSocket else { return .closed }
                var canRecover = promotedWarmAwaitingConfirm && !coldFallbackAttempted
                if canRecover {
                    if initialSentFrames.count < Self.maxBufferedInitialFrames {
                        initialSentFrames.append((bytes, last))
                    } else {
                        promotedWarmAwaitingConfirm = false
                        initialSentFrames.removeAll()
                        canRecover = false
                    }
                }
                return .ready(ws: ws, canRecoverOnDrop: canRecover)
            }
            switch target {
            case .closed:
                throw DiveError("火山语音连接未打开。")
            case .retryWait:
                continue
            case .ready(let ws, let canRecoverOnDrop):
                do {
                    try await ws.send(.data(Self.packet(last ? 0x22 : 0x20, data: bytes)))
                    return
                } catch {
                    let code = (ws.response as? HTTPURLResponse)?.statusCode ?? 0
                    if code > 0 {
                        lock.withLock { if activeSocket === ws { lastHTTPStatus = code } }
                    }
                    if canRecoverOnDrop,
                       Self.isTransportDropEligibleForWarmRetry(error, status: code),
                       !lock.withLock({ closed }) {
                        _ = try await recoverPromotedWarmSocketIfNeeded(failedSocket: ws, originalError: error)
                        return
                    }
                    throw error
                }
            }
        }
    }

    func receive() async throws -> SpeechPacket {
        while true {
            try Task.checkCancellation()
            let pendingRecovery = lock.withLock { closed ? nil : recoveryTask }
            if let pendingRecovery {
                _ = try await pendingRecovery.value
            }
            enum ReceiveTarget {
                case closed
                case retryWait
                case ready(ws: URLSessionWebSocketTask, canRecover: Bool)
            }
            let target = lock.withLock { () -> ReceiveTarget in
                if closed { return .closed }
                if recoveryTask != nil { return .retryWait }
                guard let ws = activeSocket else { return .closed }
                return .ready(ws: ws, canRecover: promotedWarmAwaitingConfirm && !coldFallbackAttempted)
            }
            switch target {
            case .closed:
                throw DiveError("火山语音连接未打开。")
            case .retryWait:
                continue
            case .ready(let ws, let canRecover):
                do {
                    let msg = try await ws.receive()
                    let packet: SpeechPacket
                    switch msg {
                    case .data(let data):
                        packet = try Self.unpack(data)
                    case .string:
                        throw DiveError("火山语音未返回二进制数据。")
                    @unknown default:
                        throw DiveError("无法处理语音响应。")
                    }
                    lock.withLock {
                        if activeSocket === ws {
                            promotedWarmAwaitingConfirm = false
                            initialSentFrames.removeAll()
                        }
                    }
                    return packet
                } catch {
                    let code = (ws.response as? HTTPURLResponse)?.statusCode ?? 0
                    if code > 0 {
                        lock.withLock { if activeSocket === ws { lastHTTPStatus = code } }
                    }
                    if canRecover,
                       Self.isTransportDropEligibleForWarmRetry(error, status: code),
                       !lock.withLock({ closed }) {
                        _ = try await recoverPromotedWarmSocketIfNeeded(failedSocket: ws, originalError: error)
                        continue
                    }
                    throw error
                }
            }
        }
    }

    var status: Int {
        lock.withLock {
            if let code = (activeSocket?.response as? HTTPURLResponse)?.statusCode, code > 0 {
                return code
            }
            if let code = (standby?.ws.response as? HTTPURLResponse)?.statusCode, code > 0 {
                return code
            }
            return lastHTTPStatus
        }
    }
}

/// Down-mix/resample directly into a bounded in-memory mono PCM16 stream (default 16 kHz; supports 24 kHz for OpenAI Live).
/// Audio buffers are read on the serial audio tap callback, never on the UI thread.
final class PCM16Encoder: @unchecked Sendable {
    private let converter:AVAudioConverter
    private let target:AVAudioFormat
    let targetSampleRate: Double
    init(source:AVAudioFormat, targetSampleRate: Double = 16000) throws {
        guard targetSampleRate.isFinite, targetSampleRate > 0, targetSampleRate <= 192_000 else {
            throw DiveError("无法将录音转为目标采样率。")
        }
        guard let target=AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:targetSampleRate,channels:1,interleaved:true),
              let converter=AVAudioConverter(from:source,to:target) else {
            let khz = Int((targetSampleRate / 1000.0).rounded())
            throw DiveError("无法将录音转为 \(khz > 0 ? khz : 16) kHz。")
        }
        self.targetSampleRate=targetSampleRate
        self.target=target
        self.converter=converter
    }
    func convert(_ input:AVAudioPCMBuffer) -> Data? {
        guard input.format.sampleRate > 0 else { return nil }
        let frames=AVAudioFrameCount(ceil(Double(input.frameLength)*targetSampleRate/input.format.sampleRate)+48)
        guard let output=AVAudioPCMBuffer(pcmFormat:target,frameCapacity:frames) else {return nil}
        var err:NSError?
        var supplied=false
        let status=converter.convert(to:output,error:&err) { _, state in
            if supplied {state.pointee = .noDataNow;return nil}
            supplied=true
            state.pointee = .haveData
            return input
        }
        guard status != .error,err==nil,output.frameLength>0,let ptr=output.int16ChannelData?[0] else {return nil}
        return Data(bytes:ptr,count:Int(output.frameLength)*2)
    }
}

