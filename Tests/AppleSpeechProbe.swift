// Read an existing synthetic fixture in real time. No microphone, uploads or downloads.
import AVFoundation
import Foundation
import Speech

@main struct AppleSpeechProbe {
    static var repeats:Int {CommandLine.arguments.contains("--repeat") ? 2:1}
    static let path=".build/synthetic.wav"
    static func main() async {
        do {
            if CommandLine.arguments.contains("--legacy") {try await legacy();return}
            if #available(macOS 26.0,*) {try await analyzer()}
        } catch {print("Apple error",error.localizedDescription)}
    }
    static func feed(file:AVAudioFile, _ receive:(AVAudioPCMBuffer)->Void) async throws {
        let frames=AVAudioFrameCount(file.processingFormat.sampleRate/10)
        for _ in 0..<repeats {
            file.framePosition=0
            while file.framePosition<file.length {
                let buffer=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:frames)!
                try file.read(into:buffer)
                receive(buffer)
                try await Task.sleep(for:.milliseconds(100))
            }
            for _ in 0..<10 {
                let gap=AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:frames)!
                gap.frameLength=frames
                let raw=gap.mutableAudioBufferList.pointee.mBuffers
                if let data=raw.mData {memset(data,0,Int(raw.mDataByteSize))}
                receive(gap)
                try await Task.sleep(for:.milliseconds(100))
            }
        }
    }
    @MainActor static func legacy() async throws {
        guard let rec=SFSpeechRecognizer(locale:Locale(identifier:"zh-CN")),rec.supportsOnDeviceRecognition else {print("offline recognizer unavailable");return}
        let file=try AVAudioFile(forReading:URL(fileURLWithPath:path))
        let req=SFSpeechAudioBufferRecognitionRequest()
        req.requiresOnDeviceRecognition=true
        req.addsPunctuation=true
        req.shouldReportPartialResults=true
        req.contextualStrings=["微信","飞书","钉钉","备忘录","文本编辑","浏览器","点击","发送","切换到"]
        let start=Date()
        let (stream,source)=AsyncStream.makeStream(of:(String,Bool).self)
        let task=rec.recognitionTask(with:req){result,error in
            if let result {source.yield((result.bestTranscription.formattedString,result.isFinal))}
            if let error {print("recognition error",(error as NSError).domain,(error as NSError).code)}
            if error != nil || result?.isFinal==true {source.finish()}
        }
        defer {task.cancel()}
        let emitter=Task {
            try await feed(file:file){req.append($0)}
            req.endAudio()
            try await Task.sleep(for:.seconds(3))
            source.finish()
        }
        defer {emitter.cancel()}
        var cursor=TranscriptCursor()
        var settle:Task<Void,Never>?
        var first=true
        var count=0
        var last=""
        for await (text,final) in stream {
            if first {print("first partial",Int(-start.timeIntervalSinceNow*1000));first=false}
            last=text
            settle?.cancel()
            let lines=cursor.update(SpeechPacket(text:text,parts:[],last:final))
            for line in lines {count+=1; print("dispatch ms",Int(-start.timeIntervalSinceNow*1000),line.redacted)}
            if !final {
                settle=Task { @MainActor in
                    try? await Task.sleep(for:.milliseconds(900))
                    guard !Task.isCancelled else {return}
                    for line in cursor.update(SpeechPacket(text:text,parts:[],last:true)) {
                        print("settle ms",Int(-start.timeIntervalSinceNow*1000),line.redacted)
                        count+=1
                    }
                }
            }
        }
        settle?.cancel()
        print("SFSpeechRecognizer",count,last.redacted)
    }
    @available(macOS 26.0,*) static func analyzer() async throws {
        guard SpeechTranscriber.isAvailable,let locale=await SpeechTranscriber.installedLocales.first(where:{$0.identifier.replacingOccurrences(of:"-",with:"_")=="zh_CN"}) else {print("no installed model");return}
        let start=Date()
        let transcriber=SpeechTranscriber(locale:locale,preset:.progressiveTranscription)
        let recognizer=SpeechAnalyzer(modules:[transcriber])
        let file=try AVAudioFile(forReading:URL(fileURLWithPath:path),commonFormat:.pcmFormatInt16,interleaved:true)
        try await recognizer.prepareToAnalyze(in:file.processingFormat)
        print("prepared",Int(-start.timeIntervalSinceNow*1000))
        let (stream,source)=AsyncStream.makeStream(of:AnalyzerInput.self)
        let reader=Task {
            var first=true
            var count=0
            var cursor=TranscriptCursor()
            var fixed=""
            for try await result in transcriber.results {
                let value=String(result.text.characters)
                if first {print("first partial",Int(-start.timeIntervalSinceNow*1000));first=false}
                let text=fixed+value
                for line in cursor.update(SpeechPacket(text:text,parts:[],last:result.isFinal)) {
                    print("dispatch ms",Int(-start.timeIntervalSinceNow*1000),line.redacted)
                    count+=1
                }
                if result.isFinal {fixed=text}
            }
            print("SpeechTranscriber",count,fixed.redacted)
        }
        defer {reader.cancel()}
        try await recognizer.start(inputSequence:stream)
        try await feed(file:file){source.yield(AnalyzerInput(buffer:$0))}
        source.finish()
        try await recognizer.finalizeAndFinishThroughEndOfInput()
        try await reader.value
    }
}
