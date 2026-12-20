import Foundation
import AVFoundation

// This utility never listens to the microphone or controls other applications.
// Input is a fixed, locally generated waveform. Use the same 100 ms chunks,
// pacing and parser for each provider. Keys are only used by their own client.
@main struct ASRComparison {
    struct Piece:Codable {
        var ms:Int
        var text:String
    }
    struct Record:Codable {
        var model:String
        var open_ms:Int=0
        var first_ms:Int?
        var segments=[Piece]()
        var stable=[Piece]()
        var status="no connection"
        var elapsed:Int=0
    }
    static func output(_ rec:Record) {
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        if let bytes=try? encoder.encode(rec) {
            FileHandle.standardOutput.write(bytes+Data([10]))
        }
    }
    static func compare(_ model:SpeechSource,service:any SpeechTransport,pcm:Data) async {
        defer {service.close()}
        let start=Date()
        let timer=Task {
            try? await Task.sleep(for:.seconds(Double(pcm.count)/32000+14))
            if !Task.isCancelled {service.close()}
        }
        defer {timer.cancel()}
        do {
            try await service.connect()
            let sent=Date()
            let reader=Task { () throws -> Record in
                var cursor=TranscriptCursor()
                var record=Record(model:model.rawValue,open_ms:Int(sent.timeIntervalSince(start)*1000))
                var seen=Set<Int>()
                while !Task.isCancelled {
                    let packet=try await service.receive()
                    let now=Int(-sent.timeIntervalSinceNow*1000)
                    if !packet.text.isEmpty,record.first_ms==nil {record.first_ms=now}
                    if packet.sentenceEnded {
                        record.stable.append(.init(ms:now,text:packet.text.redacted))
                    }
                    for item in packet.parts where item.final && seen.insert(item.end).inserted {
                        record.stable.append(.init(ms:now,text:item.text.redacted))
                    }
                    for text in cursor.update(packet) {
                        record.segments.append(.init(ms:now,text:text.redacted))
                    }
                    if packet.last {
                        record.status="complete"
                        break
                    }
                }
                record.elapsed=Int(-sent.timeIntervalSinceNow*1000)
                return record
            }
            defer {reader.cancel()}
            let began=ContinuousClock.now
            for i in stride(from:0,to:pcm.count,by:3200) {
                try await Task.sleep(until:began.advanced(by:.milliseconds(i/32)),clock:.continuous)
                try await service.push(pcm.subdata(in:i..<min(i+3200,pcm.count)),last:false)
            }
            try await service.push(Data(repeating:0,count:3200),last:true)
            output(try await reader.value)
        } catch {
            var rec=Record(model:model.rawValue)
            rec.status=(error as? DiveError)?.message ?? "request error \(service.status) / \((error as NSError).code)"
            output(rec)
        }
    }
    static func main() async throws {
        let selection=CommandLine.arguments.dropFirst()
        let file=try AVAudioFile(forReading:URL(fileURLWithPath:".build/speech-fixtures/compare.wav"))
        let buf=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length))!
        try file.read(into:buf)
        guard file.processingFormat.sampleRate==16000,let data=try PCM16Encoder(source:file.processingFormat).convert(buf),
              data.count>600_000,data.count<1_300_000 else {print("invalid fixture");return}
        let prefs=try LocalFiles().read()
        var services=[(SpeechSource,any SpeechTransport)]()
        if selection.contains("qwen") || selection.contains("fun") {
            _=try BailianSpeech.address(prefs.endpoint)
            guard let key=readLine(),!key.isEmpty else {print("missing workspace credential");return}
            for source in [SpeechSource.qwen,.fun] where selection.contains(source == .qwen ? "qwen":"fun") {
                services.append((source,try BailianSpeech(endpoint:prefs.endpoint,key:key,model:source)))
            }
        }
        if selection.contains("ark") {
            guard let key=readLine(),!key.isEmpty else {print("missing plan credential");return}
            services.append((.ark,try ArkSpeech(key:key)))
        }
        await withTaskGroup(of:Void.self) { group in
            for (source,service) in services {
                group.addTask {await compare(source,service:service,pcm:data)}
            }
        }
    }
}
