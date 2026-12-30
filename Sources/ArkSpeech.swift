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

/// The Plan speech host has a different protocol and a separate, fixed origin.
/// No ordinary pay-as-you-go fallback and no automatic redirect are allowed.
final class ArkSpeech: @unchecked Sendable {
    static let planURL="https://ark.cn-beijing.volces.com/api/plan/v3"
    static let endpoint="wss://openspeech.bytedance.com/api/v3/plan/sauc/bigmodel_async"
    static let modelName="bigmodel"
    private let session:URLSession
    private let socket:URLSessionWebSocketTask
    private let hotwords:[String]
    init(key:String, hotwords:[String] = []) throws {
        guard !key.isEmpty,!key.contains(where:\.isWhitespace),let url=URL(string:Self.endpoint) else {throw DiveError("没有可用的火山套餐密钥。")}
        self.hotwords = VoiceInput.sanitizeCloudSafeHotwords(hotwords, limit: 32)
        let config=URLSessionConfiguration.ephemeral
        config.httpCookieStorage=nil
        config.urlCredentialStorage=nil
        config.urlCache=nil
        config.timeoutIntervalForRequest=20
        session=URLSession(configuration:config,delegate:StopRedirects(),delegateQueue:nil)
        var req=URLRequest(url:url)
        let id=UUID().uuidString
        for (field,value) in ["X-Api-Key":key,"X-Api-Resource-Id":"volc.seedasr.sauc.duration","X-Api-Request-Id":id,"X-Api-Connect-Id":id] {
            req.setValue(value,forHTTPHeaderField:field)
        }
        socket=session.webSocketTask(with:req)
        socket.maximumMessageSize=1024*1024
    }
    deinit {close()}
    func close() {
        socket.cancel(with:.goingAway,reason:nil)
        session.invalidateAndCancel()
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
    func connect() async throws {
        let meta = Self.connectMetadata(hotwords: hotwords)
        socket.resume()
        try await socket.send(.data(Self.packet(0x10,data:try JSONSerialization.data(withJSONObject:meta))))
    }
    func push(_ bytes:Data,last:Bool=false) async throws {
        try Task.checkCancellation()
        try await socket.send(.data(Self.packet(last ? 0x22:0x20,data:bytes)))
    }
    func receive() async throws -> SpeechPacket {
        switch try await socket.receive() {
        case .data(let data):return try Self.unpack(data)
        case .string:throw DiveError("火山语音未返回二进制数据。")
        @unknown default:throw DiveError("无法处理语音响应。")
        }
    }
    var status:Int { (socket.response as? HTTPURLResponse)?.statusCode ?? 0 }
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

