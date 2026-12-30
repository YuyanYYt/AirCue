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
}
extension ArkSpeech: SpeechTransport {}

/// DashScope duplex ASR. A terminal sentence is not the end of the socket.
/// The endpoint always comes from the same configured workspace as the key.
final class BailianSpeech: SpeechTransport, @unchecked Sendable {
    private let session:URLSession
    private let socket:URLSessionWebSocketTask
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
        let url=try Self.address(endpoint)
        let conf=URLSessionConfiguration.ephemeral
        conf.urlCache=nil
        conf.httpCookieStorage=nil
        conf.urlCredentialStorage=nil
        conf.timeoutIntervalForRequest=20
        session=URLSession(configuration:conf,delegate:StopRedirects(),delegateQueue:nil)
        var req=URLRequest(url:url)
        req.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")
        socket=session.webSocketTask(with:req)
        socket.maximumMessageSize=1_048_576
    }
    var status:Int { (socket.response as? HTTPURLResponse)?.statusCode ?? 0 }
    func close() {
        socket.cancel(with:.goingAway,reason:nil)
        session.invalidateAndCancel()
    }
    deinit {close()}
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
    private func next() async throws -> Response {
        let data:Data
        switch try await socket.receive() {
        case .string(let s):data=Data(s.utf8)
        case .data(let b):data=b
        @unknown default:throw DiveError("无法读取百炼语音响应。")
        }
        return try Self.parse(data,id:id)
    }
    func connect() async throws {
        socket.resume()
        try await socket.send(.string(Self.command(model,id:id,finish:false,hotwords:hotwords)))
        guard case .started=try await next() else {throw DiveError("百炼未确认语音任务。")}
    }
    func push(_ bytes:Data,last:Bool=false) async throws {
        try Task.checkCancellation()
        if !bytes.isEmpty {try await socket.send(.data(bytes))}
        if last {try await socket.send(.string(Self.command(model,id:id,finish:true)))}
    }
    func receive() async throws -> SpeechPacket {
        while true {
            try Task.checkCancellation()
            if case .update(let result)=try await next() {return result}
        }
    }
}
