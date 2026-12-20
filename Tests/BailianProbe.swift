import Foundation
import AVFoundation

// Reads the configured endpoint and credential from stdin. Only the synthetic
// test audio is submitted. Do not log replies, request headers or endpoints.
@main struct BailianProbe {
    static func main() async throws {
        guard let endpoint=readLine(),let key=readLine() else {return}
        let expected="打开备忘录然后输入明天下午三点见"
        let repeats=CommandLine.arguments.contains("--repeat") ? 2 : 1
        for source in [SpeechSource.qwen,.fun] {
            let socket=try BailianSpeech(endpoint:endpoint,key:key,model:source)
            var row:[String:Any]=["model":source.rawValue,"accepted":false,"verified":false]
            let watchdog=Task {
                try? await Task.sleep(for:.seconds(23))
                if !Task.isCancelled {socket.close()}
            }
            defer {watchdog.cancel();socket.close()}
            do {
                let file=try AVAudioFile(forReading:URL(fileURLWithPath:".build/synthetic.wav"))
                let encoder=try PCM16Encoder(source:file.processingFormat)
                let start=Date()
                try await socket.connect()
                row["accepted"]=true
                row["open_ms"]=Int(-start.timeIntervalSinceNow*1000)
                let audioStart=Date()
                let reader=Task { () throws -> (Int,[Int],[String],Int) in
                    var cursor=TranscriptCursor()
                    var times=[Int](),commands=[String]()
                    var first = -1
                    var finals=0
                    while !Task.isCancelled {
                        let e=try await socket.receive()
                        let elapsed=Int(-audioStart.timeIntervalSinceNow*1000)
                        if !e.text.isEmpty,first<0 {first=elapsed}
                        if e.sentenceEnded {finals+=1}
                        for phrase in cursor.update(e) {
                            times.append(elapsed)
                            commands.append(TranscriptCursor.normalized(phrase))
                        }
                        if e.last {break}
                    }
                    return (first,times,commands,finals)
                }
                defer {reader.cancel()}
                for _ in 0..<repeats {
                    file.framePosition=0
                    let size=AVAudioFrameCount(file.processingFormat.sampleRate/10)
                    while file.framePosition<file.length {
                        let buf=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:size)!
                        try file.read(into:buf)
                        if let data=encoder.convert(buf) {try await socket.push(data)}
                        try await Task.sleep(for:.milliseconds(100))
                    }
                    for _ in 0..<10 {
                        try await socket.push(Data(repeating:0,count:3200))
                        try await Task.sleep(for:.milliseconds(100))
                    }
                }
                try await socket.push(Data(),last:true)
                let (first,times,commands,finals)=try await reader.value
                row["first_ms"]=first
                row["sentences"]=finals
                row["dispatch_ms"]=times
                row["verified"]=commands.joined().replacingOccurrences(of:"3点",with:"三点")==String(repeating:expected,count:repeats)
                row["lengths"]=commands.map(\.count)
                row["unique_text"]=Set(commands).count
                // The only permitted probe input is the generated fixture.
                if row["verified"] as? Bool != true {row["recognized"]=commands.map{$0.redacted.compact}}
            } catch {
                row["error"]=(error as? DiveError)?.message ?? String((error as NSError).code)
            }
            row["http"]=socket.status
            let data=try JSONSerialization.data(withJSONObject:row,options:.sortedKeys)
            FileHandle.standardOutput.write(data+Data([10]))
        }
    }
}
