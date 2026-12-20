import Foundation
import AVFoundation

@main struct ASRProbe {
    static func main() async throws {
        guard let key=readLine() else {return}
        let service=try ArkSpeech(key:key)
        defer {service.close()}
        let file=try AVAudioFile(forReading:URL(fileURLWithPath:".build/synthetic.wav"))
        let encoder=try PCM16Encoder(source:file.processingFormat)
        let start=Date()
        let watchdog=Task {
            try? await Task.sleep(for:.seconds(18))
            if !Task.isCancelled {service.close()}
        }
        defer {watchdog.cancel()}
        do {
            try await service.connect()
            let reader=Task { () throws -> String in
                var result=""
                var cursor = TranscriptCursor()
                var received = [String]()
                var seen=Set<Int>()
                while !Task.isCancelled {
                    let event=try await service.receive()
                    if !event.text.isEmpty && result.isEmpty {print("first partial",Int(-start.timeIntervalSinceNow*1000))}
                    if !event.text.isEmpty {result=event.text}
                    for line in cursor.update(event) {
                        received.append(TranscriptCursor.normalized(line))
                        print("dispatch ms",Int(-start.timeIntervalSinceNow*1000),line.redacted)
                    }
                    for part in event.parts where part.final && seen.insert(part.end).inserted {
                        print("stable ms",Int(-start.timeIntervalSinceNow*1000),"audio end",part.end,part.text.redacted)
                    }
                    if event.last {break}
                }
                print("segments",received.count,"verbatim",received.joined()==TranscriptCursor.normalized(result))
                return result
            }
            defer {reader.cancel()}
            for _ in 0..<(CommandLine.arguments.contains("--repeat") ? 2 : 1) {
                file.framePosition=0
                while file.framePosition<file.length {
                    let buf=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:1600)!
                    try file.read(into:buf)
                    if let data=encoder.convert(buf) {try await service.push(data)}
                    try await Task.sleep(for:.milliseconds(100))
                }
                for _ in 0..<10 {try await service.push(Data(repeating:0,count:3200));try await Task.sleep(for:.milliseconds(100))}
            }
            try await service.push(Data(repeating:0,count:3200),last:true)
            let text=try await reader.value
            print("status",service.status,"final",text.redacted)
        } catch {print("ASR failure",service.status,error.localizedDescription.redacted)}
    }
}
