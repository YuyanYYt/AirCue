import Foundation

enum SpeechSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case qwen = "qwen-audio-3.1-asr-flash-streaming"
    case fun = "fun-asr-realtime"
    case system, ark
    case custom = "custom-speech"
    var id:String {rawValue}
    var isBailian:Bool {self == .qwen || self == .fun}
    var label:String {
        switch self {
        case .qwen:return "百炼 · 千问 Audio 3.1 实时识别"
        case .fun:return "百炼 · Fun-ASR 实时识别"
        case .system:return "系统中文听写"
        case .ark:return "豆包流式语音识别 2.0"
        case .custom:return "自定义语音服务"
        }
    }
    func credentials(in prefs:Preferences) throws -> String? {
        switch self {
        case .system:return nil
        case .ark:return ArkSpeech.planURL
        case .qwen,.fun:
            let ep = prefs.endpoint.trimmed
            guard !ep.isEmpty else {
                throw DiveError("请填写百炼语音服务地址，或切换为豆包、自定义语音识别或系统中文听写。")
            }
            _=try BailianSpeech.address(ep)
            return ep
        case .custom:
            let raw = prefs.effectiveCustomSpeechEndpoint.trimmed
            guard !raw.isEmpty else {
                throw DiveError("请填写自定义语音服务地址，或切换为豆包、百炼或系统中文听写。")
            }
            let ep = try Endpoint.normalize(raw)
            return ep
        }
    }
}

protocol SpeechTransport: AnyObject, Sendable {
    func connect() async throws
    func push(_ bytes:Data,last:Bool) async throws
    func receive() async throws -> SpeechPacket
    func close()
    var status:Int {get}
    func prewarmSocket() async
    func invalidatePrewarmedSocket()
}
extension SpeechTransport {
    func prewarmSocket() async {}
    func invalidatePrewarmedSocket() {}
}
extension ArkSpeech: SpeechTransport {}

private final class BailianPrewarmDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private weak var owner: BailianSpeech?
    private let generation: UInt64

    init(owner: BailianSpeech, generation: UInt64) {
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

/// DashScope duplex ASR. A terminal sentence is not the end of the socket.
/// The endpoint always comes from the same configured workspace as the key.
final class BailianSpeech: SpeechTransport, @unchecked Sendable {
    private static let standbyTTL: Duration = .seconds(15)
    private static let keepalivePingInterval: Duration = .seconds(6)
    private static let pingTimeout: Duration = .seconds(4)

    private struct StandbySocket {
        let session: URLSession
        let ws: URLSessionWebSocketTask
        let expiresAt: ContinuousClock.Instant
        let generation: UInt64
        var pingTask: Task<Void, Never>?
    }

    private let url: URL
    private let key: String
    private let lock = NSLock()
    private var activeSession: URLSession?
    private var activeSocket: URLSessionWebSocketTask?
    private var standby: StandbySocket?
    private var standbyGeneration: UInt64 = 0
    private var closed = false
    let model:SpeechSource
    private let hotwords:[String]
    let id=UUID().uuidString.lowercased()
    private static func isValidMaasHost(_ host: String) -> Bool {
        guard host.hasPrefix("ws-") else { return false }
        let suffix: String
        if host.hasSuffix(".cn-beijing.maas.aliyuncs.com") {
            suffix = ".cn-beijing.maas.aliyuncs.com"
        } else if host.hasSuffix(".ap-southeast-1.maas.aliyuncs.com") {
            suffix = ".ap-southeast-1.maas.aliyuncs.com"
        } else {
            return false
        }
        let middle = host.dropFirst(3).dropLast(suffix.count)
        guard !middle.isEmpty else { return false }
        return middle.unicodeScalars.allSatisfy { s in
            (s.value >= 97 && s.value <= 122) || (s.value >= 48 && s.value <= 57) || s.value == 45
        }
    }
    private static func isValidErrorCode(_ value: String) -> Bool {
        guard (1...60).contains(value.count) else { return false }
        return value.unicodeScalars.allSatisfy { s in
            (s.value >= 97 && s.value <= 122) ||
            (s.value >= 65 && s.value <= 90) ||
            (s.value >= 48 && s.value <= 57) ||
            s.value == 46 || s.value == 95
        }
    }

    static func host(from endpoint:String) throws -> String {
        guard let parts=URLComponents(string:try Endpoint.normalize(endpoint)),
              parts.scheme=="https",parts.port==nil,let host=parts.host,
              parts.path=="/compatible-mode/v1",
              (Self.isValidMaasHost(host) ||
               ["dashscope.aliyuncs.com","dashscope-intl.aliyuncs.com"].contains(host)) else {
            throw DiveError("请在百炼连接中填写北京或新加坡业务空间的兼容模式地址。")
        }
        return host
    }
    static func address(_ endpoint:String) throws -> URL {
        let host = try host(from: endpoint)
        guard let url=URL(string:"wss://"+host+"/api-ws/v1/inference") else {
            throw DiveError("请在百炼连接中填写北京或新加坡业务空间的兼容模式地址。")
        }
        return url
    }
    static func realtimeAddress(_ endpoint:String, model:String) throws -> URL {
        let host = try host(from: endpoint)
        let cleanModel = model.trimmed
        guard !cleanModel.isEmpty, cleanModel.count <= 120,
              !cleanModel.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "?" || $0 == "&" || $0 == "#" }) else {
            throw DiveError("实时流式模型名称无效。")
        }
        var comps = URLComponents()
        comps.scheme = "wss"
        comps.host = host
        comps.path = "/api-ws/v1/realtime"
        comps.queryItems = [URLQueryItem(name: "model", value: cleanModel)]
        guard let url = comps.url else {
            throw DiveError("实时流式服务地址无效。")
        }
        return url
    }
    static func webrtcAddress(_ endpoint:String, model:String) throws -> URL {
        let host = try host(from: endpoint)
        let cleanModel = model.trimmed
        guard !cleanModel.isEmpty, cleanModel.count <= 120,
              !cleanModel.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "?" || $0 == "&" || $0 == "#" }) else {
            throw DiveError("WebRTC 实时模型名称无效。")
        }
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = host
        comps.path = "/api/v1/webrtc/realtime"
        comps.queryItems = [URLQueryItem(name: "model", value: cleanModel)]
        guard let url = comps.url else {
            throw DiveError("WebRTC 信令服务地址无效。")
        }
        return url
    }
    init(endpoint:String,key:String,model:SpeechSource,hotwords:[String] = []) throws {
        guard model.isBailian,!key.isEmpty,!key.contains(where:\.isWhitespace) else {
            throw DiveError("百炼语音连接配置无效。")
        }
        self.model=model
        self.hotwords=VoiceInput.sanitizeCloudSafeHotwords(hotwords, limit: 32)
        self.url=try Self.address(endpoint)
        self.key=key
    }

    private var lastHTTPStatus: Int = 0

    private func makeSocketPair(delegate: URLSessionDelegate) -> (URLSession, URLSessionWebSocketTask) {
        let conf=URLSessionConfiguration.ephemeral
        conf.urlCache=nil
        conf.httpCookieStorage=nil
        conf.urlCredentialStorage=nil
        conf.timeoutIntervalForRequest=20
        let session=URLSession(configuration:conf,delegate:delegate,delegateQueue:nil)
        var req=URLRequest(url:url)
        req.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")
        let socket=session.webSocketTask(with:req)
        socket.maximumMessageSize=1_048_576
        return (session, socket)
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

    func close() {
        let (activePair, standbyEntry) = lock.withLock {
            () -> ((URLSession, URLSessionWebSocketTask)?, StandbySocket?) in
            closed = true
            standbyGeneration &+= 1
            if let code = (activeSocket?.response as? HTTPURLResponse)?.statusCode, code > 0 {
                lastHTTPStatus = code
            }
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
            return (active, st)
        }
        if let standbyEntry {
            standbyEntry.pingTask?.cancel()
            standbyEntry.ws.cancel(with: .goingAway, reason: nil)
            standbyEntry.session.invalidateAndCancel()
        }
        if let (session, ws) = activePair {
            ws.cancel(with:.goingAway,reason:nil)
            session.invalidateAndCancel()
        }
    }
    deinit {close()}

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

    /// Pre-warms the WebSocket 101 handshake + ping keepalive ONLY (`15s` TTL, `6s` ping),
    /// sending ZERO `run-task` and ZERO audio (zero billing).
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
                return .create(gen: standbyGeneration, stale: existing)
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

        let delegate = BailianPrewarmDelegate(owner: self, generation: gen)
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
    static func command(
        _ model: SpeechSource,
        id: String,
        finish: Bool,
        hotwords: [String] = [],
        speedProfile: SpeedProfile = SpeedProfile.current
    ) throws -> String {
        let header=["action":finish ? "finish-task":"run-task","task_id":id,"streaming":"duplex"]
        var payload:[String:Any]=["input":[String:String]()]
        if !finish {
            let maxSentenceSilence = (speedProfile == .ultraFast) ? 180 : 320
            var parameters:[String:Any]=["format":"pcm","sample_rate":16000,
                "max_sentence_silence":maxSentenceSilence,"language_hints":["zh"],"heartbeat":true]
            if model == .qwen {
                // Strictly gate inline vocabulary OFF for `.qwen` to avoid `task-failed`.
                parameters["vad_model"]="near_meeting_16k"
            } else if model == .fun {
                let cleanHotwords = VoiceInput.sanitizeCloudSafeHotwords(hotwords, limit: 32)
                if !cleanHotwords.isEmpty {
                    var vocab = [String: Int]()
                    vocab.reserveCapacity(cleanHotwords.count)
                    for word in cleanHotwords.prefix(32) {
                        vocab[word] = 4
                    }
                    parameters["vocabulary"] = vocab
                }
            }
            payload["task_group"]="audio"
            payload["task"]="asr"
            payload["function"]="recognition"
            payload["model"]=model.rawValue
            payload["parameters"]=parameters
        }
        let data=try JSONSerialization.data(withJSONObject:["header":header,"payload":payload])
        return String(decoding:data,as:UTF8.self)
    }
    enum Response { case started, skipped, update(SpeechPacket) }
    static func parse(_ data:Data,id:String) throws -> Response {
        let invalid=DiveError("百炼识别事件格式错误或任务编号不匹配。")
        guard data.count<=1_048_576,let root=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let header=root["header"] as? [String:Any],let event=header["event"] as? String,
              header["task_id"] as? String==id else {throw invalid}
        switch event {
        case "task-started":return .started
        case "task-failed":
            let raw=header["error_code"] as? String ?? ""
            let code=Self.isValidErrorCode(raw) ? raw:"服务异常"
            throw DiveError("百炼语音识别失败（\(code)），请检查该模型权限和额度。")
        case "task-finished":return .update(SpeechPacket(text:"",parts:[],last:true))
        case "result-generated":
            guard let payload=root["payload"] as? [String:Any],let output=payload["output"] as? [String:Any],
                  let s=output["sentence"] as? [String:Any] else {throw invalid}
            if s["heartbeat"] as? Bool==true {return .skipped}
            guard let text=s["text"] as? String,!text.trimmed.isEmpty else {return .skipped}
            let sequence=s["sentence_id"] as? Int
            guard let number=sequence ?? (s["begin_time"] as? Int),number>=0 else {throw invalid}
            let final=(s["sentence_end"] as? Bool) ?? (s["end_time"] as? Int != nil)
            return .update(SpeechPacket(text:text,parts:[],last:false,sentenceID:number,sentenceEnded:final,
                                        sentenceIDIsTimestamp:sequence==nil))
        default:return .skipped
        }
    }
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

    private func next(on ws: URLSessionWebSocketTask) async throws -> Response {
        let data:Data
        switch try await ws.receive() {
        case .string(let s):data=Data(s.utf8)
        case .data(let b):data=b
        @unknown default:throw DiveError("无法读取百炼语音响应。")
        }
        return try Self.parse(data,id:id)
    }

    func connect() async throws {
        try Task.checkCancellation()
        let runTaskJSON = try Self.command(model,id:id,finish:false,hotwords:hotwords)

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
                    return .promoted(existing)
                } else {
                    expiredStandby = existing
                }
            }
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
                try await warm.ws.send(.string(runTaskJSON))
                guard case .started = try await next(on: warm.ws) else {
                    throw DiveError("百炼未确认语音任务。")
                }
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
                lock.withLock { lastHTTPStatus = 0 }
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
            try await ws.send(.string(runTaskJSON))
            guard case .started = try await next(on: ws) else {
                throw DiveError("百炼未确认语音任务。")
            }
        } catch {
            clearActiveIfMatches(ws)
            ws.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            throw error
        }
    }

    func push(_ bytes:Data,last:Bool=false) async throws {
        try Task.checkCancellation()
        guard let ws = lock.withLock({ closed ? nil : activeSocket }) else {
            throw DiveError("百炼语音连接未打开。")
        }
        do {
            if !bytes.isEmpty {try await ws.send(.data(bytes))}
            if last {try await ws.send(.string(Self.command(model,id:id,finish:true)))}
        } catch {
            let code = (ws.response as? HTTPURLResponse)?.statusCode ?? 0
            if code > 0 {
                lock.withLock { if activeSocket === ws { lastHTTPStatus = code } }
            }
            throw error
        }
    }

    func receive() async throws -> SpeechPacket {
        guard let ws = lock.withLock({ closed ? nil : activeSocket }) else {
            throw DiveError("百炼语音连接未打开。")
        }
        do {
            while true {
                try Task.checkCancellation()
                if case .update(let result)=try await next(on: ws) {return result}
            }
        } catch {
            let code = (ws.response as? HTTPURLResponse)?.statusCode ?? 0
            if code > 0 {
                lock.withLock { if activeSocket === ws { lastHTTPStatus = code } }
            }
            throw error
        }
    }
}
